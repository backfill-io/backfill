# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Changes.EnforcePostingPeriod do
  @moduledoc "Checks the current close under lock and audits successful journal overrides."
  use Ash.Resource.Change

  alias Ash.{Changeset, Query}
  alias Ash.Error.Forbidden
  alias Backfill.Actor
  alias Backfill.Domains.Platform
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Permissions
  alias Backfill.Resources.Tenant

  @impl true
  def change(changeset, _opts, context) do
    Changeset.before_action(changeset, fn changeset ->
      case Changeset.get_attribute(changeset, :entry_date) do
        %Date{} = date ->
          changeset
          |> guard_draft_update(date)
          |> check_period(date, context)

        _missing_date ->
          Changeset.add_error(changeset,
            field: :entry_date,
            message: "is required to check the posting period"
          )
      end
    end)
  end

  # Another writer may post the draft or change its date after we read it.
  defp guard_draft_update(%{action_type: :update} = changeset, date) do
    changeset = Changeset.filter(changeset, status: :draft)

    if Changeset.changing_attribute?(changeset, :entry_date),
      do: changeset,
      else: Changeset.filter(changeset, entry_date: date)
  end

  defp guard_draft_update(changeset, _date), do: changeset

  defp check_period(changeset, date, context) do
    tenant_id = Changeset.get_attribute(changeset, :tenant_id)

    with true <- is_binary(tenant_id) and (changeset.to_tenant || tenant_id) == tenant_id,
         {:ok, reader} <- settings_reader(context, tenant_id),
         {:ok, settings} <- lock_settings(tenant_id, reader) do
      case PeriodLock.status(settings, date) do
        :open ->
          changeset

        {:locked, cutoff} ->
          check_override(changeset, settings, date, cutoff, context.actor)

        {:error, :closing_date_unavailable} ->
          Changeset.add_error(changeset,
            field: :entry_date,
            message: "cannot verify the closing date"
          )
      end
    else
      false ->
        Changeset.add_error(changeset,
          field: :tenant_id,
          message: "does not match the posting tenant"
        )

      {:error, error} ->
        Changeset.add_error(changeset, error)
    end
  end

  defp check_override(changeset, settings, date, cutoff, actor) do
    token =
      Map.get(changeset.context, :period_unlock) || Map.get(changeset.context, "period_unlock")

    with token when not is_nil(token) <- token,
         :ok <- PeriodLock.verify_override(settings, token, actor: actor) do
      Changeset.after_action(changeset, fn changeset, entry ->
        PeriodLock.record_override(
          settings.id,
          override_attrs(entry, date, cutoff, changeset, actor)
        )

        {:ok, entry}
      end)
    else
      nil ->
        Changeset.add_error(changeset, PeriodLock.period_closed_error(date, cutoff))

      {:error, reason} ->
        error =
          PeriodLock.period_closed_error(date, cutoff,
            reason: override_error_message(reason, date, cutoff)
          )

        Changeset.add_error(changeset, error)
    end
  end

  # Trusted workflows have already authorized the journal command outside Ash.
  defp settings_reader(%{authorize?: false}, _tenant_id), do: {:ok, Actor.system()}
  defp settings_reader(%{actor: %{is_system_admin: true} = actor}, _tenant_id), do: {:ok, actor}

  defp settings_reader(%{actor: actor}, tenant_id) do
    cond do
      Backfill.BookkeepingAccess.active?(actor, :journal_create) and
          Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") ->
        {:ok, actor}

      not Permissions.permitted_in_tenant?(actor, tenant_id, "ledger:write") ->
        {:error, Forbidden.exception([])}

      Permissions.has_permission?(actor, "finance:read") ->
        {:ok, actor}

      true ->
        # Journal writers can post without general tenant read permission. Read only
        # the enforcement settings internally; override verification keeps the caller.
        {:ok, Actor.system()}
    end
  end

  defp lock_settings(tenant_id, actor) do
    query =
      Tenant
      |> Query.select([
        :books_closed_through,
        :closing_date_enforcement,
        :closing_date_password_hash
      ])
      |> Query.lock("FOR SHARE")

    Platform.get_tenant(tenant_id,
      tenant: tenant_id,
      actor: actor,
      authorize?: true,
      query: query
    )
  end

  defp override_error_message(:invalid_password, date, closed_through) do
    "Invalid closing-date password for #{Date.to_iso8601(date)}; books are closed through #{Date.to_iso8601(closed_through)}."
  end

  defp override_error_message(:password_required, date, closed_through) do
    "A closing-date password is required for #{Date.to_iso8601(date)}; books are closed through #{Date.to_iso8601(closed_through)}."
  end

  defp override_error_message(:override_not_allowed, date, closed_through) do
    "Overrides are not allowed for #{Date.to_iso8601(date)}; books are closed through #{Date.to_iso8601(closed_through)}."
  end

  defp override_attrs(record, entry_date, closed_through, changeset, actor) do
    %{
      date: entry_date,
      closed_through: closed_through,
      actor: actor,
      reason: Map.get(changeset.context, :period_unlock_reason),
      context:
        Map.merge(
          %{"journal_entry_id" => record.id, "action" => to_string(changeset.action.name)},
          period_unlock_context(changeset.context)
        )
    }
  end

  defp period_unlock_context(changeset_context) do
    case Map.get(changeset_context, :period_unlock_context, %{}) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end
end

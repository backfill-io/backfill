# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PeriodLock do
  @moduledoc """
  Single source of truth for tenant period-close enforcement.
  """

  alias Backfill.Actor
  alias Backfill.Ledger.PeriodLock.PeriodClosedError
  alias Backfill.Resources.Tenant
  alias Backfill.Tenants

  @type status :: :open | {:locked, Date.t()}

  @spec status(Tenant.t() | binary(), Date.t()) :: status() | {:error, term()}
  def status(tenant_or_id, %Date{} = date) do
    case tenant_for(tenant_or_id) do
      {:ok, %{books_closed_through: nil}} ->
        :open

      {:ok, %{books_closed_through: %Date{} = cutoff}} ->
        if Date.compare(date, cutoff) == :gt, do: :open, else: {:locked, cutoff}

      {:ok, _tenant} ->
        {:error, :closing_date_unavailable}

      {:error, _} = error ->
        error
    end
  end

  def status(_tenant_or_id, _date), do: :open

  @spec locked?(Tenant.t() | binary(), Date.t()) :: boolean()
  def locked?(tenant_or_id, %Date{} = date), do: status(tenant_or_id, date) != :open
  def locked?(_tenant_or_id, _date), do: false

  @doc "Require an open period before a command whose ledger entry posts later."
  @spec require_open(Tenant.t() | binary(), Date.t()) :: :ok | {:error, term()}
  def require_open(tenant_or_id, date) do
    case status(tenant_or_id, date) do
      :open -> :ok
      {:locked, cutoff} -> {:error, period_closed_error(date, cutoff)}
      {:error, _} = error -> error
    end
  end

  @spec closed_through(Tenant.t() | binary()) :: Date.t() | nil
  def closed_through(tenant_or_id) do
    with {:ok, tenant} <- tenant_for(tenant_or_id),
         %Date{} = closed_through <- tenant.books_closed_through do
      closed_through
    else
      _ -> nil
    end
  end

  @spec first_open_date(Tenant.t() | binary(), Date.t()) :: Date.t()
  def first_open_date(tenant_or_id, %Date{} = fallback_date) do
    case closed_through(tenant_or_id) do
      %Date{} = closed_through ->
        Date.add(closed_through, 1)
        |> max_date(fallback_date)

      nil ->
        fallback_date
    end
  end

  @spec verify_override(Tenant.t() | binary(), term(), keyword()) ::
          :ok | {:error, :invalid_password | :override_not_allowed | :password_required}
  def verify_override(tenant_or_id, token, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    with {:ok, tenant} <- tenant_for(tenant_or_id),
         true <- tenant.closing_date_enforcement == :password,
         true <- Actor.admin?(actor) do
      verify_password_token(tenant, token)
    else
      _ -> {:error, :override_not_allowed}
    end
  end

  @spec record_override(binary(), map()) :: :ok
  def record_override(tenant_id, attrs) when is_binary(tenant_id) and is_map(attrs) do
    actor = Map.get(attrs, :actor)
    date = Map.get(attrs, :date)
    closed_through = Map.get(attrs, :closed_through)
    context = Map.get(attrs, :context, %{})

    Backfill.Audit.log(tenant_id, %{
      actor_type: actor_type(actor),
      actor_id: Actor.user_id(actor),
      actor_label: actor_label(actor),
      action: "period_close.override",
      resource_type: "tenant",
      resource_id: tenant_id,
      summary: "Overrode period close for journal entry dated #{format_date(date)}",
      metadata: %{
        "entry_date" => format_date(date),
        "closed_through" => format_date(closed_through),
        "reason" => Map.get(attrs, :reason),
        "context" => context
      },
      ip_address: actor_ip(actor)
    })
  end

  @spec period_closed_error(Date.t(), Date.t(), keyword()) :: PeriodClosedError.t()
  def period_closed_error(%Date{} = date, %Date{} = closed_through, opts \\ []) do
    reason =
      Keyword.get(
        opts,
        :reason,
        "The accounting period for #{Date.to_iso8601(date)} is closed through #{Date.to_iso8601(closed_through)}."
      )

    PeriodClosedError.exception(
      entry_date: date,
      closed_through: closed_through,
      reason: reason
    )
  end

  @spec period_closed?(term()) :: boolean()
  def period_closed?(%PeriodClosedError{}), do: true

  def period_closed?(%{__struct__: struct, errors: errors})
      when struct in [Ash.Changeset, Ash.Error.Invalid, Ash.Error.Unknown] and is_list(errors) do
    Enum.any?(errors, &period_closed?/1)
  end

  def period_closed?(%Ash.Error.Unknown.UnknownError{error: error}) when is_binary(error) do
    String.contains?(error, "Backfill.Ledger.PeriodLock.PeriodClosedError")
  end

  def period_closed?(%{type: :period_closed}), do: true
  def period_closed?(%{"type" => "period_closed"}), do: true
  def period_closed?(_), do: false

  @spec period_closed_reason(term()) :: String.t() | nil
  def period_closed_reason(%PeriodClosedError{reason: reason}), do: reason

  def period_closed_reason(%{__struct__: struct, errors: errors})
      when struct in [Ash.Changeset, Ash.Error.Invalid, Ash.Error.Unknown] and is_list(errors) do
    Enum.find_value(errors, &period_closed_reason/1)
  end

  def period_closed_reason(%Ash.Error.Unknown.UnknownError{error: error}) when is_binary(error) do
    if String.contains?(error, "Backfill.Ledger.PeriodLock.PeriodClosedError") do
      error
      |> String.split(") ", parts: 2)
      |> List.last()
    end
  end

  def period_closed_reason(%{reason: reason}) when is_binary(reason), do: reason
  def period_closed_reason(%{"reason" => reason}) when is_binary(reason), do: reason
  def period_closed_reason(_), do: nil

  @spec context_for_password(String.t() | nil, keyword()) :: map() | nil
  def context_for_password(password, opts \\ [])
  def context_for_password(nil, _opts), do: nil

  def context_for_password(password, opts) when is_binary(password) do
    password = String.trim(password)

    if password == "" do
      nil
    else
      %{
        period_unlock: {:password, password},
        period_unlock_reason: Keyword.get(opts, :reason),
        period_unlock_context: Keyword.get(opts, :context, %{})
      }
    end
  end

  def context_for_password(_password, _opts), do: nil

  @spec tenant_for(Tenant.t() | binary()) :: {:ok, Tenant.t()} | {:error, :not_found}
  def tenant_for(%Tenant{} = tenant), do: {:ok, tenant}
  def tenant_for(tenant_id) when is_binary(tenant_id), do: Tenants.get_tenant(tenant_id)
  def tenant_for(_), do: {:error, :not_found}

  defp verify_password_token(%Tenant{}, :admin_unconditional), do: :ok

  defp verify_password_token(%Tenant{} = tenant, {:password, password})
       when is_binary(password) do
    case tenant.closing_date_password_hash do
      hash when is_binary(hash) ->
        if Bcrypt.verify_pass(password, hash), do: :ok, else: {:error, :invalid_password}

      _ ->
        {:error, :password_required}
    end
  end

  defp verify_password_token(_tenant, _token), do: {:error, :password_required}

  defp max_date(left, right) do
    if Date.compare(left, right) == :lt, do: right, else: left
  end

  defp format_date(%Date{} = date), do: Date.to_iso8601(date)
  defp format_date(_), do: nil

  defp actor_type(%Actor{api_client_id: id}) when is_binary(id), do: "api_client"
  defp actor_type(%Actor{user: %{}}), do: "user"
  defp actor_type(_), do: "system"

  defp actor_label(%Actor{api_client_name: name}) when is_binary(name), do: name
  defp actor_label(%Actor{user: %{name: name}}) when is_binary(name), do: name
  defp actor_label(%Actor{user: %{email: email}}) when is_binary(email), do: email
  defp actor_label(%Actor{is_system_admin: true}), do: "System"
  defp actor_label(_), do: nil

  defp actor_ip(%Actor{ip_address: ip}) when is_binary(ip), do: ip
  defp actor_ip(_), do: nil
end

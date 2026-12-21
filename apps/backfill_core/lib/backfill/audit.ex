# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Audit do
  @moduledoc """
  Convenience module for recording audit log entries.

  Provides two entry points:
  - `log_async/1` - Used by `AuditNotifier` for automatic resource mutation capture
  - `log/2` - Used for explicit audit calls for non-Ash actions (settings, auth, etc.)

  All audit log entries are enqueued as Oban jobs for reliable delivery
  with retries and persistence.

  Note that enqueueing happens *after* the mutation's transaction commits, so
  the audit trail is durable-on-a-best-effort basis rather than atomic with the
  write it describes. A failed enqueue is logged at `:error` rather than raised,
  because the mutation it would describe has already committed.
  """

  require Logger

  alias Backfill.Audit.Redaction
  alias Backfill.Workers.AuditLogWorker

  @doc """
  Enqueues an audit log entry for insertion. Used by the AuditNotifier.

  Expects a map with all audit log fields including `:tenant_id`.
  """
  @spec log_async(map()) :: :ok
  def log_async(attrs) when is_map(attrs) do
    tenant_id = Map.get(attrs, :tenant_id) || Map.get(attrs, "tenant_id")
    action = Map.get(attrs, :action) || Map.get(attrs, "action")

    try do
      insert_result =
        attrs
        |> Redaction.event()
        |> AuditLogWorker.new(meta: %{tenant_id: tenant_id, action: action})
        |> Oban.insert()

      # The caller is an Ash notifier running after the mutation has already
      # committed, so a failed enqueue cannot be retried by rolling back. Surface
      # it loudly instead: the alternative is a committed financial mutation with
      # no audit record and no signal that one is missing.
      case insert_result do
        {:ok, _job} ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Audit log enqueue failed; mutation committed without an audit record. " <>
              "action=#{inspect(action)} tenant_id=#{inspect(tenant_id)} " <>
              "reason=#{inspect(reason)}"
          )

          :ok
      end
    rescue
      exception ->
        Logger.error(
          "Audit log enqueue failed; mutation committed without an audit record. " <>
            "action=#{inspect(action)} tenant_id=#{inspect(tenant_id)} " <>
            "exception=#{Exception.format(:error, exception, __STACKTRACE__)}"
        )

        :ok
    end
  end

  @doc """
  Logs an audit entry for a specific tenant. Used for explicit audit calls.

  ## Examples

      Backfill.Audit.log(tenant_id, %{
        actor_type: "user",
        actor_id: user.id,
        actor_label: user.email,
        action: "settings.updated",
        summary: "Updated company settings"
      })
  """
  @spec log(Ecto.UUID.t(), map()) :: :ok
  def log(tenant_id, attrs) when is_binary(tenant_id) and is_map(attrs) do
    attrs
    |> Map.put(:tenant_id, tenant_id)
    |> Map.put_new(:actor_type, "system")
    |> Map.put_new(:metadata, %{})
    |> log_async()
  end
end

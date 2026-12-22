# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.AuditLogWorker do
  @moduledoc """
  Oban worker for persisting audit log entries.

  Audit logs are enqueued via `Backfill.Audit.log_async/1` (from the
  AuditNotifier) or `Backfill.Audit.log/2` (explicit calls). Using Oban
  gives us persistence, retries, and observability — a fire-and-forget
  Task would silently lose entries on crashes.
  """
  use Oban.Worker, queue: :audit, max_attempts: 5, tags: ["audit"]

  alias Backfill.Audit.Redaction
  alias Backfill.Domains.Platform

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: attrs}) do
    # Redact old jobs before the original arguments can appear in an error.
    attrs = Redaction.event(attrs)
    tenant_id = attrs["tenant_id"]
    opts = [authorize?: false]
    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Platform.create_audit_log(attrs, opts) do
      {:ok, _log} ->
        :ok

      {:error, error} ->
        Logger.warning("[AuditLogWorker] Failed to create audit log: #{inspect(error)}",
          action: attrs["action"],
          resource_type: attrs["resource_type"]
        )

        {:error, error}
    end
  end
end

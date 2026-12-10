# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.NavCounts do
  @moduledoc """
  Efficient count queries for navigation badges.

  Counts are aggregated in PostgreSQL. The inbox and notification badges share
  one statement and one function-local tenant scope.
  """

  import Ash.Query

  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Resources.ImportJob
  alias Backfill.Resources.Notification
  alias Backfill.Resources.QuarantineRecord
  alias Backfill.Resources.TenantConnection

  @doc """
  Returns all navigation counts for a tenant in a single map.

  This is the primary function to use - call it once in your hook/mount
  rather than calling individual count functions.
  """
  def all(tenant_id) when is_binary(tenant_id) do
    %{
      open_inbox: open_inbox(tenant_id)
    }
  end

  def all(nil), do: %{}

  @doc """
  Count of unhealthy connections (degraded, unhealthy, or setup_failed).
  """
  def unhealthy_connections(tenant_id) do
    TenantConnection
    |> filter(health_status in [:degraded, :unhealthy, :setup_failed])
    |> Ash.count!(tenant: tenant_id)
  end

  @doc """
  Count of active imports (pending or running).
  """
  def active_imports(tenant_id) do
    ImportJob
    |> filter(status in [:pending, :running])
    |> Ash.count!(tenant: tenant_id)
  end

  @doc """
  Count of documents (canonical versions marked as latest).
  """
  def documents(tenant_id) do
    CanonicalVersion
    |> filter(latest == true)
    |> Ash.count!(tenant: tenant_id)
  end

  @doc """
  Count of open quarantine records.
  """
  def open_quarantine(tenant_id) do
    QuarantineRecord
    |> filter(status == :open and tenant_id == ^tenant_id)
    |> Ash.count!()
  end

  @doc """
  Count of open inbox items: open/in_progress tasks + pending bank transactions needing attention.
  """
  def open_inbox(tenant_id), do: badges(tenant_id, nil).open_inbox_count

  @doc """
  Fetches both shell badges in a single tenant-scoped database statement.
  A missing recipient gets no notification count.
  """
  def badges(tenant_id, user_id) do
    recipient =
      case Ecto.UUID.dump(user_id) do
        {:ok, uuid} -> uuid
        :error -> nil
      end

    [[open, unread]] =
      Repo.query!(
        "SELECT * FROM public.backfill_navigation_badges($1, $2)",
        [Ecto.UUID.dump!(tenant_id), recipient]
      ).rows

    %{open_inbox_count: open, unread_notification_count: unread}
  rescue
    _ -> %{open_inbox_count: 0, unread_notification_count: 0}
  end

  @doc """
  Count of journal entries (posted status).
  """
  def journal_entries(tenant_id) do
    JournalEntry
    |> filter(status == :posted)
    |> Ash.count!(tenant: tenant_id)
  end

  @doc """
  Count of draft journal entries.
  """
  def draft_journal_entries(tenant_id) do
    JournalEntry
    |> filter(status == :draft)
    |> Ash.count!(tenant: tenant_id)
  end

  @doc """
  Count of draft invoices.
  """
  def draft_invoices(tenant_id) do
    Invoice
    |> filter(status == :draft)
    |> Ash.count!(tenant: tenant_id)
  end

  @doc """
  Count of pending bank transactions.
  """
  def pending_bank_transactions(tenant_id, actor) do
    if Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") do
      BankTransaction
      |> Ash.Query.for_read(:pending)
      |> Ash.count!(tenant: tenant_id, actor: actor)
    else
      0
    end
  end

  @doc """
  Count of unread notifications for a specific user in a tenant.
  """
  def unread_notifications(tenant_id, user_id) when is_binary(user_id) do
    Notification
    |> filter((user_id == ^user_id or is_nil(user_id)) and is_nil(read_at))
    |> Ash.count!(tenant: tenant_id, authorize?: false)
  rescue
    _ -> 0
  end

  def unread_notifications(_tenant_id, _user_id), do: 0
end

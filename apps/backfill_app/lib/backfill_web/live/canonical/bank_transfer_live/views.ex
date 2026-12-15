# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BankTransferLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.BankTransferLive.EditorForm
  alias BackfillWeb.Components.ActivityTab
  alias BackfillWeb.Components.JournalEntriesTab
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.ListConfigs.BankTransferListConfig
  alias BackfillWeb.ListViewConfig
  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.Formatting,
    only: [format_currency: 2, format_date: 1, format_source: 1, truncate_id: 1]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  # ============================================================================
  # Transfer Row Cells
  # ============================================================================

  attr(:transfer, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:account_options, :list, required: true)

  defp transfer_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(amount)}>
        <.transfer_cell_content transfer={@transfer} column={col_id} account_options={@account_options} />
    </DataTable.cells>
    """
  end

  attr(:transfer, :map, required: true)
  attr(:column, :string, required: true)
  attr(:account_options, :list, default: [])

  defp transfer_cell_content(%{column: "transfer_date"} = assigns) do
    ~H"""
    <span>{format_date(@transfer.transfer_date)}</span>
    """
  end

  defp transfer_cell_content(%{column: "transfer_number"} = assigns) do
    ~H"""
    <span>{RecordDisplay.label(@transfer)}</span>
    """
  end

  defp transfer_cell_content(%{column: "transfer_id"} = assigns) do
    ~H"""
    <span class="font-mono">{truncate_id(@transfer.source_id)}</span>
    """
  end

  defp transfer_cell_content(%{column: "from_account_id"} = assigns) do
    ~H"""
    <span>{get_account_name(@transfer.from_account, @account_options)}</span>
    """
  end

  defp transfer_cell_content(%{column: "to_account_id"} = assigns) do
    ~H"""
    <span>{get_account_name(@transfer.to_account, @account_options)}</span>
    """
  end

  defp transfer_cell_content(%{column: "amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_currency(@transfer.amount, @transfer.currency)}</span>
    """
  end

  defp transfer_cell_content(%{column: "status"} = assigns) do
    ~H"""
    <.status_badge status={@transfer.status} />
    """
  end

  defp transfer_cell_content(%{column: "memo"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">{@transfer.memo || "—"}</span>
    """
  end

  defp transfer_cell_content(%{column: "source_system"} = assigns) do
    ~H"""
    <span>{format_source(@transfer.source_system)}</span>
    """
  end

  defp transfer_cell_content(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@transfer.currency || "—"}</span>
    """
  end

  defp transfer_cell_content(assigns) do
    ~H"""
    <span>—</span>
    """
  end

  # ============================================================================
  # Transfer Overview
  # ============================================================================

  attr(:transfer, :any, required: true)
  attr(:account_options, :list, default: [])

  defp transfer_overview(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Transfer Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">From Account</dt>
            <dd class="font-medium">{get_account_name(@transfer.from_account, @account_options)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Date</dt>
            <dd>{format_date(@transfer.transfer_date)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">To Account</dt>
            <dd class="font-medium">{get_account_name(@transfer.to_account, @account_options)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd class="font-medium">{@transfer.currency}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Source</dt>
            <dd>{Formatting.format_source(@transfer.source_system)}</dd>
          </div>
          <%= if @transfer.memo do %>
            <div class="col-span-2">
              <dt class="text-base-content/60">Memo</dt>
              <dd>{@transfer.memo}</dd>
            </div>
          <% end %>
        </dl>
      </div>
    </div>
    """
  end

  attr(:transfer, :map, required: true)

  defp transfer_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.status_badge status={@transfer.status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{Formatting.format_source(@transfer.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{Formatting.format_datetime(@transfer.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{Formatting.format_datetime(@transfer.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp get_account_name(nil, _options), do: "—"

  defp get_account_name(account, _options) when is_struct(account) do
    account.name || "Unknown"
  end

  defp get_account_name(account_id, options) when is_binary(account_id) do
    case Enum.find(options, fn opt -> opt.id == account_id end) do
      %{name: name} -> name
      _ -> "Unknown"
    end
  end

  defp get_account_name(_, _), do: "—"
end

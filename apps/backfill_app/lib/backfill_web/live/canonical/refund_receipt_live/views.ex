# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.RefundReceiptLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.RefundReceiptLive.EditorForm
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.ListConfigs.RefundReceiptListConfig
  alias BackfillWeb.ListViewConfig
  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.Formatting,
    only: [
      format_source: 1,
      format_currency: 2,
      format_date: 1,
      format_datetime: 1,
      truncate_id: 1
    ]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  # ============================================================================
  # Row Cells
  # ============================================================================

  attr(:receipt, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:customers, :map, required: true)

  defp receipt_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(total_amount net_amount)}>
        <.cell_content receipt={@receipt} column={col_id} customers={@customers} />
    </DataTable.cells>
    """
  end

  attr(:receipt, :map, required: true)
  attr(:column, :string, required: true)
  attr(:customers, :map, required: true)

  defp cell_content(%{column: "document_date"} = assigns) do
    ~H"""
    <span class="text-base-content/70">
      {format_date(@receipt.document_date || @receipt.refund_date)}
    </span>
    """
  end

  defp cell_content(%{column: "refund_date"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{format_datetime(@receipt.refund_date)}</span>
    """
  end

  defp cell_content(%{column: "document_number"} = assigns) do
    ~H"""
    <span class="font-medium">{RecordDisplay.label(@receipt)}</span>
    """
  end

  defp cell_content(%{column: "customer_name"} = assigns) do
    customer = Map.get(assigns.customers, assigns.receipt.customer_id)
    assigns = assign(assigns, :customer, customer)

    ~H"""
    <span>{if @customer, do: @customer.name, else: "-"}</span>
    """
  end

  defp cell_content(%{column: "total_amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_currency(@receipt.total_amount, @receipt.currency)}</span>
    """
  end

  defp cell_content(%{column: "reason"} = assigns) do
    ~H"""
    <span class="capitalize">{format_reason(@receipt.reason)}</span>
    """
  end

  defp cell_content(%{column: "status"} = assigns) do
    ~H"""
    <.status_badge status={@receipt.status} />
    """
  end

  defp cell_content(%{column: "net_amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_currency(@receipt.net_amount, @receipt.currency)}</span>
    """
  end

  defp cell_content(%{column: "source_system"} = assigns) do
    ~H"""
    <span>{format_source(@receipt.source_system)}</span>
    """
  end

  defp cell_content(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{format_datetime(@receipt.inserted_at)}</span>
    """
  end

  defp cell_content(assigns) do
    ~H"""
    <span>-</span>
    """
  end

  # ============================================================================
  # Group Labels
  # ============================================================================

  attr(:group_by, :string, required: true)
  attr(:group_key, :any, required: true)

  defp group_label(assigns) do
    ~H"""
    <span class="font-medium">{@group_key || "Unknown"}</span>
    """
  end

  # ============================================================================
  # Detail Components
  # ============================================================================

  attr(:receipt, :map, required: true)
  attr(:customer, :map, default: nil)
  attr(:line_items, :list, default: [])

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Refund Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div :if={@customer}>
            <dt class="text-base-content/60">Customer</dt>
            <dd>
              <.link
                navigate={~p"/customers/#{@customer.id}"}
                class="text-sm text-primary hover:underline"
              >
                {@customer.name}
              </.link>
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Refund Date</dt>
            <dd>{format_date(@receipt.refund_date || @receipt.document_date)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Reason</dt>
            <dd class="capitalize">{format_reason(@receipt.reason)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd>{@receipt.currency}</dd>
          </div>
          <div :if={@receipt.payment_id}>
            <dt class="text-base-content/60">Payment ID</dt>
            <dd class="truncate" title={@receipt.payment_id}>{@receipt.payment_id}</dd>
          </div>
          <div :if={@receipt.charge_id}>
            <dt class="text-base-content/60">Charge ID</dt>
            <dd class="truncate" title={@receipt.charge_id}>{@receipt.charge_id}</dd>
          </div>
        </dl>

        <.document_addresses document={@receipt} />
      </div>

      <DocumentTable.line_items lines={@line_items} currency={@receipt.currency} />
    </div>
    """
  end

  attr(:receipt, :map, required: true)

  defp summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-3">Summary</h3>
      <dl class="space-y-2 text-sm">
        <div class="flex justify-between">
          <dt class="text-base-content/60">Source</dt>
          <dd>{format_source(@receipt.source_system)}</dd>
        </div>
        <div class="flex justify-between">
          <dt class="text-base-content/60">Source ID</dt>
          <dd class="text-right truncate max-w-[150px]" title={@receipt.source_id}>
            {truncate_id(@receipt.source_id)}
          </dd>
        </div>
        <div :if={@receipt.connection_id} class="flex justify-between">
          <dt class="text-base-content/60">Connection</dt>
          <dd class="text-right truncate max-w-[150px]" title={@receipt.connection_id}>
            {truncate_id(@receipt.connection_id)}
          </dd>
        </div>
        <div
          :if={@receipt.fee_amount || @receipt.net_amount || @receipt.balance_transaction_id}
          class="border-t border-neutral pt-2 space-y-2"
        >
          <div :if={@receipt.fee_amount} class="flex justify-between">
            <dt class="text-base-content/60">Fee</dt>
            <dd class="tabular-nums">{format_currency(@receipt.fee_amount, @receipt.currency)}</dd>
          </div>
          <div :if={@receipt.net_amount} class="flex justify-between font-medium">
            <dt class="text-base-content/60">Net</dt>
            <dd class="tabular-nums">{format_currency(@receipt.net_amount, @receipt.currency)}</dd>
          </div>
          <div :if={@receipt.balance_transaction_id} class="flex justify-between gap-3">
            <dt class="text-base-content/60">Balance Txn</dt>
            <dd class="text-right truncate max-w-[150px]" title={@receipt.balance_transaction_id}>
              {@receipt.balance_transaction_id}
            </dd>
          </div>
        </div>
        <div
          :if={@receipt.source_currency && @receipt.source_currency != @receipt.currency}
          class="border-t border-neutral pt-2 space-y-2"
        >
          <div class="flex justify-between">
            <dt class="text-base-content/60">Source Currency</dt>
            <dd>{@receipt.source_currency}</dd>
          </div>
          <div :if={@receipt.settlement_currency} class="flex justify-between">
            <dt class="text-base-content/60">Settlement</dt>
            <dd>{@receipt.settlement_currency}</dd>
          </div>
          <div :if={@receipt.exchange_rate} class="flex justify-between">
            <dt class="text-base-content/60">Exchange Rate</dt>
            <dd class="tabular-nums">{Decimal.to_string(@receipt.exchange_rate)}</dd>
          </div>
        </div>
        <div class="flex justify-between">
          <dt class="text-base-content/60">Created</dt>
          <dd>{format_datetime(@receipt.inserted_at)}</dd>
        </div>
        <div class="flex justify-between">
          <dt class="text-base-content/60">Updated</dt>
          <dd>{format_datetime(@receipt.updated_at)}</dd>
        </div>
      </dl>
    </div>
    """
  end

  defp format_reason(nil), do: "-"
  defp format_reason(reason), do: String.replace(reason, "_", " ")
end

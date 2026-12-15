# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CustomerLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.CustomerLive.EditorForm
  alias BackfillWeb.Components.ActivityTab
  alias BackfillWeb.Components.AddressBook
  alias BackfillWeb.Components.CounterpartyBalancePanel
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.StatusBadge
  alias BackfillWeb.ListConfigs.CustomerListConfig
  alias BackfillWeb.ListViewConfig

  import BackfillWeb.Helpers.Formatting,
    only: [
      format_source: 1,
      format_currency: 2,
      format_date: 1,
      format_datetime: 1
    ]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  # ============================================================================
  # Customer Row Cells
  # ============================================================================

  attr(:customer, :map, required: true)
  attr(:visible_columns, :list, required: true)

  defp customer_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(balance)}>
        <.cell_content customer={@customer} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:customer, :map, required: true)
  attr(:column, :string, required: true)

  defp cell_content(%{column: "name"} = assigns) do
    ~H"""
    <span class="font-medium">{RecordDisplay.label(@customer)}</span>
    """
  end

  defp cell_content(%{column: "email"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">{@customer.email || "-"}</span>
    """
  end

  defp cell_content(%{column: "company_name"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">{@customer.company_name || "-"}</span>
    """
  end

  defp cell_content(%{column: "phone"} = assigns) do
    ~H"""
    <span>{@customer.phone || "-"}</span>
    """
  end

  defp cell_content(%{column: "balance"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_amount(Map.get(@customer, :balance), @customer.currency)}</span>
    """
  end

  defp cell_content(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@customer.currency || "-"}</span>
    """
  end

  defp cell_content(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{format_source(@customer.source_system)}</span>
    """
  end

  defp cell_content(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-xs text-base-content/60">{format_datetime(@customer.inserted_at)}</span>
    """
  end

  defp cell_content(assigns) do
    ~H"""
    <span>-</span>
    """
  end

  # ============================================================================
  # Group Label
  # ============================================================================

  attr(:group_by, :string, required: true)
  attr(:group_key, :any, required: true)

  defp group_label(%{group_by: "source_system"} = assigns) do
    ~H"""
    <span>{format_source(@group_key)}</span>
    """
  end

  defp group_label(assigns) do
    ~H"""
    <span>{@group_key || "Unknown"}</span>
    """
  end

  # ============================================================================
  # Tab Components
  # ============================================================================

  attr(:tenant, :map, required: true)
  attr(:actor, :any, default: nil)
  attr(:customer, :map, required: true)
  attr(:invoices, :list, required: true)
  attr(:payments, :list, required: true)
  attr(:credit_memos, :list, required: true)
  attr(:sales_receipts, :list, required: true)
  attr(:refund_receipts, :list, required: true)
  attr(:invoice_count, :integer, required: true)
  attr(:payment_count, :integer, required: true)
  attr(:credit_memo_count, :integer, required: true)
  attr(:sales_receipt_count, :integer, required: true)
  attr(:refund_receipt_count, :integer, required: true)

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Customer Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Name</dt>
            <dd class="font-medium">{@customer.name}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Company</dt>
            <dd class="font-medium">{@customer.company_name || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Email</dt>
            <dd>{@customer.email || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Phone</dt>
            <dd>{@customer.phone || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd>{@customer.currency || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Source ID</dt>
            <dd class="truncate" title={@customer.source_id}>{@customer.source_id}</dd>
          </div>
        </dl>
      </div>

      <.live_component
        module={AddressBook}
        id={"customer-addresses-#{@customer.id}"}
        tenant={@tenant}
        actor={@actor}
        addressable_type="customer"
        addressable_id={@customer.id}
      />

      <%!-- Transactions --%>
      <DocumentTable.transaction_section
        title="Invoices"
        count={@invoice_count}
        view_all_path={~p"/invoices?customer_id=#{@customer.id}"}
        empty_message="No invoices found"
        records={@invoices}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Doc #</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Balance Due</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={invoice}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/invoices/#{invoice.id}"} class="text-primary hover:underline">
              {RecordDisplay.label(invoice)}
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70">{format_date(invoice.document_date)}</td>
          <td class="px-3 py-2 text-sm text-right tabular-nums">{format_currency(invoice.total_amount, invoice.currency)}</td>
          <td class="px-3 py-2 text-sm text-right tabular-nums">{format_currency(invoice.balance_due, invoice.currency)}</td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={invoice.approval_status} /></td>
        </:row>
      </DocumentTable.transaction_section>

      <DocumentTable.transaction_section
        title="Payments"
        count={@payment_count}
        view_all_path={~p"/payments?customer_id=#{@customer.id}"}
        empty_message="No payments found"
        records={@payments}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Source ID</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={payment}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/payments/#{payment.id}"} class="text-primary hover:underline">
              {RecordDisplay.label(payment)}
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70">{format_datetime(payment.occurred_at)}</td>
          <td class="px-3 py-2 text-sm text-right tabular-nums">{format_currency(payment.amount, payment.currency)}</td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={payment.status} /></td>
        </:row>
      </DocumentTable.transaction_section>

      <DocumentTable.transaction_section
        title="Credit Memos"
        count={@credit_memo_count}
        view_all_path={~p"/credit-memos?customer_id=#{@customer.id}"}
        empty_message="No credit memos found"
        records={@credit_memos}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Doc #</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Remaining</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={cm}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/credit-memos/#{cm.id}"} class="text-primary hover:underline">
              {RecordDisplay.label(cm)}
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70">{format_datetime(cm.issued_at)}</td>
          <td class="px-3 py-2 text-sm text-right tabular-nums">{format_currency(cm.total_amount, cm.currency)}</td>
          <td class="px-3 py-2 text-sm text-right tabular-nums">{format_currency(cm.amount_remaining, cm.currency)}</td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={cm.application_status} /></td>
        </:row>
      </DocumentTable.transaction_section>

      <DocumentTable.transaction_section
        title="Sales Receipts"
        count={@sales_receipt_count}
        view_all_path={~p"/sales-receipts?customer_id=#{@customer.id}"}
        empty_message="No sales receipts found"
        records={@sales_receipts}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Doc #</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={sr}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/sales-receipts/#{sr.id}"} class="text-primary hover:underline">
              {RecordDisplay.label(sr)}
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70">{format_date(sr.receipt_date)}</td>
          <td class="px-3 py-2 text-sm text-right tabular-nums">{format_currency(sr.total_amount || sr.amount, sr.currency)}</td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={sr.approval_status} /></td>
        </:row>
      </DocumentTable.transaction_section>

      <DocumentTable.transaction_section
        title="Refund Receipts"
        count={@refund_receipt_count}
        view_all_path={~p"/refund-receipts?customer_id=#{@customer.id}"}
        empty_message="No refund receipts found"
        records={@refund_receipts}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Doc #</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={rr}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/refund-receipts/#{rr.id}"} class="text-primary hover:underline">
              {RecordDisplay.label(rr)}
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70">{format_datetime(rr.refund_date)}</td>
          <td class="px-3 py-2 text-sm text-right tabular-nums">{format_currency(rr.total_amount, rr.currency)}</td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={rr.status} /></td>
        </:row>
      </DocumentTable.transaction_section>
    </div>
    """
  end

  defp customer_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{format_source(@customer.source_system)}</span>
        </div>
        <%= if @customer.currency do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Currency</span>
            <span>{@customer.currency}</span>
          </div>
        <% end %>
        <%= if @customer.tax_exempt do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Tax Exempt</span>
            <span>{@customer.tax_exempt}</span>
          </div>
        <% end %>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@customer.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{format_datetime(@customer.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Formatting Helpers
  # ============================================================================

  defp format_amount(nil, _), do: "-"
  defp format_amount(amount, currency), do: format_currency(amount, currency)
end

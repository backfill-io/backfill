# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesReceiptLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.NavVisibility
  alias BackfillWeb.Canonical.SalesReceiptLive.Data
  alias BackfillWeb.Canonical.SalesReceiptLive.EditorForm
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.SalesDocumentForm
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.ListConfigs.SalesReceiptListConfig
  import BackfillWeb.Components.StatusBadge

  embed_templates("page.html")

  def render(assigns) do
    visible_cols =
      Enum.filter(assigns.all_columns, fn col ->
        col.id in assigns.visible_columns
      end)

    assigns = assign(assigns, :visible_cols, visible_cols)

    page(assigns)
  end

  # ============================================================================
  # Sales Receipt Detail
  # ============================================================================

  attr(:receipt, :any, required: true)
  attr(:line_items, :list, default: [])

  defp sales_receipt_detail(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Sales Receipt Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Customer</dt>
            <dd class="font-medium">{@receipt.customer_name || "—"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Date</dt>
            <dd class="font-medium">{Formatting.format_date(@receipt.receipt_date)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Category</dt>
            <dd class="font-medium">{format_category(@receipt.category) || "—"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd class="font-medium">{@receipt.currency}</dd>
          </div>
          <%= if @receipt.description do %>
            <div class="col-span-2">
              <dt class="text-base-content/60">Description</dt>
              <dd>{@receipt.description}</dd>
            </div>
          <% end %>
        </dl>

        <.document_addresses document={@receipt} />
      </div>

      <DocumentTable.line_items lines={@line_items} currency={@receipt.currency} />
    </div>
    """
  end

  # ============================================================================
  # Row Cells
  # ============================================================================

  attr(:receipt, :map, required: true)
  attr(:receipt_row, :map, required: true)
  attr(:column, :string, required: true)

  defp receipt_cell(%{column: "receipt_date"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{Formatting.format_date(@receipt.receipt_date)}</span>
    """
  end

  defp receipt_cell(%{column: "document_number"} = assigns) do
    ~H"""
    <span class="font-medium">{sales_receipt_display(@receipt)}</span>
    """
  end

  defp receipt_cell(%{column: "customer_name"} = assigns) do
    ~H"""
    <span>{DataTable.row_value(@receipt_row, "customer_name", @receipt.customer_name || "—")}</span>
    """
  end

  defp receipt_cell(%{column: "description"} = assigns) do
    ~H"""
    <span class="text-base-content/70 truncate max-w-xs">{@receipt.description || "—"}</span>
    """
  end

  defp receipt_cell(%{column: "amount"} = assigns) do
    ~H"""
    <span>
      {Formatting.format_currency(@receipt.total_amount || @receipt.amount, @receipt.currency)}
    </span>
    """
  end

  defp receipt_cell(%{column: "category"} = assigns) do
    ~H"""
    <span class={[
      "badge badge-sm",
      @receipt.category == "services" && "badge-primary",
      @receipt.category == "product_sales" && "badge-secondary",
      @receipt.category == "consulting" && "badge-accent",
      @receipt.category not in ["services", "product_sales", "consulting"] && "badge-ghost"
    ]}>
      {format_category(@receipt.category)}
    </span>
    """
  end

  defp receipt_cell(%{column: "approval_status"} = assigns) do
    ~H"""
    <.status_badge status={@receipt.approval_status} />
    """
  end

  defp receipt_cell(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@receipt.currency || "—"}</span>
    """
  end

  defp receipt_cell(%{column: "payment_method"} = assigns) do
    ~H"""
    <span>{DataTable.row_value(@receipt_row, "payment_method", "—")}</span>
    """
  end

  defp receipt_cell(%{column: "source_system"} = assigns) do
    ~H"""
    <span>{Formatting.format_source(@receipt.source_system)}</span>
    """
  end

  defp receipt_cell(assigns) do
    ~H"""
    <span>—</span>
    """
  end

  # ============================================================================
  # Summary Panel
  # ============================================================================

  attr(:receipt, :map, required: true)

  defp summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-3">Summary</h3>
      <dl class="space-y-2 text-sm">
        <div class="flex justify-between">
          <dt class="text-base-content/60">Source</dt>
          <dd>{Formatting.format_source(@receipt.source_system)}</dd>
        </div>
        <div class="flex justify-between">
          <dt class="text-base-content/60">Source ID</dt>
          <dd class="text-right truncate max-w-[150px]" title={@receipt.source_id}>
            {Formatting.truncate_id(@receipt.source_id)}
          </dd>
        </div>
        <div :if={receipt_number(@receipt)} class="flex justify-between">
          <dt class="text-base-content/60">Receipt #</dt>
          <dd>{receipt_number(@receipt)}</dd>
        </div>
        <div :if={@receipt.deposit_account_id} class="flex justify-between">
          <dt class="text-base-content/60">Deposit Account</dt>
          <dd class="text-right truncate max-w-[150px]" title={@receipt.deposit_account_id}>
            {Formatting.truncate_id(@receipt.deposit_account_id)}
          </dd>
        </div>
        <div class="flex justify-between">
          <dt class="text-base-content/60">Created</dt>
          <dd>{Formatting.format_datetime(@receipt.inserted_at)}</dd>
        </div>
        <div class="flex justify-between">
          <dt class="text-base-content/60">Updated</dt>
          <dd>{Formatting.format_datetime(@receipt.updated_at)}</dd>
        </div>
      </dl>
    </div>
    """
  end

  def sales_receipt_display(receipt),
    do: receipt_number(receipt) || receipt.customer_name || Formatting.truncate_id(receipt.id)

  defp receipt_number(receipt), do: receipt.document_number || receipt.receipt_number

  def format_category(nil), do: "—"
  def format_category("services"), do: "Services"
  def format_category("product_sales"), do: "Product Sales"
  def format_category("consulting"), do: "Consulting"
  def format_category("interest"), do: "Interest"
  def format_category("rental"), do: "Rental"
  def format_category("royalties"), do: "Royalties"
  def format_category("other"), do: "Other"
  def format_category(cat), do: cat

  defp format_group_label("category", key), do: key
  defp format_group_label("status", key), do: key
  defp format_group_label(_, key), do: key || "Unknown"
end

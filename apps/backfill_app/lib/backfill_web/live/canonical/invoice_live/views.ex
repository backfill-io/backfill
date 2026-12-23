# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.NavVisibility
  alias Backfill.Resources.CanonicalUtils
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.ListConfigs.InvoiceListConfig
  alias BackfillWeb.ListViewConfig

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [get_customer_name: 2, format_date: 1]

  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.Formatting,
    only: [format_source: 1, format_datetime: 1]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  # ============================================================================
  # Invoice Row Cells
  # ============================================================================

  attr(:invoice, :map, required: true)
  attr(:invoice_row, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:customers, :list, required: true)

  defp invoice_cells(assigns) do
    ~H"""
    <%= for col_id <- @visible_columns do %>
      <td
        id={"invoice-#{@invoice.id}-#{col_id}"}
        class={["px-4 py-3 text-sm", column_align_class(col_id)]}
      >
        <.cell_content
          invoice={@invoice}
          invoice_row={@invoice_row}
          column={col_id}
          customers={@customers}
        />
      </td>
    <% end %>
    """
  end

  attr(:invoice, :map, required: true)
  attr(:invoice_row, :map, required: true)
  attr(:column, :string, required: true)
  attr(:customers, :list, required: true)

  defp cell_content(%{column: "document_date"} = assigns) do
    ~H"""
    <span>{format_date(@invoice.document_date)}</span>
    """
  end

  defp cell_content(%{column: "document_number"} = assigns) do
    ~H"""
    <span class="font-medium">{invoice_display(@invoice)}</span>
    """
  end

  defp cell_content(%{column: "customer"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">{get_customer_name(@invoice, @customers)}</span>
    """
  end

  defp cell_content(%{column: "due_date"} = assigns) do
    ~H"""
    <span>{format_date(row_date(@invoice_row, "due_date", @invoice.effective_date))}</span>
    """
  end

  defp cell_content(%{column: "effective_date"} = assigns) do
    ~H"""
    <span>{format_date(@invoice.effective_date)}</span>
    """
  end

  defp cell_content(%{column: "total_amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">
      {Formatting.format_currency(@invoice.total_amount, @invoice.currency)}
    </span>
    """
  end

  defp cell_content(%{column: "tax_amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">
      {Formatting.format_currency(@invoice.tax_amount, @invoice.currency)}
    </span>
    """
  end

  defp cell_content(%{column: "balance_due"} = assigns) do
    ~H"""
    <span class="tabular-nums">
      {Formatting.format_currency(invoice_balance(@invoice), @invoice.currency)}
    </span>
    """
  end

  defp cell_content(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@invoice.currency}</span>
    """
  end

  defp cell_content(%{column: "approval_status"} = assigns) do
    ~H"""
    <%= if @invoice.approval_status == :approved do %>
      <.status_badge status={@invoice.payment_status || :unpaid} />
    <% else %>
      <.status_badge status={@invoice.approval_status} />
    <% end %>
    """
  end

  defp cell_content(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{format_source(@invoice.source_system)}</span>
    """
  end

  defp cell_content(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-xs text-base-content/60">{format_datetime(@invoice.inserted_at)}</span>
    """
  end

  defp cell_content(assigns) do
    ~H"""
    <span>-</span>
    """
  end

  defp column_align_class("total_amount"), do: "text-right"
  defp column_align_class("tax_amount"), do: "text-right"
  defp column_align_class("balance_due"), do: "text-right"
  defp column_align_class(_), do: ""

  defp row_date(row, key, fallback) do
    row
    |> DataTable.row_value(key, fallback)
    |> CanonicalUtils.to_date()
  end

  # ============================================================================
  # Group Label
  # ============================================================================

  attr(:group_by, :string, required: true)
  attr(:group_key, :any, required: true)

  defp group_label(%{group_by: "approval_status"} = assigns) do
    ~H"""
    <.status_badge status={@group_key} />
    """
  end

  defp group_label(%{group_by: "customer_id"} = assigns) do
    ~H"""
    <span>{@group_key || "No Customer"}</span>
    """
  end

  defp group_label(%{group_by: "month"} = assigns) do
    ~H"""
    <span>{@group_key || "No Date"}</span>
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

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Invoice Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Customer</dt>
            <dd class="font-medium">
              <%= if @customer do %>
                <.link
                  navigate={~p"/customers/#{@customer.id}"}
                  class="text-sm text-primary hover:underline"
                >
                  {@customer.name}
                </.link>
              <% else %>
                -
              <% end %>
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Document Number</dt>
            <dd class="font-medium">{DocumentReference.visible(@invoice.document_number) || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Invoice Date</dt>
            <dd class="font-medium">{format_date(@invoice.document_date) || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Due Date</dt>
            <dd id="invoice-detail-due-date" class="font-medium">{format_date(@due_date) || "-"}</dd>
          </div>
          <%= if @terms do %>
            <div>
              <dt class="text-base-content/60">Terms</dt>
              <dd class="font-medium">{format_terms(@terms)}</dd>
            </div>
          <% end %>
        </dl>

        <.document_addresses document={@invoice} />
      </div>

      <%= if @dimensions != %{} do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Dimensions</h3>
          <dl class="grid grid-cols-2 gap-4 text-sm">
            <%= if @dimensions["class"] do %>
              <div>
                <dt class="text-base-content/60">Class</dt>
                <dd class="font-medium">{@dimensions["class"]}</dd>
              </div>
            <% end %>
            <%= if @dimensions["location"] do %>
              <div>
                <dt class="text-base-content/60">Location</dt>
                <dd class="font-medium">{@dimensions["location"]}</dd>
              </div>
            <% end %>
          </dl>
        </div>
      <% end %>

      <DocumentTable.line_items lines={@line_items} currency={@invoice.currency}>
        <:product :let={line}>
          <% item_id = line["product_id"] || get_in(line, ["metadata", "item_id"]) || line["item_id"] %>
          <%= if item = item_id && @items_map[item_id] do %>
            <.link navigate={~p"/items/#{item.id}"} class="link link-hover link-primary">{item.name}</.link>
          <% else %>
            -
          <% end %>
        </:product>
      </DocumentTable.line_items>

      <%= if @invoice.period_start || @invoice.period_end do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Billing Period</h3>
          <dl class="grid grid-cols-2 gap-4 text-sm">
            <div>
              <dt class="text-base-content/60">Period Start</dt>
              <dd>{format_datetime(@invoice.period_start) || "-"}</dd>
            </div>
            <div>
              <dt class="text-base-content/60">Period End</dt>
              <dd>{format_datetime(@invoice.period_end) || "-"}</dd>
            </div>
            <%= if @invoice.subscription_id do %>
              <div class="col-span-2">
                <dt class="text-base-content/60">Subscription ID</dt>
                <dd class="truncate" title={@invoice.subscription_id}>{@invoice.subscription_id}</dd>
              </div>
            <% end %>
          </dl>
        </div>
      <% end %>
    </div>
    """
  end

  defp invoice_balance(%{balance_due: %Decimal{} = balance}), do: balance
  defp invoice_balance(%{approval_status: :approved, payment_status: :paid}), do: Decimal.new(0)

  defp invoice_balance(%{approval_status: :approved, payment_status: status} = invoice)
       when status in [nil, :unpaid, :partially_paid] do
    invoice.total_amount |> Decimal.sub(invoice.amount_paid || 0) |> Decimal.max(0)
  end

  defp invoice_balance(_invoice), do: nil

  defp invoice_summary_panel(assigns) do
    invoice = assigns.invoice

    assigns =
      assign(assigns,
        show_paid: invoice.amount_paid && Decimal.positive?(invoice.amount_paid),
        balance_due: if(invoice.approval_status == :approved, do: invoice_balance(invoice))
      )

    ~H"""
    <div
      id="invoice-summary-panel"
      class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden"
    >
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <%= if @invoice.approval_status == :approved do %>
            <.status_badge status={@invoice.payment_status || :unpaid} />
          <% else %>
            <.status_badge status={@invoice.approval_status} />
          <% end %>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{format_source(@invoice.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Currency</span>
          <span>{@invoice.currency}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@invoice.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{format_datetime(@invoice.updated_at)}</span>
        </div>
        <%= if @show_paid || @balance_due do %>
          <div class="border-t border-neutral pt-2 space-y-2">
            <div :if={@show_paid} id="invoice-summary-paid-row" class="flex justify-between">
              <span class="text-base-content/60">Paid</span>
              <span>{Formatting.format_currency(@invoice.amount_paid, @invoice.currency)}</span>
            </div>
            <div :if={@balance_due} id="invoice-summary-balance-due-row" class="flex justify-between font-medium">
              <span class="text-base-content/60">Balance Due</span>
              <span class="text-primary">
                {Formatting.format_currency(@balance_due, @invoice.currency)}
              </span>
            </div>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  defp format_terms("due_on_receipt"), do: "Due on Receipt"
  defp format_terms("net_15"), do: "Net 15"
  defp format_terms("net_30"), do: "Net 30"
  defp format_terms("net_60"), do: "Net 60"
  defp format_terms(nil), do: "-"
  defp format_terms(term) when is_binary(term), do: term
  defp format_terms(_), do: "-"

  def detail_line_items(lines) when is_list(lines) do
    # Both the detail and PDF totals deduct the discount. Other charges
    # such as shipping may only appear in the shared item table.
    Enum.reject(lines, &(&1["line_type"] == "discount"))
  end

  def detail_line_items(_lines), do: []

  defp invoice_display(invoice) do
    DocumentReference.label(invoice, :invoice)
  end
end

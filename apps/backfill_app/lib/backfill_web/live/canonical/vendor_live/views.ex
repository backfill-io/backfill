# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.VendorLive.EditorForm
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
  alias BackfillWeb.ListConfigs.VendorListConfig

  import BackfillWeb.Helpers.Formatting,
    only: [
      format_source: 1,
      format_currency: 2,
      format_date: 1,
      format_datetime: 1
    ]

  embed_templates("page.html")

  def render(assigns) do
    visible_cols =
      Enum.filter(assigns.all_columns, fn col ->
        col.id in assigns.visible_columns
      end)

    assigns = assign(assigns, :visible_cols, visible_cols)

    page(assigns)
  end

  attr(:vendor, :map, required: true)
  attr(:visible_columns, :list, required: true)

  defp vendor_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(balance)}>
        <.vendor_cell vendor={@vendor} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:vendor, :map, required: true)
  attr(:column, :string, required: true)

  defp vendor_cell(%{column: "id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@vendor.id}</span>
    """
  end

  defp vendor_cell(%{column: "name"} = assigns) do
    ~H"""
    <span class="font-medium">{RecordDisplay.label(@vendor)}</span>
    """
  end

  defp vendor_cell(%{column: "email"} = assigns) do
    ~H"""
    <span>{@vendor.email || "-"}</span>
    """
  end

  defp vendor_cell(%{column: "company_name"} = assigns) do
    ~H"""
    <span>{@vendor.company_name || "-"}</span>
    """
  end

  defp vendor_cell(%{column: "phone"} = assigns) do
    ~H"""
    <span>{@vendor.phone || "-"}</span>
    """
  end

  defp vendor_cell(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@vendor.currency || "-"}</span>
    """
  end

  defp vendor_cell(%{column: "default_expense_account_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@vendor.default_expense_account_id || "-"}</span>
    """
  end

  defp vendor_cell(%{column: "accounts_payable_account_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@vendor.accounts_payable_account_id || "-"}</span>
    """
  end

  defp vendor_cell(%{column: "category_ids"} = assigns) do
    ~H"""
    <span>{format_list(@vendor.category_ids)}</span>
    """
  end

  defp vendor_cell(%{column: "source_system"} = assigns) do
    ~H"""
    <span>{format_source(@vendor.source_system)}</span>
    """
  end

  defp vendor_cell(%{column: "vendor_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@vendor.source_id || "-"}</span>
    """
  end

  defp vendor_cell(%{column: "balance"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_balance(Map.get(@vendor, :balance), @vendor.currency)}</span>
    """
  end

  defp vendor_cell(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-xs text-base-content/60">{format_datetime(@vendor.inserted_at)}</span>
    """
  end

  defp vendor_cell(assigns) do
    ~H"""
    <span>-</span>
    """
  end

  defp format_list(values) when is_list(values) and values != [], do: Enum.join(values, ", ")
  defp format_list(_), do: "-"

  # ============================================================================
  # Tab Components
  # ============================================================================

  attr(:tenant, :map, required: true)
  attr(:actor, :any, default: nil)
  attr(:vendor, :map, required: true)
  attr(:bills, :list, required: true)
  attr(:bill_payments, :list, required: true)
  attr(:expenses, :list, required: true)
  attr(:credits, :list, required: true)
  attr(:bill_count, :integer, required: true)
  attr(:bill_payment_count, :integer, required: true)
  attr(:expense_count, :integer, required: true)
  attr(:credit_count, :integer, required: true)

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Vendor Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Name</dt>
            <dd class="font-medium"><%= @vendor.name %></dd>
          </div>
          <div>
            <dt class="text-base-content/60">Email</dt>
            <dd><%= @vendor.email || "-" %></dd>
          </div>
          <div>
            <dt class="text-base-content/60">Phone</dt>
            <dd><%= @vendor.phone || "-" %></dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd><%= @vendor.currency || "-" %></dd>
          </div>
          <div>
            <dt class="text-base-content/60">Source ID</dt>
            <dd class="truncate" title={@vendor.source_id}><%= @vendor.source_id %></dd>
          </div>
          <div>
            <dt class="text-base-content/60">Source System</dt>
            <dd><%= format_source(@vendor.source_system) %></dd>
          </div>
        </dl>
      </div>

      <.live_component
        module={AddressBook}
        id={"vendor-addresses-#{@vendor.id}"}
        tenant={@tenant}
        actor={@actor}
        addressable_type="vendor"
        addressable_id={@vendor.id}
      />

      <%!-- Transactions --%>
      <DocumentTable.transaction_section
        title="Bills"
        count={@bill_count}
        view_all_path={~p"/vendor-bills?vendor_id=#{@vendor.id}"}
        empty_message="No bills found"
        records={@bills}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Doc #</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={bill}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/vendor-bills/#{bill.id}"} class="text-primary hover:underline">
              <%= RecordDisplay.label(bill) %>
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70"><%= format_date(bill.bill_date) %></td>
          <td class="px-3 py-2 text-sm text-right tabular-nums"><%= format_currency(bill.total_amount, bill.currency) %></td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={bill.approval_status} /></td>
        </:row>
      </DocumentTable.transaction_section>

      <DocumentTable.transaction_section
        title="Bill Payments"
        count={@bill_payment_count}
        view_all_path={~p"/bill-payments?vendor_id=#{@vendor.id}"}
        empty_message="No bill payments found"
        records={@bill_payments}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Source ID</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={bp}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/bill-payments/#{bp.id}"} class="text-primary hover:underline">
              <%= RecordDisplay.label(bp) %>
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70"><%= format_date(bp.payment_date) %></td>
          <td class="px-3 py-2 text-sm text-right tabular-nums"><%= format_currency(bp.amount, bp.currency) %></td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={bp.status} /></td>
        </:row>
      </DocumentTable.transaction_section>

      <DocumentTable.transaction_section
        title="Expenses"
        count={@expense_count}
        view_all_path={~p"/expenses?vendor_id=#{@vendor.id}"}
        empty_message="No expenses found"
        records={@expenses}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Expense #</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={expense}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/expenses/#{expense.id}"} class="text-primary hover:underline">
              <%= RecordDisplay.label(expense) %>
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70"><%= format_date(expense.expense_date) %></td>
          <td class="px-3 py-2 text-sm text-right tabular-nums"><%= format_currency(expense.amount, expense.currency) %></td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={expense.approval_status} /></td>
        </:row>
      </DocumentTable.transaction_section>

      <DocumentTable.transaction_section
        title="Vendor Credits"
        count={@credit_count}
        view_all_path={~p"/vendor-credits?vendor_id=#{@vendor.id}"}
        empty_message="No vendor credits found"
        records={@credits}
      >
        <:header>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Doc #</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Date</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Amount</th>
          <th class="px-3 py-2 text-right text-xs font-medium text-base-content/60">Remaining</th>
          <th class="px-3 py-2 text-left text-xs font-medium text-base-content/60">Status</th>
        </:header>
        <:row :let={credit}>
          <td class="px-3 py-2 text-sm">
            <.link navigate={~p"/vendor-credits/#{credit.id}"} class="text-primary hover:underline">
              <%= RecordDisplay.label(credit) %>
            </.link>
          </td>
          <td class="px-3 py-2 text-sm text-base-content/70"><%= format_date(credit.credit_date) %></td>
          <td class="px-3 py-2 text-sm text-right tabular-nums"><%= format_currency(credit.total_amount, credit.currency) %></td>
          <td class="px-3 py-2 text-sm text-right tabular-nums"><%= format_currency(credit.amount_remaining, credit.currency) %></td>
          <td class="px-3 py-2 text-sm"><StatusBadge.status_badge status={credit.application_status} /></td>
        </:row>
      </DocumentTable.transaction_section>
    </div>
    """
  end

  attr(:vendor, :map, required: true)
  attr(:credit_balance, :any, default: nil)

  defp vendor_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span><%= format_source(@vendor.source_system) %></span>
        </div>
        <%= if @vendor.currency do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Currency</span>
            <span><%= @vendor.currency %></span>
          </div>
        <% end %>
        <%= if Map.get(@vendor, :balance) do %>
          <div class="flex justify-between font-medium">
            <span class="text-base-content/60">Balance</span>
            <span><%= format_balance(Map.get(@vendor, :balance), @vendor.currency) %></span>
          </div>
        <% end %>
        <%= if @credit_balance && Decimal.gt?(@credit_balance, 0) do %>
          <div class="flex justify-between font-medium text-success">
            <span class="text-base-content/60">Credit Balance</span>
            <span><%= format_currency(@credit_balance, @vendor.currency) %></span>
          </div>
        <% end %>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span><%= format_date(@vendor.inserted_at) %></span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span><%= format_date(@vendor.updated_at) %></span>
        </div>
      </div>
    </div>
    """
  end

  defp format_balance(nil, _), do: "-"
  defp format_balance(balance, currency), do: format_currency(balance, currency)

  defp group_records(records, nil), do: records

  defp group_records(records, "source_system") do
    Enum.group_by(records, fn r -> r.source_system || "unknown" end)
  end

  defp group_records(records, _), do: records

  # ============================================================================
  # Form Helpers
  # ============================================================================
end

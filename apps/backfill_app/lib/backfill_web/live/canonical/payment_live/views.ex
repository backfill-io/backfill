# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive.Views do
  @moduledoc """
  HEEx view components for PaymentLive.

  Contains the main page template, table row cells, form component,
  detail pane tabs, and display helper functions.
  """
  use BackfillWeb, :html

  alias Backfill.Finance.PaymentApplications
  alias BackfillWeb.Canonical.PaymentLive.Form
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Components.SlideOutPanel
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.ListConfigs.PaymentListConfig
  alias BackfillWeb.ListViewConfig

  import BackfillWeb.Components.StatusBadge
  import BackfillWeb.CoreComponents, only: [styled_select: 1, icon: 1]

  import BackfillWeb.Helpers.Formatting,
    only: [format_source: 1, format_currency: 2, format_datetime: 1, format_payment_method: 1]

  # ============================================================================
  # Main Page Template
  # ============================================================================

  def payment_page(assigns) do
    payment_page_template(assigns)
  end

  # ============================================================================
  # Payment Row Cells
  # ============================================================================

  attr(:payment, :map, required: true)
  attr(:payment_row, :map, required: true)
  attr(:visible_columns, :list, required: true)

  def payment_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(amount)}>
        <.cell_content payment={@payment} payment_row={@payment_row} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:payment, :map, required: true)
  attr(:payment_row, :map, required: true)
  attr(:column, :string, required: true)

  defp cell_content(%{column: "payment_date"} = assigns) do
    ~H"""
    <span>{format_date(DataTable.row_value(@payment_row, "payment_date", @payment.occurred_at || @payment.inserted_at))}</span>
    """
  end

  defp cell_content(%{column: "payment_number"} = assigns) do
    ~H"""
    <span class="font-medium">{payment_display(@payment, @payment_row)}</span>
    """
  end

  defp cell_content(%{column: "customer"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">{customer_label(@payment)}</span>
    """
  end

  defp cell_content(%{column: "payment_method"} = assigns) do
    ~H"""
    <span>{format_payment_method(DataTable.row_value(@payment_row, "payment_method", @payment.payment_method))}</span>
    """
  end

  defp cell_content(%{column: "amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_amount(DataTable.row_value(@payment_row, "amount", @payment.amount), DataTable.row_value(@payment_row, "currency", @payment.currency))}</span>
    <span
      :if={@payment_row["unapplied_amount"] && Decimal.positive?(@payment_row["unapplied_amount"])}
      id={"payment-unapplied-#{@payment.id}"}
      class="block text-xs text-base-content/70 tabular-nums"
    >
      {format_amount(@payment_row["unapplied_amount"], @payment.currency)} unapplied
    </span>
    """
  end

  defp cell_content(%{column: "currency"} = assigns) do
    ~H"""
    <span>{DataTable.row_value(@payment_row, "currency", @payment.currency)}</span>
    """
  end

  defp cell_content(%{column: "status"} = assigns) do
    ~H"""
    <.status_badge status={DataTable.row_value(@payment_row, "status", @payment.status)} />
    """
  end

  defp cell_content(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{format_source(DataTable.row_value(@payment_row, "source_system", @payment.source_system))}</span>
    """
  end

  defp cell_content(%{column: "reference"} = assigns) do
    cell_content(%{assigns | column: "reference_number"})
  end

  defp cell_content(%{column: "reference_number"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{DocumentReference.visible(DataTable.row_value(@payment_row, "reference_number", @payment.balance_transaction_id)) || "-"}</span>
    """
  end

  defp cell_content(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-xs text-base-content/60">{format_datetime(@payment.inserted_at)}</span>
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

  def group_label(%{group_by: "status"} = assigns) do
    ~H"""
    <.status_badge status={@group_key} />
    """
  end

  def group_label(%{group_by: "payment_method"} = assigns) do
    ~H"""
    <span>{format_payment_method(@group_key)}</span>
    """
  end

  def group_label(%{group_by: "month"} = assigns) do
    ~H"""
    <span>{@group_key || "No Date"}</span>
    """
  end

  def group_label(assigns) do
    ~H"""
    <span>{@group_key || "Unknown"}</span>
    """
  end

  # ============================================================================
  # Payment Form
  # ============================================================================

  attr(:form, :any, required: true)
  attr(:form_mode, :atom, required: true)
  attr(:party_source, :any, required: true)
  attr(:selected_customer_id, :string, default: "")
  attr(:invoice_page, :integer, required: true)
  attr(:more_invoices?, :boolean, required: true)
  attr(:customer_invoices, :list, default: [])
  attr(:allocations, :map, default: %{})
  attr(:deposit_account_id, :string, default: nil)
  attr(:deposit_account_options, :list, default: [])
  attr(:payment_form_command_token, :string, required: true)
  attr(:payment_dimensions, :list, required: true)

  def payment_form(assigns) do
    payment_form_template(assigns)
  end

  attr(:form, :any, required: true)
  attr(:allocations, :map, default: %{})
  attr(:selected_customer_id, :string, default: "")
  attr(:customer_invoices, :list, default: [])

  def payment_totals_panel(assigns) do
    payment_amount = parse_decimal(assigns.form[:amount].value) || Decimal.new(0)
    allocated_amount = Form.total_allocated(assigns.allocations)
    unapplied_amount = Form.unapplied_amount(assigns.allocations, assigns.form[:amount].value)
    currency = assigns.form[:currency].value

    assigns =
      assigns
      |> assign(:payment_amount, payment_amount)
      |> assign(:allocated_amount, allocated_amount)
      |> assign(:unapplied_amount, unapplied_amount)
      |> assign(:currency, currency)
      |> assign(:over_allocated?, Decimal.gt?(allocated_amount, payment_amount))
      |> assign(:has_customer?, assigns.selected_customer_id not in [nil, ""])

    ~H"""
    <div id="payment-form-totals-panel" class="overflow-hidden rounded-lg border border-neutral bg-base-200/50">
      <div class="border-b border-neutral bg-base-200/50 px-4 py-3">
        <h2 class="text-sm font-medium text-base-content">Draft totals</h2>
      </div>

      <div class="px-4 pb-3">
        <div class="mt-2 space-y-0">
          <div class="flex items-center justify-between gap-4 border-b border-base-300 py-3">
            <span class="text-sm text-base-content/70">Applied to invoices</span>
            <span class={["text-sm font-medium", Form.allocation_status_class(@allocations, @form[:amount].value)]}>
              {format_amount(@allocated_amount, @currency)}
            </span>
          </div>

          <div class="flex items-center justify-between gap-4 border-b border-base-300 py-3">
            <span class="text-sm text-base-content/70">Unapplied amount</span>
            <span class="text-sm font-medium text-base-content">
              {format_amount(@unapplied_amount, @currency)}
            </span>
          </div>

          <div class="flex items-center justify-between gap-4 border-t-2 border-base-300 pb-1 pt-3">
            <span class="text-sm font-medium text-base-content">Payment amount</span>
            <span class="text-base font-semibold text-base-content">
              {format_amount(@payment_amount, @currency)}
            </span>
          </div>
        </div>

        <p
          :if={@over_allocated?}
          class="mt-4 rounded border border-error/30 bg-error/10 px-3 py-2 text-xs text-error"
        >
          Applied invoices exceed the payment amount.
        </p>

        <p
          :if={!@over_allocated? && !@has_customer?}
          class="mt-4 rounded border border-base-300 px-3 py-2 text-xs text-base-content/70"
        >
          Select a customer to allocate this payment against open invoices.
        </p>

        <p
          :if={!@over_allocated? && @has_customer? && Enum.empty?(@customer_invoices)}
          class="mt-4 rounded border border-base-300 px-3 py-2 text-xs text-base-content/70"
        >
          No open invoices for this customer. The payment will remain unapplied.
        </p>
      </div>
    </div>
    """
  end

  defp parse_decimal(nil), do: nil
  defp parse_decimal(""), do: nil
  defp parse_decimal(%Decimal{} = decimal), do: decimal

  defp parse_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> decimal
      _ -> nil
    end
  end

  defp parse_decimal(value) when is_integer(value), do: Decimal.new(value)

  defp parse_decimal(value) when is_float(value), do: Decimal.from_float(value)

  # ============================================================================
  # Bulk Deposit Assignment Panel
  # ============================================================================

  attr(:selected_count, :integer, required: true)
  attr(:deposit_account_options, :list, required: true)
  attr(:bulk_deposit_account_id, :string, default: nil)

  def bulk_deposit_assignment_panel(assigns) do
    ~H"""
    <SlideOutPanel.slide_out_panel
      title="Assign Deposit Account"
      subtitle={"#{@selected_count} payment(s) selected"}
      on_close="close_bulk_deposit_assignment"
      size="md"
    >
      <div class="p-6 space-y-6">
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <p class="text-sm text-base-content/70 mb-4">
            Select a deposit account to assign to all selected payments.
            This is useful for CSV-imported payments that don't have a deposit account set.
          </p>
          <div>
            <label class="block text-sm font-medium text-base-content/70 mb-1">
              Deposit Account <span class="text-error">*</span>
            </label>
            <.live_component
              module={SearchableSelect}
              id="bulk-deposit-account-select"
              name="bulk_deposit_account_id"
              value={@bulk_deposit_account_id}
              options={@deposit_account_options}
              placeholder="Select deposit account..."
              on_select="bulk_deposit_account_selected"
            />
          </div>
        </div>
      </div>

      <:footer>
        <button
          type="button"
          phx-click="close_bulk_deposit_assignment"
          class="px-4 py-2 text-sm font-medium rounded-full bg-base-300 hover:bg-base-200 transition"
        >
          Cancel
        </button>
        <button
          type="button"
          phx-click="save_bulk_deposit_assignment"
          class="px-4 py-2 text-sm font-medium rounded-full bg-primary text-primary-content hover:bg-primary/90 transition"
        >
          Assign
        </button>
      </:footer>
    </SlideOutPanel.slide_out_panel>
    """
  end

  # ============================================================================
  # Detail Pane — Overview Tab
  # ============================================================================

  attr(:payment, :map, required: true)
  attr(:allocations, :list, required: true)

  def overview_tab(assigns) do
    assigns =
      assign(
        assigns,
        :unapplied_amount,
        PaymentApplications.unapplied(assigns.payment, assigns.allocations)
      )

    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Payment Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <%= if @payment.customer_id do %>
            <div>
              <dt class="text-base-content/60">Customer</dt>
              <dd class="truncate">
                <%= if @payment.customer do %>
                  <.link navigate={~p"/customers/#{@payment.customer.id}"} class="text-primary hover:underline">
                    {customer_label(@payment)}
                  </.link>
                <% else %>
                  Customer unavailable
                <% end %>
              </dd>
            </div>
          <% end %>
          <div>
            <dt class="text-base-content/60">Payment Date</dt>
            <dd class="font-medium">{format_datetime(@payment.occurred_at)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd class="font-medium">{@payment.currency}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Payment Method</dt>
            <dd class="font-medium">{format_payment_method(@payment.payment_method)}</dd>
          </div>
          <div :if={@payment.status == :completed}>
            <dt class="text-base-content/60">Unapplied amount</dt>
            <dd id="payment-unapplied" class="font-medium tabular-nums">
              {if @unapplied_amount, do: format_amount(@unapplied_amount, @payment.currency), else: "Review allocations"}
            </dd>
          </div>
        </dl>
      </div>

      <%= if Enum.any?(@allocations) do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Applied to Invoices</h3>
          <table id="payment-applied-invoices" class="w-full text-sm">
            <thead>
              <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
                <th class="text-left pb-2">Invoice</th>
                <th class="text-left pb-2">Status</th>
                <th class="text-right pb-2">Applied</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral/50">
              <%= for alloc <- @allocations do %>
                <tr>
                  <td class="py-2">
                    <%= if alloc.invoice do %>
                      <.link
                        navigate={~p"/invoices/#{alloc.invoice.id}"}
                        class="text-primary hover:underline font-medium"
                      >
                        {DocumentReference.label(alloc.invoice, :invoice)}
                      </.link>
                    <% else %>
                      <span class="text-base-content/60">{DocumentReference.visible(alloc.invoice_source_id) || "Invoice unavailable"}</span>
                    <% end %>
                  </td>
                  <td class="py-2">
                    <%= if alloc.invoice do %>
                      <.status_badge status={alloc.invoice.approval_status} />
                    <% else %>
                      -
                    <% end %>
                  </td>
                  <td class="py-2 text-right font-medium">
                    {format_amount(alloc.amount, @payment.currency)}
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>

      <%= if Map.get(@payment, :settlement_payout_id) do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Payout Settlement</h3>
          <dl class="grid grid-cols-2 gap-4 text-sm">
            <div class="col-span-2">
              <dt class="text-base-content/60">Settled in Payout</dt>
              <dd>
                <.link
                  navigate={~p"/payouts?q=#{Map.get(@payment, :settlement_payout_id)}"}
                  class="text-primary hover:underline"
                >
                  {Map.get(@payment, :settlement_payout_id)}
                </.link>
              </dd>
            </div>
          </dl>
        </div>
      <% end %>

      <%= if @payment.payment_method_details && @payment.payment_method_details != %{} do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Payment Method Details</h3>
          <dl class="grid grid-cols-2 gap-4 text-sm">
            <%= for {key, value} <- @payment.payment_method_details do %>
              <div>
                <dt class="text-base-content/60">{humanize(key)}</dt>
                <dd>{value}</dd>
              </div>
            <% end %>
          </dl>
        </div>
      <% end %>

    </div>
    """
  end

  # ============================================================================
  # Detail Pane — Summary Panel
  # ============================================================================

  attr(:payment, :map, required: true)
  attr(:deposit_account_options, :list, required: true)

  def payment_summary_panel(assigns) do
    deposit_account_name =
      find_account_name(assigns.payment.deposit_account_id, assigns.deposit_account_options)

    assigns = assign(assigns, :deposit_account_name, deposit_account_name)

    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.status_badge status={@payment.status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{format_source(@payment.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Method</span>
          <span>{format_payment_method(@payment.payment_method)}</span>
        </div>
        <%= if @deposit_account_name do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Deposit To</span>
            <span class="text-right truncate max-w-[150px]" title={@deposit_account_name}>{@deposit_account_name}</span>
          </div>
        <% end %>
        <%= if @payment.fee_amount || @payment.net_amount || @payment.tax_amount || @payment.balance_transaction_id do %>
          <div class="border-t border-neutral pt-2 space-y-2">
            <%= if @payment.fee_amount do %>
              <div class="flex justify-between">
                <span class="text-base-content/60">Fee</span>
                <span class="tabular-nums">{format_amount(@payment.fee_amount, @payment.currency)}</span>
              </div>
            <% end %>
            <%= if @payment.tax_amount do %>
              <div class="flex justify-between">
                <span class="text-base-content/60">Tax</span>
                <span class="tabular-nums">{format_amount(@payment.tax_amount, @payment.currency)}</span>
              </div>
            <% end %>
            <%= if @payment.net_amount do %>
              <div class="flex justify-between font-medium">
                <span class="text-base-content/60">Net</span>
                <span class="tabular-nums">{format_amount(@payment.net_amount, @payment.currency)}</span>
              </div>
            <% end %>
            <%= if @payment.balance_transaction_id do %>
              <div class="flex justify-between gap-3">
                <span class="text-base-content/60">Balance Txn</span>
                <span class="text-right truncate max-w-[150px]" title={@payment.balance_transaction_id}>
                  {@payment.balance_transaction_id}
                </span>
              </div>
            <% end %>
          </div>
        <% end %>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@payment.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{format_datetime(@payment.updated_at)}</span>
        </div>
        <%= if Map.get(@payment, :settlement_payout_id) do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Payout</span>
            <.link
              navigate={~p"/payouts?q=#{Map.get(@payment, :settlement_payout_id)}"}
              class="text-primary hover:underline truncate max-w-[150px]"
            >
              {Map.get(@payment, :settlement_payout_id)}
            </.link>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Display Helpers
  # ============================================================================

  defp find_account_name(nil, _options), do: nil
  defp find_account_name(_id, []), do: nil

  defp find_account_name(id, options) do
    case Enum.find(options, fn opt -> opt.id == id end) do
      %{name: name} -> name
      _ -> nil
    end
  end

  defp format_amount(nil, _), do: "-"
  defp format_amount(amount, currency), do: format_currency(amount, currency)

  defp format_date(nil), do: "-"
  defp format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d, %Y")
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")

  defp format_date(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} ->
        format_date(dt)

      _ ->
        case Date.from_iso8601(value) do
          {:ok, date} -> format_date(date)
          _ -> value
        end
    end
  end

  defp format_date(_), do: "-"

  defp humanize(key) when is_binary(key) do
    key
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  defp humanize(key), do: to_string(key)

  defp payment_display(payment, row) do
    DocumentReference.label(payment, :payment, reference_number: row["reference_number"])
  end

  defp customer_label(%{customer: %{name: name, email: email}}) do
    DocumentReference.visible(name) || DocumentReference.visible(email) || "Customer"
  end

  defp customer_label(%{customer_id: id}) when is_binary(id), do: "Customer unavailable"
  defp customer_label(_payment), do: "-"

  embed_templates("templates/*.html", suffix: "_template")
end

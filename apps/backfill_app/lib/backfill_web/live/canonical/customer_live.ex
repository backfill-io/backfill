# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CustomerLive do
  @moduledoc """
  LiveView for canonical Customer management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane (50% width)
  - Bulk selection and actions
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state for filters, sort, and selection
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Live.Canonical.DocumentEditor

  alias BackfillWeb.Canonical.CustomerLive.Views

  alias Backfill.Domains.Finance
  alias Backfill.Finance.DirectoryList
  alias Backfill.Ledger.Queries.CustomerBalance
  alias BackfillWeb.Components.AddressBook
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.ListConfigs.CustomerListConfig
  alias BackfillWeb.Live.Canonical.DirectoryForm
  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  use BackfillWeb.ListPage,
    config_module: CustomerListConfig,
    resource_name: :customers,
    load_fn: :load_customers,
    push_url_fn: :push_url_params,
    select_fn: :select_customer,
    clear_fn: :clear_selection,
    load_detail_fn: :load_customer_detail,
    contract: Backfill.Contracts.Surface.Customer,
    saved_views: {:customers, "/customers"}

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> Mount.init_list_assigns(config_module: CustomerListConfig, resource_name: :customers)
      |> assign(:grouped_customers, nil)
      |> assign(:loading, false)
      |> assign(:ar_balance, %{
        totals_by_currency: %{},
        balance_due: Decimal.new(0),
        unapplied_credits: Decimal.new(0),
        net_balance: Decimal.new(0),
        total_invoiced: Decimal.new(0),
        total_paid: Decimal.new(0)
      })
      |> assign(:open_invoice_count, 0)
      |> assign(:customer_invoices, [])
      |> assign(:customer_payments, [])
      |> assign(:customer_credit_memos, [])
      |> assign(:customer_sales_receipts, [])
      |> assign(:customer_refund_receipts, [])
      |> assign(:customer_invoice_count, 0)
      |> assign(:customer_payment_count, 0)
      |> assign(:customer_credit_memo_count, 0)
      |> assign(:customer_sales_receipt_count, 0)
      |> assign(:customer_refund_receipt_count, 0)
      |> assign(:activity_timeline, [])

    socket =
      if connected?(socket) do
        load_saved_views(socket)
      else
        socket
      end

    {:ok, socket, layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = __lp_ensure_list_loaded__(socket, params)

    socket =
      case socket.assigns.live_action do
        :show ->
          DocumentEditor.show(socket, params["id"], &load_customer_detail/2)

        :new ->
          socket
          |> assign(:page_title, "New Customer")
          |> DocumentEditor.new_form(:selected_customer, &default_form_data/1)

        :edit ->
          load_customer_for_edit(socket, params["id"])

        :index ->
          socket
          |> assign(:page_title, "Customers")
          |> DocumentEditor.close_form(:selected_customer)
      end

    {:noreply, socket}
  end

  # ============================================================================
  # Event Handlers — shared delegates
  # ============================================================================

  @impl true
  defdelegate render(assigns), to: Views

  @impl true
  def handle_event("filter_change", params, socket),
    do: Events.apply_filters(socket, params, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"] do
    socket =
      case socket.assigns[:selected_customer] do
        %{id: id} -> ActivityHelpers.load_activity_timeline(socket, "customer", id)
        _customer -> socket
      end

    {:noreply, assign(socket, :active_tab, "activity")}
  end

  # Form events
  @impl true
  def handle_event("validate", %{"customer" => params}, socket) do
    # Clear state when country changes to one with a dropdown
    params =
      if socket.assigns.form &&
           socket.assigns.form.source["billing_country"] != params["billing_country"] &&
           AddressBook.state_options(params["billing_country"]) do
        Map.put(params, "billing_state", "")
      else
        params
      end

    {:noreply, assign(socket, :form, to_form(params))}
  end

  @impl true
  def handle_event("save", %{"customer" => params} = all_params, socket) do
    DirectoryForm.save_customer(socket, params, all_params["save_action"])
  end

  @impl true
  def handle_info({:addresses_updated, _id}, socket) do
    {:noreply, socket}
  end

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp build_export_query(socket) do
    Pagination.query(socket, :customers, &DirectoryList.customers/4)
  end

  defp load_customers(socket) do
    Pagination.load(
      socket,
      build_export_query(socket),
      [customers: [], grouped_customers: nil],
      fn socket, customers ->
        # Group if needed
        grouped =
          if socket.assigns.group_by, do: group_customers(customers, socket.assigns.group_by)

        socket
        |> assign(:customers, customers)
        |> assign(:grouped_customers, grouped)
      end
    )
  end

  defp group_customers(customers, "source_system") do
    Enum.group_by(customers, & &1.source_system)
  end

  defp group_customers(customers, _), do: %{"All" => customers}

  defp load_customer_detail(socket, customer_id) do
    tenant = socket.assigns.tenant

    with {:ok, customer} <-
           Finance.get_canonical_customer(customer_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
      ar_balance = CustomerBalance.balance(tenant.id, customer.id)
      open_invoice_count = CustomerBalance.open_invoice_count(tenant.id, customer.id)

      # Load recent transactions for each type
      actor = socket.assigns[:actor]

      {invoices, invoice_count} =
        DirectoryList.recent_documents(:invoice, tenant.id, actor, customer.id)

      {payments, payment_count} =
        DirectoryList.recent_documents(:payment, tenant.id, actor, customer.id)

      {credit_memos, credit_memo_count} =
        DirectoryList.recent_documents(:credit_memo, tenant.id, actor, customer.id)

      {sales_receipts, sales_receipt_count} =
        DirectoryList.recent_documents(:sales_receipt, tenant.id, actor, customer.id)

      {refund_receipts, refund_receipt_count} =
        DirectoryList.recent_documents(:refund_receipt, tenant.id, actor, customer.id)

      socket
      |> assign(:page_title, "Customer • #{customer.name || truncate_id(customer.id)}")
      |> assign(:selected_customer, customer)
      |> assign(:activity_timeline, [])
      |> assign(:ar_balance, ar_balance)
      |> assign(:open_invoice_count, open_invoice_count)
      |> assign(:customer_invoices, invoices)
      |> assign(:customer_payments, payments)
      |> assign(:customer_credit_memos, credit_memos)
      |> assign(:customer_sales_receipts, sales_receipts)
      |> assign(:customer_refund_receipts, refund_receipts)
      |> assign(:customer_invoice_count, invoice_count)
      |> assign(:customer_payment_count, payment_count)
      |> assign(:customer_credit_memo_count, credit_memo_count)
      |> assign(:customer_sales_receipt_count, sales_receipt_count)
      |> assign(:customer_refund_receipt_count, refund_receipt_count)
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Customers")
        |> assign(:selected_customer, nil)
        |> assign(:activity_timeline, [])
    end
  end

  defp default_form_data(currency) do
    %{
      "name" => "",
      "company_name" => "",
      "email" => "",
      "phone" => "",
      "currency" => currency,
      "tax_exempt" => "",
      "billing_addressee" => "",
      "billing_attention" => "",
      "billing_line1" => "",
      "billing_line2" => "",
      "billing_line3" => "",
      "billing_city" => "",
      "billing_state" => "",
      "billing_postal_code" => "",
      "billing_country" => "US",
      "billing_phone" => "",
      "billing_is_residential" => "false",
      "opening_balance" => "",
      "opening_balance_date" => Date.to_iso8601(Date.utc_today())
    }
  end

  defp load_customer_for_edit(socket, customer_id) do
    case Finance.get_canonical_customer(customer_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, customer} ->
        form_data = %{
          "name" => customer.name,
          "company_name" => customer.company_name,
          "email" => customer.email,
          "phone" => customer.phone,
          "currency" => customer.currency,
          "tax_exempt" => customer.tax_exempt
        }

        socket
        |> assign(:page_title, "Edit Customer • #{customer.name || truncate_id(customer.id)}")
        |> DocumentEditor.edit_form(:selected_customer, customer, form_data)

      {:error, _} ->
        socket
        |> put_flash(:error, "Customer not found")
        |> push_navigate(to: ~p"/customers")
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorLive do
  @moduledoc """
  LiveView for canonical Vendor management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Bulk selection and actions (export, merge)
  - Collapsible grouping by source
  - Column visibility controls
  - Keyboard navigation (j/k, arrows, Enter, Escape)
  - Saved views
  """
  use BackfillWeb, :live_view

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.VendorLive.Views
  alias BackfillWeb.Live.Canonical.DocumentEditor

  alias Backfill.Domains.Ledger
  alias Backfill.Finance.DirectoryList
  alias Backfill.Ledger.Queries.VendorBalance
  alias BackfillWeb.Components.AddressBook
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.ListConfigs.VendorListConfig
  alias BackfillWeb.Live.Canonical.DirectoryForm

  use BackfillWeb.ListPage,
    config_module: VendorListConfig,
    resource_name: :vendors,
    load_fn: :load_vendors,
    push_url_fn: :push_url_params,
    select_fn: :select_vendor,
    clear_fn: :clear_selection,
    load_detail_fn: :load_vendor_detail,
    push_url_replace: true,
    contract: Backfill.Contracts.Surface.Vendor,
    saved_views: {:vendors, "/vendors"}

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> Mount.init_list_assigns(config_module: VendorListConfig, resource_name: :vendors)
      |> assign(:vendor_bills, [])
      |> assign(:vendor_bill_payments, [])
      |> assign(:vendor_expenses, [])
      |> assign(:vendor_credits, [])
      |> assign(:vendor_bill_count, 0)
      |> assign(:vendor_bill_payment_count, 0)
      |> assign(:vendor_expense_count, 0)
      |> assign(:vendor_credit_count, 0)
      |> assign(:vendor_credit_balance, Decimal.new(0))
      |> assign(:ap_balance, %{
        totals_by_currency: %{},
        total_billed: Decimal.new(0),
        total_paid: Decimal.new(0),
        balance_due: Decimal.new(0),
        unapplied_credits: Decimal.new(0),
        net_balance: Decimal.new(0)
      })
      |> assign(:open_bill_count, 0)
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
          DocumentEditor.show(socket, params["id"], &load_vendor_detail/2)

        :new ->
          socket
          |> assign(:page_title, "New Vendor")
          |> DocumentEditor.new_form(:selected_vendor, &default_form_data/1)

        :edit ->
          load_vendor_for_edit(socket, params["id"])

        :index ->
          socket
          |> assign(:page_title, "Vendors")
          |> DocumentEditor.close_form(:selected_vendor)
      end

    {:noreply, socket}
  end

  # ============================================================================
  # Event Handlers — custom (macro handles sort, group, column, pagination,
  # selection, bulk, keyboard, saved views)
  # ============================================================================

  @impl true
  defdelegate render(assigns), to: Views

  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(socket, params, @filter_spec, &push_url_params/1,
        reset: [selected_id: nil, selected_vendor: nil]
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"] do
    socket =
      case socket.assigns[:selected_vendor] do
        %{id: id} -> ActivityHelpers.load_activity_timeline(socket, "vendor", id)
        _vendor -> socket
      end

    {:noreply, assign(socket, :active_tab, "activity")}
  end

  @impl true
  def handle_event("validate", %{"vendor" => params}, socket) do
    # Clear state when country changes to one with a dropdown
    params =
      if socket.assigns.form &&
           socket.assigns.form.source["address_country"] != params["address_country"] &&
           AddressBook.state_options(params["address_country"]) do
        Map.put(params, "address_state", "")
      else
        params
      end

    if valid_tax_params?(params, :validate) do
      # Preserve the controls while they are hidden by the 1099 checkbox.
      form =
        socket.assigns.form.params
        |> Map.take(["tax_id_type", "tax_id_last4", "w9_on_file"])
        |> Map.merge(params)
        |> to_form()

      {:noreply, assign(socket, :form, form)}
    else
      invalid_tax_id(socket)
    end
  end

  @impl true
  def handle_event("save", %{"vendor" => params} = all_params, socket) do
    if valid_tax_params?(params, :save) do
      vendor = socket.assigns.selected_vendor
      metadata = vendor_metadata((vendor && vendor.metadata) || %{}, params)
      DirectoryForm.save_vendor(socket, params, all_params["save_action"], metadata)
    else
      invalid_tax_id(socket)
    end
  end

  @impl true
  def handle_info({:addresses_updated, _id}, socket) do
    {:noreply, socket}
  end

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp build_export_query(socket) do
    Pagination.query(socket, :vendors, &DirectoryList.vendors/4)
  end

  defp load_vendors(socket) do
    Pagination.load(socket, build_export_query(socket), :vendors)
  end

  defp load_vendor_detail(socket, vendor_id) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case Ledger.get_canonical_vendor(vendor_id, tenant: tenant.id, actor: actor) do
      {:ok, vendor} ->
        {bills, bill_count} =
          DirectoryList.recent_documents(:vendor_bill, tenant.id, actor, vendor.id)

        {bill_payments, bill_payment_count} =
          DirectoryList.recent_documents(:bill_payment, tenant.id, actor, vendor.id)

        {expenses, expense_count} =
          DirectoryList.recent_documents(:expense, tenant.id, actor, vendor.id)

        {credits, credit_count, credit_balance} =
          DirectoryList.vendor_credit_summary(tenant.id, actor, vendor.id)

        ap_balance = VendorBalance.balance(tenant.id, vendor.id)
        open_bill_count = VendorBalance.open_bill_count(tenant.id, vendor.id)

        socket
        |> assign(:page_title, "Vendor • #{RecordDisplay.label(vendor)}")
        |> assign(:selected_vendor, vendor)
        |> assign(:activity_timeline, [])
        |> assign(:vendor_bills, bills)
        |> assign(:vendor_bill_payments, bill_payments)
        |> assign(:vendor_expenses, expenses)
        |> assign(:vendor_credits, credits)
        |> assign(:vendor_bill_count, bill_count)
        |> assign(:vendor_bill_payment_count, bill_payment_count)
        |> assign(:vendor_expense_count, expense_count)
        |> assign(:vendor_credit_count, credit_count)
        |> assign(:vendor_credit_balance, credit_balance)
        |> assign(:ap_balance, ap_balance)
        |> assign(:open_bill_count, open_bill_count)

      {:error, _} ->
        socket
        |> assign(:page_title, "Vendors")
        |> assign(:selected_vendor, nil)
        |> assign(:activity_timeline, [])
    end
  end

  defp default_form_data(currency) do
    %{
      "name" => "",
      "email" => "",
      "phone" => "",
      "currency" => currency,
      "is_1099" => "",
      "tax_id_type" => "",
      "tax_id_last4" => "",
      "w9_on_file" => false,
      "address_addressee" => "",
      "address_attention" => "",
      "address_line1" => "",
      "address_line2" => "",
      "address_line3" => "",
      "address_city" => "",
      "address_state" => "",
      "address_postal_code" => "",
      "address_country" => "US",
      "address_phone" => "",
      "opening_balance" => "",
      "opening_balance_date" => Date.to_iso8601(Date.utc_today())
    }
  end

  defp load_vendor_for_edit(socket, vendor_id) do
    case Ledger.get_canonical_vendor(vendor_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, vendor} ->
        metadata = vendor.metadata || %{}

        form_data = %{
          "name" => vendor.name,
          "email" => vendor.email,
          "phone" => vendor.phone,
          "currency" => vendor.currency,
          "is_1099" => if(checked?(metadata["is_1099"]), do: "true", else: ""),
          "tax_id_type" => tax_id_type(metadata["tax_id_type"]),
          "tax_id_last4" => last_four(metadata["tax_id_last4"]),
          "w9_on_file" => checked?(Map.get(metadata, "w9_on_file", metadata["has_w9"]))
        }

        socket
        |> assign(:page_title, "Edit Vendor • #{RecordDisplay.label(vendor)}")
        |> DocumentEditor.edit_form(:selected_vendor, vendor, form_data)

      {:error, _} ->
        socket
        |> put_flash(:error, "Vendor not found")
        |> push_navigate(to: ~p"/vendors")
    end
  end

  # Validate before assigning a form or persisting metadata. Browser limits
  # alone cannot protect against stale forms or direct LiveView events.
  defp valid_tax_params?(params, action) do
    not Map.has_key?(params, "tax_id_number") and not Map.has_key?(params, "tax_ids") and
      params["tax_id_type"] in [nil, "", "ssn", "ein"] and
      valid_suffix?(params["tax_id_last4"], action)
  end

  defp valid_suffix?(value, _) when value in [nil, ""], do: true

  defp valid_suffix?(value, :validate) when is_binary(value),
    do: Regex.match?(~r/\A[0-9]{1,4}\z/, value)

  defp valid_suffix?(value, :save), do: last_four(value) != ""
  defp valid_suffix?(_, _), do: false

  defp last_four(value) when is_binary(value) do
    if Regex.match?(~r/\A[0-9]{4}\z/, value), do: value, else: ""
  end

  defp last_four(_), do: ""

  defp tax_id_type(type) when type in ["ssn", "ein"], do: type
  defp tax_id_type(_), do: ""

  defp invalid_tax_id(socket) do
    errors = [tax_id_last4: {"Enter only the last four digits or leave this field blank.", []}]
    form = to_form(socket.assigns.form.params, errors: errors)
    {:noreply, assign(socket, form: form, submitting: false)}
  end

  defp vendor_metadata(metadata, %{"is_1099" => "true"} = params) do
    metadata
    |> Map.put("is_1099", true)
    |> update_tax_field(params, "tax_id_type")
    |> update_tax_field(params, "tax_id_last4")
    |> update_w9(params)
  end

  defp vendor_metadata(metadata, _params), do: Map.delete(metadata, "is_1099")

  defp update_tax_field(metadata, params, field) do
    case Map.fetch(params, field) do
      :error -> metadata
      {:ok, value} when value in [nil, ""] -> Map.delete(metadata, field)
      {:ok, value} -> Map.put(metadata, field, value)
    end
  end

  # Checkbox inputs submit "false" when unchecked. An absent control leaves
  # the original flag in place, including flags written under the legacy key.
  defp update_w9(metadata, %{"w9_on_file" => value}) do
    metadata |> Map.put("w9_on_file", checked?(value)) |> Map.delete("has_w9")
  end

  defp update_w9(metadata, _params), do: metadata

  defp checked?(value), do: value in [true, "true", "yes", "y", "1", 1]
end

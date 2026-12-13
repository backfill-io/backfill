# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.PurchaseOrderLive do
  @moduledoc """
  LiveView for canonical Purchase Order management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Inline create/edit form in detail pane
  - Bulk selection and actions
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state
  - PO → VendorBill conversion
  """
  use BackfillWeb, :live_view

  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [is_dimension_selection: 1]

  alias Backfill.Documents.VersionedLineItems
  alias BackfillWeb.Canonical.PurchaseOrderLive.Views
  alias BackfillWeb.Components.OrderDetailsForm
  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  alias Backfill.Canonical.PurchaseOrder, as: CanonicalPO
  alias Backfill.Inbound.Finance.PurchaseOrderWorkflow
  alias BackfillWeb.Canonical.PurchaseOrderLive.Data
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.PurchaseOrderListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.OrderActions

  import BackfillWeb.Helpers.ListPage.Parsing,
    only: [parse_date: 1, presence: 1]

  @filter_spec [
    search: "q",
    status: "status",
    source: "source",
    date_from: "from",
    date_to: "to"
  ]

  use BackfillWeb.ListPage,
    id_filters: [vendor_id: :vendor_filter, import_job_id: :import_job_id],
    config_module: PurchaseOrderListConfig,
    resource_name: :purchase_orders,
    load_fn: :load_purchase_orders,
    push_url_fn: :push_url_params,
    select_fn: :select_po,
    clear_fn: :clear_selection,
    load_detail_fn: :load_po_detail,
    contract: Backfill.Contracts.Surface.PurchaseOrder,
    saved_views: %{
      scope: :purchase_orders,
      base_path: "/purchase-orders",
      url_keys: %{"vendor_filter" => "vendor_id"},
      filter_keys: %{
        "vendor_id" => {:assign, :vendor_filter},
        "q" => :search,
        "status" => :status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> Mount.init_list_assigns(
       config_module: PurchaseOrderListConfig,
       resource_name: :purchase_orders
     )
     |> assign(:loading, false)
     |> assign(:grouped_pos, nil)
     |> assign(:vendors, [])
     |> assign(:journal_entries, [])
     |> assign(:activity_timeline, [])
     |> assign(:related_documents, [])
     |> assign(:po_vendor, nil)
     |> assign(:po_line_items, [])
     |> assign(:vendor_filter, nil)
     |> assign(:account_options, [])
     |> assign(:saved_views, [])
     |> DocumentEditor.init(:purchase_order)
     |> then(fn socket ->
       if connected?(socket) do
         socket
         |> load_saved_views()
       else
         socket
       end
     end), layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = __lp_ensure_list_loaded__(socket, params)

    socket =
      DocumentFormHelpers.load_editor_options(socket, fn socket ->
        socket
        |> DocumentFormHelpers.load_item_and_dimension_options()
        |> Data.load_account_options()
      end)

    socket =
      case socket.assigns.live_action do
        :show ->
          DocumentEditor.show(socket, params["id"], &load_po_detail/2)

        :new ->
          socket
          |> DocumentEditor.new_form(
            :selected_po,
            &OrderDetailsForm.defaults(:purchase_order, &1)
          )
          |> assign(:line_items, [LineItemsEditor.initial_line_item()])
          |> assign(:po_vendor, nil)
          |> DocumentFormTotals.reset()

        :edit ->
          socket
          |> Data.load_po_for_edit(params["id"])

        :index ->
          socket
          |> DocumentEditor.close_form(:selected_po)
      end

    {:noreply, socket}
  end

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("filter_change", params, socket),
    do: Events.apply_filters(socket, params, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1, vendor_filter: nil)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "purchase_order", socket.assigns.selected_po.id)

  # Form events
  @impl true
  def handle_event("validate", %{"po" => params} = all_params, socket) do
    socket |> assign(:form, to_form(params)) |> DocumentEditor.validate_lines(all_params)
  end

  @impl true
  def handle_event("validate", params, socket),
    do: DocumentEditor.validate_lines(socket, params)

  @impl true
  def handle_event("add_line", _params, socket), do: DocumentEditor.add_line(socket)

  @impl true
  def handle_event("remove_line", %{"index" => index}, socket),
    do: DocumentEditor.remove_line(socket, index)

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :purchase_order)

  @impl true
  def handle_event("recalculate", _params, socket) do
    DocumentFormTotals.handle_recalculate(socket, "PurchaseOrder", &build_calculation_draft/1)
  end

  @impl true
  def handle_event("save", %{"po" => params} = all_params, socket),
    do: DocumentEditor.require_party(socket, params, all_params, :vendor, &save_po/3)

  @impl true
  def handle_event("void_po", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :purchase_order, :void, id, &load_purchase_orders/1)

  @impl true
  def handle_event("delete_po", %{"id" => id}, socket),
    do:
      OrderActions.handle(
        socket,
        :purchase_order,
        :delete,
        id,
        fn socket -> socket |> load_purchase_orders() |> clear_selection() end
      )

  @impl true
  def handle_event("submit_po", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :purchase_order, :submit, id, &load_purchase_orders/1)

  @impl true
  def handle_event("approve_po", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :purchase_order, :approve, id, &load_purchase_orders/1)

  @impl true
  def handle_event("approve_po_direct", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :purchase_order, :approve_direct, id, &load_purchase_orders/1)

  @impl true
  def handle_event("reject_po", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :purchase_order, :reject, id, &load_purchase_orders/1)

  defp save_po(params, all_params, socket) do
    lines =
      DocumentEditor.submitted_lines(all_params)
      |> Enum.map(fn line ->
        account_dimensions =
          line
          |> Map.take(~w(account_id account_code))
          |> Enum.reject(fn {_field, value} -> value in [nil, ""] end)
          |> Map.new()

        dimensions =
          line
          |> Map.get("dimensions", %{})
          |> Map.drop(~w(account_id account_code))
          |> Map.merge(account_dimensions)

        Map.put(line, "dimensions", dimensions)
      end)

    socket = socket |> assign(:submitting, true) |> assign(:line_items, lines)
    actor = socket.assigns[:actor]

    result =
      case socket.assigns.form_mode do
        :new ->
          create_po(socket.assigns.tenant, params, lines, actor, socket.assigns)

        :edit ->
          update_po(
            socket.assigns.tenant,
            socket.assigns.selected_po,
            params,
            lines,
            actor
          )
      end

    DocumentEditor.finish_save(
      socket,
      result,
      all_params["save_action"],
      "Purchase order",
      ~p"/purchase-orders",
      &inspect/1
    )
  end

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"filter_vendor_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :vendor_filter, id, &push_url_params/1)

  @impl true
  def handle_info({"item_selected", payload}, socket),
    do: DocumentEditor.select_item(socket, payload)

  @impl true
  def handle_info({"form_vendor_selected", payload}, socket),
    do: DocumentFormHelpers.handle_form_vendor_selected(payload, socket)

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({"open_party_creator", payload}, socket),
    do: DocumentFormHelpers.open_party_creator(payload, socket)

  @impl true
  def handle_info({:party_created, %{party: vendor, party_type: :vendor}}, socket) do
    {:noreply,
     socket
     |> DocumentFormHelpers.put_form_field("vendor_id", vendor.id)}
  end

  def handle_info({event, payload}, socket) when is_dimension_selection(event),
    do: DocumentFormHelpers.select_dimension(event, payload, socket)

  # ============================================================================
  # Bulk Action Helpers
  # ============================================================================

  defp execute_bulk_action(socket, "void", records),
    do: OrderActions.bulk_void(socket, records, "purchase order", &load_purchase_orders/1)

  defp execute_bulk_action(socket, _action, _records), do: socket

  # ============================================================================
  # Form Helpers
  # ============================================================================

  defp build_calculation_draft(socket) do
    params = (socket.assigns[:form] && socket.assigns.form.params) || %{}

    vendor =
      DocumentFormHelpers.load_vendor(
        params["vendor_id"],
        socket.assigns.tenant.id,
        socket.assigns.actor
      )

    DocumentFormTotals.vendor_draft(
      socket.assigns.line_items,
      vendor,
      params["vendor_id"],
      params["currency"],
      params["issued_at"]
    )
  end

  defp create_po(tenant, params, lines, actor, socket_assigns) do
    payload =
      Map.merge(DocumentFormHelpers.order_payload(params, lines, socket_assigns), %{
        "po_id" => "manual-#{System.system_time(:millisecond)}",
        "vendor_id" => presence(params["vendor_id"])
      })

    PurchaseOrderWorkflow.process(tenant, payload, actor: actor)
    |> OrderActions.finish_create(
      :purchase_order,
      %{description: params["description"], expected_date: parse_date(params["expected_date"])},
      tenant: tenant.id,
      actor: actor
    )
  end

  defp update_po(tenant, po, params, lines, actor) do
    attrs =
      Map.merge(DocumentFormHelpers.order_header(params, lines), %{
        vendor_id: presence(params["vendor_id"]),
        description: params["description"],
        expected_date: parse_date(params["expected_date"])
      })

    VersionedLineItems.update_with_lines(po, attrs, tenant.id, actor, fn updated ->
      build_canonical_struct(updated, params, lines, attrs.total_amount)
    end)
  end

  defp build_canonical_struct(po, params, lines, total) do
    line_items =
      DocumentFormHelpers.product_lines(lines, params["currency"] || po.currency, fn attrs,
                                                                                     line ->
        struct!(CanonicalPO.LineItem, Map.put(attrs, :dimensions, line["dimensions"]))
      end)

    %CanonicalPO{
      id: po.document_number || po.source_id,
      source_id: po.source_id,
      source_system: po.source_system || "manual",
      currency: po.currency,
      total_amount: total,
      status: to_string(po.approval_status),
      issued_at: po.issued_at,
      expected_date: po.expected_date,
      vendor_id: po.vendor_id,
      document_number: po.document_number,
      line_items: line_items,
      metadata: %{}
    }
  end

  defp load_purchase_orders(socket), do: Data.load_purchase_orders(socket)

  defp load_po_detail(socket, id), do: Data.load_po_detail(socket, id)

  defp build_export_query(socket), do: Data.build_export_query(socket)
end

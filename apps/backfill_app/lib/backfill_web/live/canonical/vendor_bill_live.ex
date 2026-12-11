# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.VendorBillLive do
  @moduledoc """
  LiveView for vendor bill management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Bulk selection and actions
  - Collapsible grouping by vendor, status, or month
  - Column visibility controls
  - Keyboard navigation (j/k, arrows, Enter, Escape)
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  alias Backfill.Contracts.Surface.VendorBillProjectionData
  alias Backfill.Contracts.Surface.VendorBillProjectionMetadata
  alias Backfill.Csv.ResourceExporter
  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.VendorBillWorkflow
  alias BackfillWeb.Canonical.VendorBillLive.Data
  alias BackfillWeb.Canonical.VendorBillLive.Views
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.VendorBillListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  @filter_spec [
    search: "search",
    status: "status",
    source: "source",
    date_from: {"from", :date},
    date_to: {"to", :date}
  ]

  use BackfillWeb.ListPage,
    id_filters: [vendor_id: :vendor_filter],
    config_module: VendorBillListConfig,
    resource_name: :bills,
    load_fn: :load_bills,
    push_url_fn: :push_url_params,
    select_fn: :select_bill,
    clear_fn: :clear_selection,
    selected_record_key: :selected_bill,
    load_detail_fn: :load_bill_detail,
    contract: Backfill.Contracts.Surface.VendorBill,
    saved_views: %{
      scope: :vendor_bills,
      base_path: "/vendor-bills",
      filter_keys: %{
        "search" => :search,
        "status" => :status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(params, _session, socket) do
    tenant = socket.assigns.selected_tenant
    form_command_key = Ecto.UUID.generate()

    {:ok,
     socket
     |> Mount.init_list_assigns(
       config_module: VendorBillListConfig,
       resource_name: :bills,
       selected_record_key: :selected_bill
     )
     |> assign(:page_title, "Vendor Bills")
     |> assign(:current_page, :vendor_bills)
     |> assign(:journal_entries, [])
     |> assign(:activity_timeline, [])
     |> assign(:bill_payments, [])
     |> assign(:vendors, [])
     |> assign(:bill_vendor, nil)
     |> assign(:line_items, [])
     |> assign(:bill_line_items, [])
     |> assign(:items, [])
     |> assign(:account_options, [])
     |> assign(:line_visible_columns, LineItemsColumns.default_visible(:vendor_bill))
     |> assign(:line_column_picker_open, false)
     |> assign(:editing_bill, nil)
     |> assign(:submitting, false)
     |> assign(:vendor_bill_form_command_key, form_command_key)
     |> assign(
       :vendor_bill_form_command_token,
       DocumentFormHelpers.sign_form_command(
         socket.assigns,
         tenant.id,
         params["id"],
         form_command_key,
         :vendor_bill_form_command
       )
     )
     |> assign(:vendor_bill_action_command_key, Ecto.UUID.generate())
     |> assign(:vendor_filter, nil)
     |> assign(:saved_views, [])
     |> DocumentFormTotals.assign_defaults()
     |> then(fn socket ->
       if connected?(socket) do
         load_saved_views(socket)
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
        socket |> DocumentFormHelpers.load_active_items() |> Data.load_account_options()
      end)

    socket =
      case socket.assigns.live_action do
        :show ->
          DocumentEditor.show(socket, params["id"], &load_bill_detail/2)
          |> assign(:editing_bill, nil)

        :new ->
          socket
          |> assign(:form_mode, :new)
          |> assign(
            :form,
            default_form_data(socket.assigns.selected_tenant.functional_currency)
            |> Map.put("vendor_id", params["vendor_id"] || "")
            |> to_form()
          )
          |> assign(
            :line_items,
            DocumentLineItems.identify_lines([LineItemsEditor.initial_line_item(0)])
          )
          |> assign(:editing_bill, nil)
          |> assign(:selected_bill, nil)
          |> assign(:selected_id, nil)
          |> DocumentFormTotals.reset()
          |> Data.maybe_load_from_po(params)

        :edit ->
          socket
          |> Data.load_bill_for_edit(params["id"])

        :index ->
          socket
          |> assign(:form_mode, nil)
          |> assign(:form, nil)
          |> assign(:editing_bill, nil)
          |> assign(:selected_id, nil)
          |> assign(:selected_bill, nil)
      end

    {:noreply, assign_form_command_token(socket, params["id"])}
  end

  defp assign_form_command_token(socket, target_document_id),
    do:
      DocumentFormHelpers.assign_form_command(
        socket,
        target_document_id,
        :vendor_bill_form_command
      )

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  # Form events
  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :vendor_bill_form_command,
        &handle_event("validate", &1, &2)
      )

  @impl true
  def handle_event("validate", %{"bill" => params} = all_params, socket) do
    socket
    |> assign(:form, to_form(params))
    |> DocumentEditor.validate_lines(all_params, &DocumentLineItems.identify_lines/1)
  end

  @impl true
  def handle_event("save", %{"bill" => params} = all_params, socket) do
    socket = assign(socket, :submitting, true)

    lines =
      DocumentEditor.submitted_lines(all_params)
      |> DocumentLineItems.identify_lines()

    result =
      case socket.assigns.form_mode do
        :new ->
          create_bill(
            socket.assigns.tenant,
            params,
            lines,
            socket.assigns[:actor],
            socket.assigns
          )

        :edit ->
          update_bill(
            socket.assigns.tenant,
            socket.assigns.editing_bill,
            params,
            lines,
            socket.assigns[:actor],
            socket.assigns
          )
      end

    case result do
      {:ok, bill} ->
        # Link to source PO if created from PO conversion
        if socket.assigns.form_mode == :new and socket.assigns[:from_po_id] do
          Backfill.DocumentGraph.create_edge(
            socket.assigns.tenant.id,
            {socket.assigns.from_po_id, "purchase_order"},
            {bill.id, "vendor_bill"},
            :fulfills,
            source_system: "manual",
            actor: socket.assigns[:actor]
          )
        end

        socket =
          socket
          |> assign(:submitting, false)
          |> assign(:vendor_bill_form_command_key, Ecto.UUID.generate())
          |> put_flash(
            :info,
            if(socket.assigns.form_mode == :new, do: "Bill created", else: "Bill updated")
          )

        case all_params["save_action"] do
          "save" -> {:noreply, push_patch(socket, to: ~p"/vendor-bills/#{bill.id}")}
          _close -> {:noreply, push_patch(socket, to: ~p"/vendor-bills")}
        end

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Failed to save bill: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("cancel_form", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/vendor-bills")}
  end

  @impl true
  def handle_event("edit_bill", _params, socket) do
    bill = socket.assigns.selected_bill
    {:noreply, push_patch(socket, to: ~p"/vendor-bills/#{bill.id}/edit")}
  end

  @impl true
  def handle_event("add_line", _params, socket),
    do: DocumentEditor.add_line(socket, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event("remove_line", %{"index" => index}, socket),
    do: DocumentEditor.remove_line(socket, index, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :vendor_bill)

  @impl true
  def handle_event("recalculate", _params, socket),
    do: DocumentFormTotals.handle_recalculate(socket, "VendorBill", &build_calculation_draft/1)

  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(socket, params, @filter_spec, &push_url_params/1,
        replace: true,
        reset: [selected_id: nil, selected_bill: nil],
        oldest_first: "open"
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, [], &push_url_params/1, vendor_filter: nil)

  @impl true
  def handle_event("select_record", %{"id" => id}, socket),
    do:
      {:noreply,
       socket
       |> assign(:vendor_bill_action_command_key, Ecto.UUID.generate())
       |> select_bill(id)}

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "vendor_bill", socket.assigns.selected_bill.id)

  @impl true
  def handle_event("export_csv", _params, socket) do
    Events.export_csv(socket, fn tenant_id ->
      rows =
        socket
        |> build_export_query()
        |> Ash.read!()
        |> Enum.map(&VendorBillProjectionData.list_row/1)

      ResourceExporter.export_rows(
        "vendor_bills",
        VendorBillProjectionMetadata.csv_headers(),
        rows,
        tenant_id
      )
    end)
  end

  @impl true
  def handle_event("navigate_edit", _params, socket) do
    bill = socket.assigns.selected_bill
    {:noreply, push_navigate(socket, to: ~p"/vendor-bills/#{bill.id}/edit")}
  end

  @impl true
  def handle_event("pay_bill", _params, socket) do
    bill = socket.assigns.selected_bill
    {:noreply, push_navigate(socket, to: ~p"/bill-payments/new?bill_id=#{bill.id}")}
  end

  def handle_event("submit_bill", %{"id" => id}, socket) do
    case selected_action_bill(socket, id) do
      {:ok, bill} ->
        DocumentEditor.submit_or_post(socket, :vendor_bill, "Bill", fn action, message ->
          apply_action(socket, bill, action, message)
        end)

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Bill not found")}
    end
  end

  def handle_event("approve_bill", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :approve, "Bill approved")
  end

  def handle_event("reject_bill", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :reject, "Bill rejected")
  end

  def handle_event("void_bill", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :void, "Bill voided")
  end

  defp perform_lifecycle_action(socket, id, action, message) do
    case selected_action_bill(socket, id) do
      {:ok, record} -> apply_action(socket, record, action, message)
      {:error, _} -> {:noreply, put_flash(socket, :error, "Failed to #{action} bill")}
    end
  end

  defp apply_action(socket, record, action, message) do
    opts = [
      actor: socket.assigns[:actor],
      actor_provenance: lifecycle_provenance(socket, record, action),
      quarantine?: false
    ]

    result = VendorBillWorkflow.process(socket.assigns.tenant, record, opts)

    case result do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(selected_bill: updated, vendor_bill_action_command_key: Ecto.UUID.generate())
         |> load_bills()
         |> put_flash(:success, message)}

      {:error, %Ash.Error.Invalid{} = error} when action == :post ->
        {:noreply, put_flash(socket, :error, Exception.message(error))}

      {:error, _} when action in [:submit, :post] ->
        {:noreply, put_flash(socket, :error, "Failed to #{action} bill")}

      {:error, reason} ->
        message =
          cond do
            String.contains?(inspect(reason), "vendor_bill_has_settlements") ->
              "Remove payments and credits before voiding this bill."

            String.contains?(inspect(reason), "vendor_bill_busy") ->
              "This bill is being updated. Please try again."

            true ->
              "Failed to #{action} bill"
          end

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp selected_action_bill(socket, client_id),
    do:
      DocumentEditor.selected_for_action(
        socket,
        :selected_bill,
        client_id,
        &Procurement.get_canonical_vendor_bill/2
      )

  defp lifecycle_provenance(socket, bill, action) do
    command_key = "#{socket.assigns.vendor_bill_action_command_key}:#{action}:#{bill.id}"

    DocumentFormHelpers.command_provenance(
      action,
      bill.id,
      command_key,
      "vendor_bill:ui:lifecycle",
      "BackfillWeb.Canonical.VendorBillLive:#{action}"
    )
  end

  defp execute_bulk_action(socket, action, _bills) when is_binary(action) do
    case action do
      "mark_paid" ->
        socket
        |> put_flash(
          :error,
          "Vendor bills must be paid through bill payment workflows; bulk status-only mark paid is disabled."
        )

      _ ->
        socket
    end
  end

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"filter_vendor_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :vendor_filter, id, &push_url_params/1)

  @impl true
  def handle_info({"vendor_selected", %{id: vendor_id}}, socket) do
    current = socket.assigns.form.source
    form_data = Map.put(current, "vendor_id", vendor_id)
    {:noreply, assign(socket, :form, to_form(form_data))}
  end

  @impl true
  def handle_info({"open_party_creator", payload}, socket) do
    BackfillWeb.Live.Canonical.DocumentFormHelpers.open_party_creator(payload, socket)
  end

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({:party_created, %{party: vendor, party_type: :vendor}}, socket) do
    {:noreply, DocumentFormHelpers.put_form_field(socket, "vendor_id", vendor.id)}
  end

  @impl true
  def handle_info({"item_selected", payload}, socket),
    do: DocumentEditor.select_item(socket, payload)

  # ============================================================================
  # Form Helpers
  # ============================================================================

  defp default_form_data(currency) do
    %{
      "vendor_id" => "",
      "document_number" => "",
      "currency" => currency,
      "bill_date" => Date.to_iso8601(Date.utc_today()),
      "due_date" => ""
    }
  end

  defp build_calculation_draft(socket) do
    params = socket.assigns.form.params || %{}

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
      params["bill_date"]
    )
  end

  defp create_bill(tenant, params, lines, actor, socket_assigns) do
    total_amount = LineItemsEditor.calculate_total(lines)
    bill_date = Parsing.parse_date(params["bill_date"])
    due_date = Parsing.parse_date(params["due_date"])
    bill_date_iso = if(bill_date, do: Date.to_iso8601(bill_date))

    payload = %{
      "vendor_id" => params["vendor_id"],
      "document_number" => if(params["document_number"] != "", do: params["document_number"]),
      "total_amount" => if(total_amount, do: Decimal.to_string(total_amount)),
      "currency" => params["currency"],
      "document_date" => bill_date_iso,
      "effective_date" => bill_date_iso,
      "bill_date" => bill_date_iso,
      "due_date" => if(due_date, do: Date.to_iso8601(due_date)),
      "lines" => DocumentFormHelpers.build_workflow_line_payloads(lines, :line_key),
      "status" => "draft",
      "approval_status" => "draft"
    }

    command_key = socket_assigns.vendor_bill_form_command_key

    provenance = [
      surface: :ui,
      action: :create,
      idempotency_scope: "vendor_bill:ui:form",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.VendorBillLive:create"
    ]

    case VendorBillWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        bill = Procurement.get_canonical_vendor_bill!(id, tenant: tenant.id, actor: actor)
        {:ok, bill}

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, errors}

      {:error, {:processing_failed, %{reason: reason}}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp update_bill(tenant, bill, params, lines, actor, socket_assigns) do
    total_amount = LineItemsEditor.calculate_total(lines)
    bill_date = Parsing.parse_date(params["bill_date"])
    due_date = Parsing.parse_date(params["due_date"])
    bill_date_iso = if(bill_date, do: Date.to_iso8601(bill_date))

    payload = %{
      "bill_id" => bill.source_id || bill.id,
      "source_id" => bill.source_id || bill.id,
      "source_system" => bill.source_system || "manual",
      "connection_id" => bill.connection_id,
      "vendor_id" => params["vendor_id"],
      "document_number" => if(params["document_number"] != "", do: params["document_number"]),
      "total_amount" => if(total_amount, do: Decimal.to_string(total_amount)),
      "currency" => params["currency"],
      "document_date" => bill_date_iso,
      "effective_date" => bill_date_iso,
      "bill_date" => bill_date_iso,
      "due_date" => if(due_date, do: Date.to_iso8601(due_date)),
      "lines" => DocumentFormHelpers.build_workflow_line_payloads(lines, :line_key),
      "status" => to_string(bill.approval_status || :draft),
      "approval_status" => to_string(bill.approval_status || :draft)
    }

    command_key = socket_assigns.vendor_bill_form_command_key

    provenance = [
      surface: :ui,
      action: :update,
      idempotency_scope: "vendor_bill:ui:form",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.VendorBillLive:update",
      target_document_id: bill.id
    ]

    case VendorBillWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        bill = Procurement.get_canonical_vendor_bill!(id, tenant: tenant.id, actor: actor)
        {:ok, bill}

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, errors}

      {:error, {:processing_failed, %{reason: reason}}} ->
        {:error, reason}

      error ->
        error
    end
  end

  defp load_bills(socket), do: Data.load_bills(socket)

  defp load_bill_detail(socket, id), do: Data.load_bill_detail(socket, id)

  defp build_export_query(socket), do: Data.build_export_query(socket)
end

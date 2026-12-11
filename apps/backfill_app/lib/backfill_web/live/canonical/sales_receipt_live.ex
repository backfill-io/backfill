# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.SalesReceiptLive do
  @moduledoc """
  LiveView for sales receipt management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Bulk selection and actions
  - Collapsible grouping by category/status
  - Column visibility controls
  - Saved views
  - Create/edit sales receipts with deposit account selection
  """
  use BackfillWeb, :live_view

  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [is_dimension_selection: 1]

  alias Backfill.Finance.SalesList
  alias BackfillWeb.Canonical.SalesReceiptLive.Views
  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  alias Backfill.Contracts.Surface.SalesReceiptProjectionMetadata
  alias Backfill.Csv.ResourceExporter
  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.SalesReceiptWorkflow
  alias Backfill.Platform.TransactionCalculator
  alias BackfillWeb.Canonical.SalesReceiptLive.Data
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.SalesReceiptListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.TransactionCalculation
  import BackfillWeb.Helpers.ListPage.Parsing, only: [parse_date: 1, presence: 1]

  @filter_spec [
    status: "status",
    category: "category",
    source: "source",
    date_from: {"from", :date},
    date_to: {"to", :date}
  ]

  use BackfillWeb.ListPage,
    id_filters: [customer_id: :customer_filter],
    config_module: SalesReceiptListConfig,
    resource_name: :sales_receipts,
    load_fn: :load_sales_receipts,
    push_url_fn: :push_url_params,
    select_fn: :select_sales_receipt,
    clear_fn: :clear_selection,
    selected_record_key: :selected_sales_receipt,
    load_detail_fn: :load_sales_receipt_detail,
    push_url_replace: true,
    contract: Backfill.Contracts.Surface.SalesReceipt,
    saved_views: %{
      scope: :sales_receipts,
      base_path: "/sales-receipts",
      filter_keys: %{
        "status" => :status,
        "category" => :category,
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
       config_module: SalesReceiptListConfig,
       resource_name: :sales_receipts,
       selected_record_key: :selected_sales_receipt
     )
     # Sales receipt-specific assigns
     |> assign(:revenue_account_id, nil)
     |> assign(:deposit_account_id, nil)
     |> assign(:customer_id, nil)
     |> assign(:line_items, [])
     |> assign(:journal_entries, [])
     |> assign(:activity_timeline, [])
     |> assign(:related_documents, [])
     |> assign(:sales_receipt_rows, %{})
     |> assign(:revenue_account_options, [])
     |> assign(:deposit_account_options, [])
     |> assign(:customer_filter, nil)
     |> assign(:sales_receipt_form_command_key, form_command_key)
     |> assign(
       :sales_receipt_form_command_token,
       DocumentFormHelpers.sign_form_command(
         socket.assigns,
         tenant.id,
         params["id"],
         form_command_key,
         :sales_receipt_form_command
       )
     )
     |> assign(:sales_receipt_action_command_key, Ecto.UUID.generate())
     |> DocumentEditor.init(:sales_receipt)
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
      DocumentFormHelpers.load_editor_options(
        socket,
        &Data.load_editor_options/1
      )

    socket =
      case socket.assigns.live_action do
        :show ->
          DocumentEditor.show(socket, params["id"], &load_sales_receipt_detail/2)

        :new ->
          deposit_account_id = params["deposit_account_id"]

          socket
          |> DocumentEditor.new_form(:selected_sales_receipt, &default_sales_receipt_form_data/1)
          |> assign(:revenue_account_id, nil)
          |> assign(:deposit_account_id, deposit_account_id)
          |> assign(:customer_id, nil)
          |> assign(:line_items, Data.ensure_line_keys([LineItemsEditor.initial_line_item()]))
          |> DocumentFormTotals.reset()

        :edit ->
          Data.load_sales_receipt_for_edit(socket, params["id"])

        :index ->
          socket
          |> DocumentEditor.close_form(:selected_sales_receipt)
      end

    {:noreply, assign_form_command_token(socket, params["id"])}
  end

  defp assign_form_command_token(socket, target_document_id),
    do:
      DocumentFormHelpers.assign_form_command(
        socket,
        target_document_id,
        :sales_receipt_form_command
      )

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("select_record", %{"id" => id}, socket),
    do:
      {:noreply,
       socket
       |> assign(:sales_receipt_action_command_key, Ecto.UUID.generate())
       |> select_sales_receipt(id)}

  @impl true
  def handle_event("export_csv", _params, socket) do
    actor = socket.assigns[:actor]

    Events.export_csv(socket, fn tenant_id ->
      rows =
        socket
        |> build_export_query()
        |> Ash.read!(actor: actor, tenant: tenant_id)
        |> project_sales_receipt_rows(tenant_id, actor)

      ResourceExporter.export_rows(
        "sales_receipts",
        SalesReceiptProjectionMetadata.csv_headers(),
        rows,
        tenant_id
      )
    end)
  end

  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :sales_receipt_form_command,
        &handle_event("validate", &1, &2)
      )

  @impl true
  def handle_event("validate", %{"sales_receipt" => params} = all_params, socket) do
    socket
    |> assign(:form, to_form(params))
    |> DocumentEditor.validate_lines(all_params, &Data.ensure_line_keys/1)
  end

  def handle_event("validate", params, socket),
    do: DocumentEditor.validate_lines(socket, params, &Data.ensure_line_keys/1)

  def handle_event("add_line", _params, socket),
    do: DocumentEditor.add_line(socket, &Data.ensure_line_keys/1)

  def handle_event("remove_line", %{"index" => index}, socket),
    do: DocumentEditor.remove_line(socket, index, &Data.ensure_line_keys/1)

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :sales_receipt)

  @impl true
  def handle_event("recalculate", _params, socket),
    do: DocumentFormTotals.handle_recalculate(socket, "SalesReceipt", &build_calculation_draft/1)

  @impl true
  def handle_event("save", %{"sales_receipt" => params} = all_params, socket) do
    lines = DocumentEditor.submitted_lines(all_params) |> Data.ensure_line_keys()
    socket = assign(socket, submitting: true, line_items: lines)

    result =
      with {:ok, calculation} <-
             TransactionCalculation.calculate(socket, :save, &build_calculation_draft/1,
               entity_type: "SalesReceipt",
               operation: if(socket.assigns.form_mode == :new, do: "create", else: "update")
             ) do
        save_receipt(socket.assigns, params, calculation)
      end

    DocumentEditor.finish_save(
      socket,
      result,
      all_params["save_action"],
      "Sales receipt",
      ~p"/sales-receipts"
    )
  end

  # Sort/Group events
  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(socket, params, @filter_spec, &push_url_params/1,
        reset: [selected_id: nil, selected_sales_receipt: nil, form_mode: nil]
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, [], &push_url_params/1, customer_filter: nil)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do:
      ActivityHelpers.open_activity(
        socket,
        "sales_receipt",
        socket.assigns.selected_sales_receipt.id
      )

  def handle_event("submit_sales_receipt", %{"id" => id}, socket) do
    case selected_action_receipt(socket, id) do
      {:ok, receipt} ->
        DocumentEditor.submit_or_post(socket, :sales_receipt, "Sales receipt", fn action,
                                                                                  message ->
          apply_action(socket, receipt, action, message)
        end)

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Sales receipt not found")}
    end
  end

  def handle_event("approve_sales_receipt", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :approve, "Sales receipt approved")
  end

  def handle_event("reject_sales_receipt", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :reject, "Sales receipt rejected")
  end

  defp perform_lifecycle_action(socket, id, action, message) do
    case selected_action_receipt(socket, id) do
      {:ok, record} -> apply_action(socket, record, action, message)
      {:error, _} -> {:noreply, put_flash(socket, :error, "Failed to #{action} sales receipt")}
    end
  end

  defp apply_action(socket, record, action, message) do
    opts = [
      actor: socket.assigns[:actor],
      actor_provenance: lifecycle_provenance(socket, record, action),
      quarantine?: false
    ]

    result =
      case action do
        :post -> SalesReceiptWorkflow.post(socket.assigns.tenant, record, opts)
        _ -> SalesReceiptWorkflow.perform_action(socket.assigns.tenant, record, action, opts)
      end

    case result do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(
           selected_sales_receipt: updated,
           sales_receipt_action_command_key: Ecto.UUID.generate()
         )
         |> load_sales_receipts()
         |> put_flash(:success, message)}

      {:error, %Ash.Error.Invalid{} = error} when action == :post ->
        {:noreply, put_flash(socket, :error, Exception.message(error))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to #{action} sales receipt")}
    end
  end

  defp selected_action_receipt(socket, client_id),
    do:
      DocumentEditor.selected_for_action(
        socket,
        :selected_sales_receipt,
        client_id,
        &Finance.get_sales_receipt/2
      )

  defp lifecycle_provenance(socket, receipt, action) do
    command_key =
      "#{socket.assigns.sales_receipt_action_command_key}:#{action}:#{receipt.id}"

    DocumentFormHelpers.command_provenance(
      action,
      receipt.id,
      command_key,
      "sales_receipt:ui:lifecycle",
      "BackfillWeb.Canonical.SalesReceiptLive:#{action}"
    )
  end

  @impl true
  def handle_info({"filter_customer_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :customer_filter, id, &push_url_params/1)

  @impl true
  def handle_info({"form_customer_selected", %{id: id}}, socket) do
    customer_id = if id in ["", nil], do: nil, else: id
    {:noreply, assign(socket, :customer_id, customer_id)}
  end

  @impl true
  def handle_info({"open_party_creator", payload}, socket) do
    DocumentFormHelpers.open_party_creator(payload, socket)
  end

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({:party_created, %{party: customer, party_type: :customer}}, socket) do
    {:noreply,
     socket
     |> assign(:customer_id, customer.id)}
  end

  @impl true
  def handle_info({"revenue_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :revenue_account_id, id)}
  end

  @impl true
  def handle_info({"deposit_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :deposit_account_id, id)}
  end

  @impl true
  def handle_info({"item_selected", payload}, socket),
    do: DocumentEditor.select_item(socket, payload)

  def handle_info({event, payload}, socket) when is_dimension_selection(event),
    do: DocumentFormHelpers.select_dimension(event, payload, socket)

  # ============================================================================
  # Form Helpers
  # ============================================================================

  defp default_sales_receipt_form_data(currency) do
    %{
      "receipt_date" => Date.to_iso8601(Date.utc_today()),
      "currency" => currency,
      "category" => "",
      "description" => ""
    }
  end

  defp build_calculation_draft(socket) do
    assigns = socket.assigns

    customer =
      DocumentFormHelpers.load_customer(assigns.customer_id, assigns.tenant.id, assigns.actor)

    DocumentFormTotals.customer_draft(assigns, customer, assigns[:customer_id], "receipt_date")
  end

  defp save_receipt(assigns, params, calculation) do
    {action, identity, target} =
      receipt_command(assigns.form_mode, assigns.selected_sales_receipt)

    command_key = assigns.sales_receipt_form_command_key
    receipt_date = parse_date(params["receipt_date"])
    date = if receipt_date, do: Date.to_iso8601(receipt_date)

    customer =
      DocumentFormHelpers.load_customer(assigns.customer_id, assigns.tenant.id, assigns.actor)

    total = LineItemsEditor.calculate_total(assigns.line_items)

    payload =
      Map.merge(identity, %{
        "document_date" => date,
        "effective_date" => date,
        "receipt_date" => date,
        "total_amount" => if(total, do: Decimal.to_string(total)),
        "currency" => params["currency"],
        "customer_id" => assigns.customer_id,
        "revenue_account_id" => presence(assigns.revenue_account_id),
        "deposit_to_account_id" => presence(assigns.deposit_account_id),
        "memo" => presence(params["description"]),
        "line_items" =>
          DocumentFormHelpers.build_workflow_line_payloads(assigns.line_items, :line_key),
        "dimensions" => DocumentFormHelpers.header_dimensions(assigns),
        "metadata" => %{
          "category" => presence(params["category"]),
          "customer_name" => customer && customer.name
        }
      })

    provenance =
      [
        surface: :ui,
        action: action,
        idempotency_scope: "sales_receipt:ui:form",
        idempotency_key: command_key,
        correlation_id: command_key,
        executor_id: "BackfillWeb.Canonical.SalesReceiptLive:#{action}"
      ] ++ target

    with {:ok, payload} <- TransactionCalculator.enrich_transaction_payload(payload, calculation),
         {:ok, %{document_id: id}} <-
           SalesReceiptWorkflow.process(assigns.tenant, payload,
             actor: assigns[:actor],
             actor_provenance: provenance,
             quarantine?: false
           ) do
      Finance.get_sales_receipt(id, tenant: assigns.tenant.id, actor: assigns[:actor])
    else
      {:error, {:invalid_payload, errors, _meta}} -> {:error, errors}
      {:error, {:processing_failed, %{reason: reason}}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp receipt_command(:new, _receipt),
    do: {:create, %{"status" => "draft", "approval_status" => "draft"}, []}

  defp receipt_command(:edit, receipt) do
    identity = %{
      "receipt_id" => receipt.source_id || receipt.id,
      "source_id" => receipt.source_id || receipt.id,
      "source_system" => receipt.source_system || "manual",
      "connection_id" => receipt.connection_id,
      "document_number" => receipt.document_number,
      "status" => to_string(receipt.approval_status || :draft)
    }

    {:update, identity, [target_document_id: receipt.id]}
  end

  # URL State Management
  # ============================================================================

  # ============================================================================
  # Helper Functions
  # ============================================================================

  def project_sales_receipt_rows(receipts, tenant_id, actor) do
    receipts |> SalesList.sales_receipt_rows(tenant_id, actor) |> Enum.map(&elem(&1, 1))
  end

  defdelegate latest_sales_receipt_payloads(receipts, tenant_id, actor), to: SalesList

  defp load_sales_receipts(socket), do: Data.load_sales_receipts(socket)

  defp load_sales_receipt_detail(socket, id), do: Data.load_sales_receipt_detail(socket, id)

  defp build_export_query(socket), do: Data.build_export_query(socket)
end

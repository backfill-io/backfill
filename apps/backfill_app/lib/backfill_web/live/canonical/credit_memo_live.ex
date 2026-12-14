# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.CreditMemoLive do
  @moduledoc """
  LiveView for canonical Credit Memo management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Inline create/edit form in detail pane
  - Bulk selection and actions
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state
  """
  use BackfillWeb, :live_view

  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [is_dimension_selection: 1]

  alias BackfillWeb.Canonical.CreditMemoLive.Views
  alias BackfillWeb.Live.Canonical.CreditEditor
  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  alias Backfill.ApprovalSettings
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.CreditMemoWorkflow
  alias BackfillWeb.Canonical.CreditMemoLive.Data
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.CreditMemoListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.DocumentLineItems
  import BackfillWeb.Helpers.ListPage.Parsing, only: [parse_date: 1, presence: 1]

  @filter_spec [search: "q", status: "status", source: "source", date_from: "from", date_to: "to"]

  use BackfillWeb.ListPage,
    id_filters: [customer_id: :customer_filter, import_job_id: :import_job_id],
    config_module: CreditMemoListConfig,
    resource_name: :credit_memos,
    load_fn: :load_credit_memos,
    push_url_fn: :push_url_params,
    select_fn: :select_credit_memo,
    clear_fn: :clear_selection,
    load_detail_fn: :load_credit_memo_detail,
    contract: Backfill.Contracts.Surface.CreditMemo,
    saved_views: %{
      scope: :credit_memos,
      base_path: "/credit-memos",
      url_keys: %{"customer_filter" => "customer_id"},
      filter_keys: %{
        "customer_id" => {:assign, :customer_filter},
        "q" => :search,
        "status" => :status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> Mount.init_list_assigns(
        config_module: CreditMemoListConfig,
        resource_name: :credit_memos
      )
      |> assign(:loading, false)
      |> assign(:grouped_credit_memos, nil)
      |> assign(:customers, [])
      |> assign(:journal_entries, [])
      |> assign(:activity_timeline, [])
      |> assign(:related_documents, [])
      |> assign(:memo_customer, nil)
      |> assign(:memo_line_items, [])
      |> assign(:credit_applications, [])
      |> assign(:customer_filter, nil)
      |> assign(:from_invoice_id, nil)
      |> assign(:credit_memo_action_command_key, Ecto.UUID.generate())
      |> assign(:credit_memo_bulk_command_key, Ecto.UUID.generate())
      |> DocumentEditor.init(:credit_memo)

    socket = if connected?(socket), do: load_saved_views(socket), else: socket

    {:ok, socket, layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if connected?(socket) do
      load_page(params, socket)
    else
      {:noreply, socket |> __lp_parse_url_params__(params) |> assign(:loading, true)}
    end
  end

  defp load_page(params, socket) do
    socket =
      socket
      |> __lp_ensure_list_loaded__(params)
      |> DocumentFormHelpers.load_editor_options(
        &DocumentFormHelpers.load_item_and_dimension_options/1
      )
      |> DocumentFormHelpers.prepare_credit_editor(params["id"], :credit_memo_form_command)

    socket =
      case socket.assigns.live_action do
        :index ->
          DocumentEditor.close_form(socket, :selected_credit_memo)

        :show ->
          DocumentEditor.show(socket, params["id"], &load_credit_memo_detail/2)

        :edit ->
          socket |> assign(:from_invoice_id, nil) |> Data.load_credit_memo_for_edit(params["id"])

        :new ->
          socket
          |> CreditEditor.new_form(:selected_credit_memo, %{
            "issued_at" => Date.to_iso8601(Date.utc_today()),
            "customer_id" => ""
          })
          |> assign(from_invoice_id: nil, memo_customer: nil)
          |> maybe_load_from_invoice(params)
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
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1, customer_filter: nil)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do:
      ActivityHelpers.open_activity(socket, "credit_memo", socket.assigns.selected_credit_memo.id)

  # Form events
  @impl true
  def handle_event("validate", %{"credit_memo" => params} = all_params, socket) do
    socket
    |> assign(:form, to_form(params))
    |> DocumentEditor.validate_lines(all_params, &DocumentLineItems.identify_lines/1)
  end

  @impl true
  def handle_event("validate", params, socket),
    do: DocumentEditor.validate_lines(socket, params, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :credit_memo_form_command,
        &handle_event("validate", &1, &2)
      )

  @impl true
  def handle_event("add_line", _params, socket),
    do: DocumentEditor.add_line(socket, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event("remove_line", %{"index" => index}, socket),
    do: DocumentEditor.remove_line(socket, index, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :credit_memo)

  @impl true
  def handle_event("recalculate", _params, socket),
    do: DocumentFormTotals.handle_recalculate(socket, "CreditMemo", &build_calculation_draft/1)

  @impl true
  def handle_event("save", %{"credit_memo" => params} = all_params, socket),
    do: DocumentEditor.require_party(socket, params, all_params, :customer, &save_credit_memo/3)

  @impl true
  def handle_event("void_credit_memo", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :void)
  end

  @impl true
  def handle_event("delete_credit_memo", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :delete)
  end

  @impl true
  def handle_event("submit_credit_memo", %{"id" => id}, socket) do
    action = ApprovalSettings.submit_action(socket.assigns.tenant, "finance.credit_memo")
    perform_lifecycle_action(socket, id, action)
  end

  @impl true
  def handle_event("approve_credit_memo", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :approve)
  end

  @impl true
  def handle_event("reject_credit_memo", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :reject)
  end

  defp save_credit_memo(params, all_params, socket) do
    socket = CreditEditor.prepare_save(socket, all_params)
    result = persist_credit_memo(socket.assigns, params, socket.assigns.line_items)

    DocumentEditor.finish_save(
      socket,
      result,
      all_params["save_action"],
      "Credit memo",
      "/credit-memos",
      &inspect/1
    )
  end

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"filter_customer_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :customer_filter, id, &push_url_params/1)

  @impl true
  def handle_info({"item_selected", payload}, socket),
    do: DocumentEditor.select_item(socket, payload)

  @impl true
  def handle_info({"form_customer_selected", payload}, socket),
    do: DocumentFormHelpers.handle_form_customer_selected(payload, socket)

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({"open_party_creator", payload}, socket),
    do: DocumentFormHelpers.open_party_creator(payload, socket)

  @impl true
  def handle_info({:party_created, %{party: customer, party_type: :customer}}, socket) do
    {:noreply,
     socket
     |> DocumentFormHelpers.put_form_field("customer_id", customer.id)}
  end

  def handle_info({event, payload}, socket) when is_dimension_selection(event),
    do: DocumentFormHelpers.select_dimension(event, payload, socket)

  # ============================================================================
  # Bulk Action Helpers
  # ============================================================================

  defp execute_bulk_action(socket, "apply", _records) do
    socket
    |> put_flash(
      :error,
      "Credit memos must be applied with invoice allocations; bulk status-only apply is disabled."
    )
  end

  defp execute_bulk_action(socket, "void", records) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]
    command_key = socket.assigns.credit_memo_bulk_command_key

    provenance = [
      surface: :ui,
      action: :bulk_void,
      idempotency_scope: "credit_memo:ui:bulk",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.CreditMemoLive:bulk_void"
    ]

    case CreditMemoWorkflow.perform_bulk_action(tenant, records, :void,
           actor: actor,
           actor_provenance: provenance
         ) do
      {:ok, %{failure_count: 0} = result} ->
        socket
        |> assign(:credit_memo_bulk_command_key, Ecto.UUID.generate())
        |> put_flash(:success, "Voided #{result.success_count} credit memo(s)")
        |> load_credit_memos()

      {:ok, %{success_count: 0} = result} ->
        socket
        |> assign(:credit_memo_bulk_command_key, Ecto.UUID.generate())
        |> put_flash(:error, "Failed to void #{result.failure_count} credit memo(s)")
        |> load_credit_memos()

      {:ok, result} ->
        socket
        |> assign(:credit_memo_bulk_command_key, Ecto.UUID.generate())
        |> put_flash(
          :error,
          "Voided #{result.success_count} credit memo(s); #{result.failure_count} failed"
        )
        |> load_credit_memos()

      {:error, reason} ->
        put_flash(socket, :error, "Failed to void credit memos: #{inspect(reason)}")
    end
  end

  defp execute_bulk_action(socket, _action, _records), do: socket

  # ============================================================================
  # Prefill from Source Documents
  # ============================================================================

  defp maybe_load_from_invoice(socket, %{"from_invoice" => invoice_id})
       when invoice_id != "" do
    tenant = socket.assigns.tenant

    case Finance.get_canonical_invoice(invoice_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, invoice} ->
        line_items =
          DocumentLineItems.load_for_edit(invoice.id, tenant.id,
            actor: socket.assigns.actor,
            empty_line_fun: &LineItemsEditor.initial_line_item/0
          )
          |> DocumentLineItems.identify_lines()

        form_data = %{
          "document_number" => "",
          "issued_at" => Date.to_iso8601(Date.utc_today()),
          "currency" => invoice.currency,
          "customer_id" => invoice.customer_id || ""
        }

        socket
        |> assign(:form, to_form(form_data))
        |> assign(:line_items, line_items)
        |> assign(:from_invoice_id, invoice.id)

      {:error, _} ->
        put_flash(socket, :error, "Invoice not found")
    end
  end

  defp maybe_load_from_invoice(socket, _params), do: socket

  # ============================================================================
  # Form Helpers
  # ============================================================================

  defp perform_lifecycle_action(socket, id, action) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]
    command_key = "#{socket.assigns.credit_memo_action_command_key}:#{action}:#{id}"

    provenance = [
      surface: :ui,
      action: action,
      target_document_id: id,
      idempotency_key: command_key,
      idempotency_scope: "credit_memo:ui:lifecycle",
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.CreditMemoLive:#{action}"
    ]

    with {:ok, memo} <-
           Procurement.get_canonical_credit_memo(id, tenant: tenant.id, actor: actor),
         {:ok, updated} <-
           if(action == :post,
             do:
               CreditMemoWorkflow.post(tenant, memo,
                 actor: actor,
                 actor_provenance: provenance
               ),
             else:
               CreditMemoWorkflow.perform_action(tenant, memo, action,
                 actor: actor,
                 actor_provenance: provenance
               )
           ) do
      socket =
        socket
        |> assign(:credit_memo_action_command_key, Ecto.UUID.generate())
        |> load_credit_memos()
        |> put_flash(:success, lifecycle_success_message(action))

      socket =
        if action == :delete,
          do: clear_selection(socket),
          else: assign(socket, :selected_credit_memo, updated)

      {:noreply, socket}
    else
      {:error, %Ash.Error.Invalid{} = error} ->
        {:noreply, put_flash(socket, :error, Exception.message(error))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Failed to #{action} credit memo: #{inspect(reason)}"
         )}
    end
  end

  defp lifecycle_success_message(:submit), do: "Credit memo submitted for approval"
  defp lifecycle_success_message(:post), do: "Credit memo posted"
  defp lifecycle_success_message(:approve), do: "Credit memo approved"
  defp lifecycle_success_message(:reject), do: "Credit memo rejected"
  defp lifecycle_success_message(:void), do: "Credit memo voided"
  defp lifecycle_success_message(:delete), do: "Credit memo removed as a semantic tombstone"

  defp form_provenance(action, target_document_id, command_key) do
    DocumentFormHelpers.command_provenance(
      action,
      target_document_id,
      command_key,
      "credit_memo:ui:form",
      "BackfillWeb.Canonical.CreditMemoLive:save"
    )
  end

  defp build_calculation_draft(socket) do
    params = socket.assigns.form.params || %{}

    DocumentFormTotals.customer_draft(
      socket.assigns,
      DocumentFormHelpers.load_customer(
        params["customer_id"],
        socket.assigns.tenant.id,
        socket.assigns.actor
      ),
      params["customer_id"],
      "issued_at"
    )
  end

  defp persist_credit_memo(assigns, params, lines) do
    issued_at = parse_date(params["issued_at"])
    date = issued_at && Date.to_iso8601(issued_at)
    amount = LineItemsEditor.calculate_total(lines)

    payload = %{
      "document_number" => presence(params["document_number"]),
      "customer_id" => presence(params["customer_id"]),
      "currency" => params["currency"],
      "total_amount" => amount && Decimal.to_string(amount),
      "document_date" => date,
      "effective_date" => date,
      "issued_at" =>
        issued_at && DateTime.to_iso8601(DateTime.new!(issued_at, ~T[00:00:00], "Etc/UTC")),
      "lines" => DocumentFormHelpers.build_workflow_line_payloads(lines, :credit_line)
    }

    {identity, provenance} = memo_command(assigns)

    case CreditMemoWorkflow.process(assigns.tenant, Map.merge(payload, identity),
           actor: assigns[:actor],
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        {:ok,
         Procurement.get_canonical_credit_memo!(id,
           tenant: assigns.tenant.id,
           actor: assigns[:actor]
         )}

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, errors}

      {:error, {:processing_failed, %{reason: reason}}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp memo_command(%{form_mode: :new} = assigns) do
    {%{
       "invoice_id" => assigns[:from_invoice_id],
       "status" => "open",
       "dimensions" => DocumentFormHelpers.header_dimensions(assigns)
     }, form_provenance(:create, nil, assigns.credit_form_command_key)}
  end

  defp memo_command(%{form_mode: :edit, selected_credit_memo: memo} = assigns) do
    source_id = memo.source_id || memo.id

    {%{
       "memo_id" => source_id,
       "source_id" => source_id,
       "source_system" => memo.source_system || "manual",
       "connection_id" => memo.connection_id,
       "status" => if(memo.approval_status == :void, do: "void", else: "open"),
       "approval_status" => to_string(memo.approval_status || :approved)
     }, form_provenance(:update, memo.id, assigns.credit_form_command_key)}
  end

  defp load_credit_memos(socket), do: Data.load_credit_memos(socket)

  defp load_credit_memo_detail(socket, id), do: Data.load_credit_memo_detail(socket, id)

  defp build_export_query(socket), do: Data.build_export_query(socket)
end

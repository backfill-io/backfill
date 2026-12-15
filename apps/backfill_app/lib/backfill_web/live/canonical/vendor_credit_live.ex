# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.VendorCreditLive do
  @moduledoc """
  LiveView for canonical Vendor Credit management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Inline create/edit form in detail pane
  - Bulk selection and actions
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state
  - Approval workflow (Submit / Approve / Reject / Void)
  - Apply to Bills when approved
  """
  use BackfillWeb, :live_view

  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [is_dimension_selection: 1]

  alias BackfillWeb.Canonical.VendorCreditLive.Views
  alias BackfillWeb.Live.Canonical.CreditEditor
  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  alias Backfill.ApprovalSettings
  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.VendorCreditWorkflow
  alias BackfillWeb.Canonical.VendorCreditLive.Data
  alias BackfillWeb.Canonical.VendorCreditLive.FromBill
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.VendorCreditListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.DocumentLineItems
  alias BackfillWeb.SettlementErrors

  import BackfillWeb.Helpers.ListPage.Parsing,
    only: [parse_decimal: 1, parse_date: 1, presence: 1]

  use BackfillWeb.ListPage,
    config_module: VendorCreditListConfig,
    resource_name: :vendor_credits,
    load_fn: :load_vendor_credits,
    push_url_fn: :push_url_params,
    select_fn: :select_vendor_credit,
    clear_fn: :clear_selection,
    load_detail_fn: :load_vendor_credit_detail,
    contract: Backfill.Contracts.Surface.VendorCredit,
    saved_views: {:vendor_credits, "/vendor-credits"}

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> Mount.init_list_assigns(
        config_module: VendorCreditListConfig,
        resource_name: :vendor_credits
      )
      |> assign(:loading, false)
      |> assign(:grouped_vendor_credits, nil)
      |> assign(:vendors, [])
      |> assign(:journal_entries, [])
      |> assign(:activity_timeline, [])
      |> assign(:related_documents, [])
      |> assign(:credit_vendor, nil)
      |> assign(:bill_credit, nil)
      |> assign(:credit_line_items, [])
      |> assign(:vendor_filter, nil)
      |> assign(:account_options, [])
      |> assign(:vendor_credit_action_command_key, Ecto.UUID.generate())
      |> assign(:saved_views, [])
      |> DocumentEditor.init(:vendor_credit)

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
    bill_id = if socket.assigns.live_action == :new, do: params["from_bill"]

    socket =
      socket
      |> __lp_ensure_list_loaded__(params)
      |> DocumentFormHelpers.load_editor_options(fn socket ->
        socket = DocumentFormHelpers.load_item_and_dimension_options(socket)
        if bill_id, do: socket, else: AccountOptions.load_account_options(socket)
      end)
      |> DocumentFormHelpers.prepare_credit_editor(
        bill_id || params["id"],
        :vendor_credit_form_command
      )
      |> assign(:bill_credit, nil)

    socket =
      case socket.assigns.live_action do
        :index ->
          DocumentEditor.close_form(socket, :selected_vendor_credit)

        :show ->
          DocumentEditor.show(socket, params["id"], &load_vendor_credit_detail/2)

        :edit ->
          Data.load_vendor_credit_for_edit(socket, params["id"])

        :new ->
          socket
          |> CreditEditor.new_form(:selected_vendor_credit, %{
            "credit_date" => Date.to_iso8601(Date.utc_today()),
            "vendor_id" => "",
            "total_amount" => "",
            "description" => ""
          })
          |> assign(:credit_vendor, nil)
          |> open_bill_credit(bill_id)
      end

    {:noreply, socket}
  end

  defp open_bill_credit(socket, nil), do: socket

  defp open_bill_credit(socket, id) do
    case FromBill.open(socket, id) do
      {:ok, socket} ->
        socket

      :error ->
        socket
        |> put_flash(:error, "Choose an approved bill with a balance due to create a credit.")
        |> push_navigate(to: ~p"/vendor-bills")
    end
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
    do:
      ActivityHelpers.open_activity(
        socket,
        "vendor_credit",
        socket.assigns.selected_vendor_credit.id
      )

  # Form events
  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :vendor_credit_form_command,
        &handle_event("validate", &1, &2)
      )

  @impl true
  def handle_event("return_to_bill", _, %{assigns: %{bill_credit: %{bill: bill}}} = socket),
    do: {:noreply, push_navigate(socket, to: ~p"/vendor-bills/#{bill.id}")}

  def handle_event("toggle_credit_lines", _, %{assigns: %{bill_credit: %{}}} = socket),
    do: {:noreply, FromBill.toggle(socket)}

  def handle_event(
        "validate",
        %{"vendor_credit" => _} = params,
        %{assigns: %{bill_credit: %{}}} = socket
      ),
      do: FromBill.validate(socket, params)

  def handle_event("validate", %{"vendor_credit" => params} = all_params, socket) do
    socket
    |> assign(:form, to_form(params))
    |> DocumentEditor.validate_lines(all_params, &DocumentLineItems.identify_lines/1)
  end

  @impl true
  def handle_event("validate", params, socket),
    do: DocumentEditor.validate_lines(socket, params, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event("add_line", _params, socket),
    do: DocumentEditor.add_line(socket, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event("remove_line", %{"index" => index}, socket),
    do: DocumentEditor.remove_line(socket, index, &DocumentLineItems.identify_lines/1)

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :vendor_credit)

  @impl true
  def handle_event("recalculate", _params, socket),
    do: DocumentFormTotals.handle_recalculate(socket, "VendorCredit", &build_calculation_draft/1)

  @impl true
  def handle_event(
        "save",
        %{"vendor_credit" => _} = params,
        %{assigns: %{bill_credit: %{}}} = socket
      ),
      do: save_bill_credit(socket, params)

  def handle_event("save", %{"vendor_credit" => params} = all_params, socket),
    do: DocumentEditor.require_party(socket, params, all_params, :vendor, &save_vendor_credit/3)

  @impl true
  def handle_event("void_vendor_credit", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :void, "Vendor credit voided")
  end

  @impl true
  def handle_event("delete_vendor_credit", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :delete, "Vendor credit tombstoned")
  end

  @impl true
  def handle_event("submit_vendor_credit", %{"id" => id}, socket) do
    action = ApprovalSettings.submit_action(socket.assigns.tenant, "finance.vendor_credit")

    message =
      if action == :submit,
        do: "Vendor credit submitted for approval",
        else: "Vendor credit posted"

    perform_lifecycle_action(socket, id, action, message)
  end

  @impl true
  def handle_event("approve_vendor_credit", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :approve, "Vendor credit approved")
  end

  @impl true
  def handle_event("reject_vendor_credit", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :reject, "Vendor credit rejected")
  end

  defp perform_lifecycle_action(socket, client_id, action, success_message) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    with {:selected, {:ok, credit}} <- {:selected, selected_action_credit(socket, client_id)},
         opts = [actor: actor, actor_provenance: lifecycle_provenance(socket, credit, action)],
         {:ok, updated} <- run_lifecycle(tenant, credit, action, opts) do
      socket =
        socket
        |> assign(:vendor_credit_action_command_key, Ecto.UUID.generate())
        |> load_vendor_credits()
        |> put_flash(:success, success_message)

      socket =
        if action == :delete,
          do: clear_selection(socket),
          else: assign(socket, :selected_vendor_credit, updated)

      {:noreply, socket}
    else
      {:selected, {:error, _reason}} when action in [:submit, :post] ->
        {:noreply, put_flash(socket, :error, "Vendor credit not found")}

      {:error, %Ash.Error.Invalid{} = error} when action == :post ->
        {:noreply, put_flash(socket, :error, Exception.message(error))}

      _error ->
        {:noreply, put_flash(socket, :error, "Failed to #{action} vendor credit")}
    end
  end

  defp run_lifecycle(tenant, credit, :post, opts),
    do: VendorCreditWorkflow.post(tenant, credit, opts)

  defp run_lifecycle(tenant, credit, action, opts),
    do: VendorCreditWorkflow.perform_action(tenant, credit, action, opts)

  defp selected_action_credit(socket, client_id),
    do:
      DocumentEditor.selected_for_action(
        socket,
        :selected_vendor_credit,
        client_id,
        &Procurement.get_canonical_vendor_credit/2
      )

  defp lifecycle_provenance(socket, credit, action) do
    command_key = "#{socket.assigns.vendor_credit_action_command_key}:#{action}:#{credit.id}"

    DocumentFormHelpers.command_provenance(
      action,
      credit.id,
      command_key,
      "vendor_credit:ui:lifecycle",
      "BackfillWeb.Canonical.VendorCreditLive:#{action}"
    )
  end

  defp save_bill_credit(socket, params) do
    %{credit_form_command_key: key, bill_credit: source} = assigns = socket.assigns

    provenance =
      DocumentFormHelpers.command_provenance(
        :create,
        nil,
        key,
        "vendor_credit:ui:form",
        "BackfillWeb.Canonical.VendorCreditLive:create"
      )

    with true <- params["_vendor_credit_form_command"] == assigns.credit_form_command_token,
         {:prepared, {:ok, payload, opts}} <- {:prepared, FromBill.command(assigns, params)},
         {:ok, %{document_id: id}} <-
           VendorCreditWorkflow.process(
             assigns.tenant,
             payload,
             [actor: assigns.actor, actor_provenance: provenance, quarantine?: false] ++ opts
           ) do
      {path, message} =
        if source.draft? do
          {~p"/vendor-credits/#{id}",
           "Credit saved as a draft. Submit it for approval before applying it to the bill."}
        else
          {~p"/vendor-bills/#{source.bill.id}", "Vendor credit created and applied to the bill."}
        end

      {:noreply, socket |> put_flash(:success, message) |> push_navigate(to: path)}
    else
      false ->
        DocumentFormHelpers.reject_form_recovery(socket, "Vendor credit")

      {:prepared, {:error, message}} ->
        {:noreply, assign(socket, :credit_error, message)}

      {:error, reason} ->
        message =
          SettlementErrors.message(
            reason,
            "The credit could not be saved. Review the bill and try again."
          )

        {:noreply, assign(socket, :credit_error, message)}
    end
  end

  defp save_vendor_credit(params, all_params, socket) do
    socket = CreditEditor.prepare_save(socket, all_params)
    result = persist_vendor_credit(socket.assigns, params, socket.assigns.line_items)

    socket =
      if match?({:ok, _}, result),
        do: assign(socket, :credit_form_command_key, Ecto.UUID.generate()),
        else: socket

    DocumentEditor.finish_save(
      socket,
      result,
      all_params["save_action"],
      "Vendor credit",
      "/vendor-credits",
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

  defp execute_bulk_action(socket, "void", records) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]
    command_key = "#{socket.assigns.vendor_credit_action_command_key}:bulk:void"

    provenance = [
      surface: :ui,
      action: :bulk_void,
      idempotency_scope: "vendor_credit:ui:bulk",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.VendorCreditLive:bulk_void"
    ]

    case VendorCreditWorkflow.perform_bulk_action(tenant, records, :void,
           actor: actor,
           actor_provenance: provenance
         ) do
      {:ok, %{success_count: success_count, failure_count: failure_count}} ->
        socket
        |> assign(:vendor_credit_action_command_key, Ecto.UUID.generate())
        |> put_flash(
          if(failure_count == 0, do: :success, else: :error),
          "Voided #{success_count} vendor credit(s); #{failure_count} failed"
        )
        |> load_vendor_credits()

      {:error, _reason} ->
        put_flash(socket, :error, "Failed to void selected vendor credits")
    end
  end

  defp execute_bulk_action(socket, _action, _records), do: socket

  # ============================================================================
  # Form Helpers
  # ============================================================================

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
      params["credit_date"]
    )
  end

  defp persist_vendor_credit(assigns, params, lines) do
    amount = parse_decimal(params["total_amount"]) || LineItemsEditor.calculate_total(lines)
    credit_date = parse_date(params["credit_date"])
    date = credit_date && Date.to_iso8601(credit_date)
    vendor_id = presence(params["vendor_id"])
    vendor = Data.load_vendor(vendor_id, assigns.tenant.id, assigns[:actor])

    payload = %{
      "document_number" => presence(params["document_number"]),
      "vendor_id" => vendor_id,
      "vendor_name" => vendor && vendor.name,
      "description" => presence(params["description"]),
      "currency" => params["currency"],
      "total_amount" => amount && Decimal.to_string(amount),
      "document_date" => date,
      "effective_date" => date,
      "credit_date" => date,
      "lines" => DocumentFormHelpers.build_workflow_line_payloads(lines, :credit_line)
    }

    {identity, authority} = vendor_credit_command(assigns)
    key = assigns.credit_form_command_key

    provenance =
      [
        surface: :ui,
        idempotency_scope: "vendor_credit:ui:form",
        idempotency_key: key,
        correlation_id: key
      ] ++ authority

    case VendorCreditWorkflow.process(assigns.tenant, Map.merge(payload, identity),
           actor: assigns[:actor],
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        {:ok,
         Procurement.get_canonical_vendor_credit!(id,
           tenant: assigns.tenant.id,
           actor: assigns[:actor]
         )}

      {:error, {:invalid_payload, errors, _meta}} when assigns.form_mode == :new ->
        {:error, errors}

      {:error, {:processing_failed, %{reason: reason}}} when assigns.form_mode == :new ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp vendor_credit_command(%{form_mode: :new} = assigns) do
    {%{
       "credit_id" => "manual-#{System.system_time(:millisecond)}",
       "source_system" => "manual",
       "status" => "draft",
       "dimensions" => DocumentFormHelpers.header_dimensions(assigns)
     }, [action: :create, executor_id: "BackfillWeb.Canonical.VendorCreditLive:create"]}
  end

  defp vendor_credit_command(%{form_mode: :edit, selected_vendor_credit: credit}) do
    source_id = credit.source_id || credit.id
    status = to_string(credit.approval_status || :draft)

    {%{
       "credit_id" => source_id,
       "source_id" => source_id,
       "source_system" => credit.source_system || "manual",
       "connection_id" => credit.connection_id,
       "status" => status,
       "approval_status" => status
     },
     [
       action: :update,
       target_document_id: credit.id,
       executor_id: "BackfillWeb.Canonical.VendorCreditLive:update"
     ]}
  end

  defp load_vendor_credits(socket), do: Data.load_vendor_credits(socket)

  defp load_vendor_credit_detail(socket, id), do: Data.load_vendor_credit_detail(socket, id)

  defp build_export_query(socket), do: Data.build_export_query(socket)
end

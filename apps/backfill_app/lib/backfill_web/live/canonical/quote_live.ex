# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.QuoteLive do
  @moduledoc """
  LiveView for canonical Quote management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Inline create/edit form in detail pane
  - Bulk selection and actions
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state
  - Quote → Invoice conversion
  """
  use BackfillWeb, :live_view

  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [is_dimension_selection: 1]

  alias Backfill.Documents.VersionedLineItems
  alias BackfillWeb.Canonical.QuoteLive.Views
  alias BackfillWeb.Components.OrderDetailsForm
  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  alias Backfill.Canonical.Quote, as: CanonicalQuote
  alias Backfill.Inbound.Finance.QuoteWorkflow
  alias Backfill.Platform.TransactionCalculator
  alias BackfillWeb.Canonical.QuoteLive.Data
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.QuoteListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.OrderActions
  alias BackfillWeb.Live.Canonical.TransactionCalculation

  import BackfillWeb.Helpers.ListPage.Parsing,
    only: [presence: 1]

  @filter_spec [
    search: "q",
    status: "status",
    approval_status: "approval",
    source: "source",
    date_from: "from",
    date_to: "to"
  ]

  use BackfillWeb.ListPage,
    id_filters: [customer_id: :customer_filter, import_job_id: :import_job_id],
    config_module: QuoteListConfig,
    resource_name: :quotes,
    load_fn: :load_quotes,
    push_url_fn: :push_url_params,
    select_fn: :select_quote,
    clear_fn: :clear_selection,
    load_detail_fn: :load_quote_detail,
    contract: Backfill.Contracts.Surface.Quote,
    saved_views: %{
      scope: :quotes,
      base_path: "/quotes",
      url_keys: %{"customer_filter" => "customer_id"},
      filter_keys: %{
        "customer_id" => {:assign, :customer_filter},
        "q" => :search,
        "status" => :status,
        "approval" => :approval_status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> Mount.init_list_assigns(config_module: QuoteListConfig, resource_name: :quotes)
     |> assign(:loading, false)
     |> assign(:grouped_quotes, nil)
     |> assign(:customers, [])
     |> assign(:journal_entries, [])
     |> assign(:activity_timeline, [])
     |> assign(:related_documents, [])
     |> assign(:quote_customer, nil)
     |> assign(:quote_line_items, [])
     |> assign(:customer_filter, nil)
     |> DocumentEditor.init(:quote)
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
      DocumentFormHelpers.load_editor_options(
        socket,
        &DocumentFormHelpers.load_item_and_dimension_options/1
      )

    socket =
      case socket.assigns.live_action do
        :show ->
          DocumentEditor.show(socket, params["id"], &load_quote_detail/2)

        :new ->
          socket
          |> DocumentEditor.new_form(:selected_quote, &OrderDetailsForm.defaults(:quote, &1))
          |> assign(:line_items, [LineItemsEditor.initial_line_item()])
          |> assign(:quote_customer, nil)
          |> DocumentFormTotals.reset()

        :edit ->
          Data.load_quote_for_edit(socket, params["id"])

        :index ->
          socket
          |> DocumentEditor.close_form(:selected_quote)
      end

    {:noreply, socket}
  end

  # Event Handlers
  # ============================================================================

  @impl true
  defdelegate render(assigns), to: Views

  @impl true
  def handle_event("filter_change", params, socket),
    do: Events.apply_filters(socket, params, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1, customer_filter: nil)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "quote", socket.assigns.selected_quote.id)

  # Form events
  @impl true
  def handle_event("validate", %{"quote" => params} = all_params, socket) do
    params = maybe_default_expires_at(params, socket.assigns.form)
    socket |> assign(:form, to_form(params)) |> DocumentEditor.validate_lines(all_params)
  end

  def handle_event("validate", params, socket),
    do: DocumentEditor.validate_lines(socket, params)

  def handle_event("add_line", _params, socket),
    do: DocumentEditor.add_line(socket)

  def handle_event("remove_line", %{"index" => index}, socket),
    do: DocumentEditor.remove_line(socket, index)

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :quote)

  @impl true
  def handle_event("recalculate", _params, socket),
    do: DocumentFormTotals.handle_recalculate(socket, "Quote", &build_calculation_draft/1)

  @impl true
  def handle_event("save", %{"quote" => params} = all_params, socket),
    do: DocumentEditor.require_party(socket, params, all_params, :customer, &save_quote/3)

  @impl true
  def handle_event("void_quote", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :quote, :void, id, &load_quotes/1)

  @impl true
  def handle_event("delete_quote", %{"id" => id}, socket),
    do:
      OrderActions.handle(socket, :quote, :delete, id, fn socket ->
        socket |> load_quotes() |> clear_selection()
      end)

  @impl true
  def handle_event("submit_quote", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :quote, :submit, id, &load_quotes/1)

  @impl true
  def handle_event("approve_quote", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :quote, :approve, id, &load_quotes/1)

  @impl true
  def handle_event("reject_quote", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :quote, :reject, id, &load_quotes/1)

  @impl true
  def handle_event("send_to_customer", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :quote, :send, id, &load_quotes/1)

  @impl true
  def handle_event("mark_accepted", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :quote, :accept, id, &load_quotes/1)

  @impl true
  def handle_event("mark_expired", %{"id" => id}, socket),
    do: OrderActions.handle(socket, :quote, :expire, id, &load_quotes/1)

  defp save_quote(params, all_params, socket) do
    lines = DocumentEditor.submitted_lines(all_params)
    socket = assign(socket, submitting: true, line_items: lines)
    actor = socket.assigns[:actor]

    result =
      with {:ok, calculation} <-
             TransactionCalculation.calculate(socket, :save, &build_calculation_draft/1,
               entity_type: "Quote",
               operation: if(socket.assigns.form_mode == :new, do: "create", else: "update")
             ) do
        total_amount =
          Map.get(
            %{true => get_in(calculation, ["totals", "total"])},
            calculation["enrichmentEnabled"],
            params["total_amount"]
          )

        params = Map.put(params, "total_amount", total_amount)

        case socket.assigns.form_mode do
          :new ->
            create_quote(
              socket.assigns.tenant,
              params,
              lines,
              actor,
              socket.assigns,
              calculation
            )

          :edit ->
            update_quote(
              socket.assigns.tenant,
              socket.assigns.selected_quote,
              params,
              lines,
              actor,
              calculation
            )
        end
      end

    DocumentEditor.finish_save(socket, result, all_params["save_action"], "Quote", ~p"/quotes")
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

  defp execute_bulk_action(socket, "void", records),
    do: OrderActions.bulk_void(socket, records, "quote", &load_quotes/1)

  defp execute_bulk_action(socket, _action, _records), do: socket

  # ============================================================================
  # Form Helpers
  # ============================================================================

  defp build_calculation_draft(socket) do
    assigns = socket.assigns
    params = assigns.form.params || %{}

    DocumentFormTotals.customer_draft(
      assigns,
      DocumentFormHelpers.load_customer(params["customer_id"], assigns.tenant.id, assigns.actor),
      params["customer_id"],
      "issued_at"
    )
  end

  # Auto-set expiration to issued_at + 30 days when the user changes issued_at
  # and hasn't manually set an expiration date yet.
  defp maybe_default_expires_at(params, prev_form) do
    issued_changed = params["issued_at"] != prev_form[:issued_at].value
    expires_blank = params["expires_at"] in [nil, ""]

    if issued_changed and expires_blank do
      case Date.from_iso8601(params["issued_at"] || "") do
        {:ok, date} -> Map.put(params, "expires_at", Date.to_iso8601(Date.add(date, 30)))
        _ -> params
      end
    else
      params
    end
  end

  defp create_quote(tenant, params, lines, actor, socket_assigns, calculation) do
    payload =
      Map.merge(DocumentFormHelpers.order_payload(params, lines, socket_assigns), %{
        "quote_id" => "manual-#{System.system_time(:millisecond)}",
        "approval_status" => "draft",
        "customer_id" => presence(params["customer_id"])
      })

    with {:ok, payload} <- TransactionCalculator.enrich_transaction_payload(payload, calculation) do
      QuoteWorkflow.process(tenant, payload, actor: actor)
    end
    |> OrderActions.finish_create(:quote, %{description: presence(params["description"])},
      tenant: tenant.id,
      actor: actor
    )
  end

  defp update_quote(tenant, quote, params, lines, actor, calculation) do
    attrs =
      Map.merge(DocumentFormHelpers.order_header(params, lines), %{
        customer_id: presence(params["customer_id"]),
        description: params["description"],
        expires_at: DocumentFormHelpers.midnight_utc(params["expires_at"])
      })

    VersionedLineItems.update_with_lines(quote, attrs, tenant.id, actor, fn updated ->
      build_canonical_struct(updated, params, lines, attrs.total_amount, calculation)
    end)
  end

  defp build_canonical_struct(quote, params, lines, total, calculation) do
    line_items =
      DocumentFormHelpers.product_lines(lines, params["currency"] || quote.currency, fn attrs,
                                                                                        line ->
        struct!(CanonicalQuote.LineItem, Map.put(attrs, :dimensions, line["dimensions"] || %{}))
      end)

    calculation_lines =
      if(calculation["enrichmentEnabled"],
        do: Map.get(calculation, "acceptedComponents", []),
        else: []
      )
      |> Enum.filter(&(&1["type"] in ~w(discount shipping tax)))
      |> Enum.with_index(length(line_items) + 1)
      |> Enum.map(fn {component, idx} ->
        amount = Decimal.new(component["amount"])

        %CanonicalQuote.LineItem{
          line_number: idx,
          line_ref: component["id"],
          line_type: String.to_existing_atom(component["type"]),
          description: component["label"],
          amount: amount,
          currency: params["currency"] || quote.currency,
          quantity: Decimal.new(1),
          unit_amount: amount,
          dimensions: %{},
          metadata:
            component
            |> Map.drop(["amount", "label"])
            |> Map.put("calculation_owned", true)
        }
      end)

    %CanonicalQuote{
      id: quote.document_number || quote.source_id,
      source_id: quote.source_id,
      source_system: quote.source_system || "manual",
      currency: quote.currency,
      total_amount: total,
      status: to_string(quote.status),
      approval_status: to_string(quote.approval_status),
      issued_at: quote.issued_at,
      expires_at: quote.expires_at,
      customer_id: quote.customer_id,
      document_number: quote.document_number,
      line_items: line_items ++ calculation_lines,
      metadata: %{"calculation" => calculation}
    }
  end

  defp load_quotes(socket), do: Data.load_quotes(socket)

  defp load_quote_detail(socket, id), do: Data.load_quote_detail(socket, id)

  defp build_export_query(socket), do: Data.build_export_query(socket)
end

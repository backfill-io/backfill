# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.RefundReceiptLive do
  @moduledoc """
  LiveView for refund receipt list, detail, create, and edit views.
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Parsing

  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [is_dimension_selection: 1]

  alias BackfillWeb.Canonical.RefundReceiptLive.Views
  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  require Ash.Query
  alias Ash.Query
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.RefundReceiptWorkflow
  alias Backfill.Provenance.RefundReceiptCommandIdentity
  alias BackfillWeb.Api.RefundReceipts.Params, as: RefundReceiptParams
  alias BackfillWeb.Api.RefundReceipts.Payloads, as: RefundReceiptPayloads
  alias BackfillWeb.Canonical.RefundReceiptLive.Data
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.RefundReceiptListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  @filter_spec [
    status: "status",
    date_from: {"from", :date},
    date_to: {"to", :date}
  ]

  use BackfillWeb.ListPage,
    id_filters: [customer_id: :customer_filter],
    config_module: RefundReceiptListConfig,
    resource_name: :refund_receipts,
    load_fn: :load_refund_receipts,
    push_url_fn: :push_url_params,
    select_fn: :select_refund_receipt,
    clear_fn: :clear_selection,
    selected_record_key: :selected_refund_receipt,
    load_detail_fn: :load_refund_receipt_detail,
    saved_views: %{
      scope: :refund_receipts,
      base_path: "/refund-receipts",
      url_keys: %{"customer_filter" => "customer_id"},
      filter_keys: %{
        "customer_id" => {:assign, :customer_filter},
        "status" => :status,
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
       config_module: RefundReceiptListConfig,
       resource_name: :refund_receipts,
       selected_record_key: :selected_refund_receipt
     )
     |> assign(:grouped_refund_receipts, nil)
     |> assign(:customers, %{})
     |> assign(:journal_entries, [])
     |> assign(:activity_timeline, [])
     |> assign(:versions, [])
     |> assign(:related_documents, [])
     |> assign(:refund_customer, nil)
     |> assign(:customer_filter, nil)
     |> assign(:form_mode, nil)
     |> assign(:form, nil)
     |> assign(:line_items, [])
     |> assign(:items, [])
     |> assign(:detail_line_items, [])
     |> assign(:line_visible_columns, LineItemsColumns.default_visible(:refund_receipt))
     |> assign(:line_column_picker_open, false)
     |> assign(:submitting, false)
     |> assign(:refund_receipt_form_command_key, form_command_key)
     |> assign(
       :refund_receipt_form_command_token,
       DocumentFormHelpers.sign_form_command(
         socket.assigns,
         tenant.id,
         params["id"],
         form_command_key,
         :refund_receipt_form_command
       )
     )
     |> assign(:refund_receipt_action_command_key, Ecto.UUID.generate())
     |> assign(:from_sales_receipt_id, nil)
     |> assign(:classes, [])
     |> assign(:locations, [])
     |> assign(:dimension_class, nil)
     |> assign(:dimension_location, nil)
     |> assign(:dimensions_per_line, false)
     |> assign(:saved_views, [])
     |> DocumentFormTotals.assign_defaults()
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
          DocumentEditor.show(socket, params["id"], &load_refund_receipt_detail/2)

        :new ->
          socket
          |> DocumentEditor.new_form(:selected_refund_receipt, &default_form_data/1)
          |> assign(:line_items, [Data.new_refund_line()])
          |> assign(:from_sales_receipt_id, nil)
          |> assign(:refund_customer, nil)
          |> DocumentFormTotals.reset()
          |> maybe_load_from_sales_receipt(params)

        :edit ->
          socket
          |> Data.load_refund_receipt_for_edit(params["id"])

        :index ->
          socket
          |> DocumentEditor.close_form(:selected_refund_receipt)
      end

    {:noreply, socket}
  end

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("complete_refund", %{"id" => id}, socket) do
    {:noreply, transition_refund_status(socket, id, :succeeded, "Refund completed")}
  end

  @impl true
  def handle_event("cancel_refund", %{"id" => id}, socket) do
    {:noreply, transition_refund_status(socket, id, :canceled, "Refund canceled")}
  end

  @impl true
  def handle_event("validate", %{"refund_receipt" => params} = all_params, socket) do
    form = to_form(params)

    lines =
      LineItemsEditor.parse_lines(all_params["lines"])
      |> Data.ensure_form_line_identities()
      |> LineItemsEditor.auto_calculate_amounts(all_params["_target"])
      |> DocumentFormTotals.normalize_line_taxes(all_params["_target"])
      |> ensure_trailing_refund_line()

    {:noreply,
     socket
     |> assign(:form, form)
     |> assign(:line_items, lines)
     |> DocumentFormTotals.mark_stale()}
  end

  @impl true
  def handle_event("validate", params, socket) do
    lines =
      LineItemsEditor.parse_lines(params["lines"])
      |> Data.ensure_form_line_identities()
      |> LineItemsEditor.auto_calculate_amounts(params["_target"])
      |> DocumentFormTotals.normalize_line_taxes(params["_target"])
      |> ensure_trailing_refund_line()

    {:noreply, socket |> assign(:line_items, lines) |> DocumentFormTotals.mark_stale()}
  end

  @impl true
  def handle_event("add_line", _params, socket) do
    next_idx = length(socket.assigns.line_items)
    lines = socket.assigns.line_items ++ [Data.new_refund_line(next_idx)]
    {:noreply, socket |> assign(:line_items, lines) |> DocumentFormTotals.mark_stale()}
  end

  @impl true
  def handle_event("remove_line", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    lines = List.delete_at(socket.assigns.line_items, index)
    lines = if Enum.empty?(lines), do: [Data.new_refund_line()], else: lines
    {:noreply, socket |> assign(:line_items, lines) |> DocumentFormTotals.mark_stale()}
  end

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :refund_receipt)

  @impl true
  def handle_event("recalculate", _params, socket),
    do: DocumentFormTotals.handle_recalculate(socket, "RefundReceipt", &build_calculation_draft/1)

  @impl true
  def handle_event("save", %{"refund_receipt" => params} = all_params, socket) do
    save_refund_receipt(params, all_params, socket)
  end

  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :refund_receipt_form_command,
        &handle_event("validate", &1, &2)
      )

  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(
        socket,
        params,
        ~w(status date_from date_to)a,
        &push_url_params/1
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1, customer_filter: nil)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do:
      ActivityHelpers.open_activity(
        socket,
        "refund_receipt",
        socket.assigns.selected_refund_receipt.id
      )

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"form_customer_selected", payload}, socket),
    do: DocumentFormHelpers.handle_form_customer_selected(payload, socket)

  @impl true
  def handle_info({"open_party_creator", payload}, socket),
    do: DocumentFormHelpers.open_party_creator(payload, socket)

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({:party_created, %{party: customer, party_type: :customer}}, socket) do
    {:noreply,
     socket
     |> DocumentFormHelpers.put_form_field("customer_id", customer.id)}
  end

  @impl true
  def handle_info({"item_selected", payload}, socket) do
    {:noreply, socket} = DocumentFormHelpers.handle_item_selected(payload, socket)
    {:noreply, DocumentFormTotals.mark_stale(socket)}
  end

  def handle_info({event, payload}, socket) when is_dimension_selection(event),
    do: DocumentFormHelpers.select_dimension(event, payload, socket)

  # ============================================================================
  # Save Logic
  # ============================================================================

  defp save_refund_receipt(params, all_params, socket) do
    lines =
      all_params["lines"]
      |> LineItemsEditor.parse_lines()
      |> LineItemsEditor.auto_calculate_amounts()
      |> Enum.reject(&LineItemsEditor.line_blank?/1)
      |> Data.ensure_form_line_identities()
      |> DocumentFormTotals.normalize_line_taxes(nil)

    socket =
      socket
      |> assign(:submitting, true)
      |> assign(:line_items, ensure_trailing_refund_line(lines))

    actor = socket.assigns[:actor]
    command_key = socket.assigns.refund_receipt_form_command_key

    result =
      case socket.assigns.form_mode do
        :new ->
          create_refund_receipt(
            socket.assigns.tenant,
            params,
            lines,
            actor,
            socket.assigns,
            command_key
          )

        :edit ->
          update_refund_receipt(
            socket.assigns.tenant,
            socket.assigns.selected_refund_receipt,
            params,
            lines,
            actor,
            socket.assigns,
            command_key
          )
      end

    case result do
      {:ok, receipt} ->
        socket =
          socket
          |> assign(:submitting, false)
          |> assign(:refund_receipt_form_command_key, Ecto.UUID.generate())
          |> assign(:form_mode, nil)
          |> assign(:form, nil)
          |> put_flash(
            :info,
            if(socket.assigns.form_mode == :new,
              do: "Refund receipt created",
              else: "Refund receipt updated"
            )
          )

        case all_params["save_action"] do
          "save" -> {:noreply, push_navigate(socket, to: ~p"/refund-receipts/#{receipt.id}")}
          _close -> {:noreply, push_navigate(socket, to: ~p"/refund-receipts")}
        end

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Failed to save refund receipt: #{inspect(reason)}")}
    end
  end

  defp create_refund_receipt(tenant, params, lines, actor, socket_assigns, command_key) do
    attrs = build_form_payload(params, lines, socket_assigns)

    with {:ok, payload} <-
           RefundReceiptParams.normalize_create_attrs(attrs, tenant.id, "ui",
             default_refund_id: RefundReceiptCommandIdentity.generated_source_id(:ui, command_key)
           ),
         {:ok, %{document_id: id}} <-
           RefundReceiptWorkflow.process(tenant, payload,
             actor: actor,
             actor_provenance: form_provenance(:create, nil, command_key),
             quarantine?: false
           ) do
      Procurement.get_canonical_refund_receipt(id, tenant: tenant.id, actor: actor)
    end
  end

  defp update_refund_receipt(
         tenant,
         receipt,
         params,
         lines,
         actor,
         socket_assigns,
         command_key
       ) do
    latest_payload = RefundReceiptPayloads.fetch_latest_payload(receipt.id, tenant.id, actor)

    payload =
      receipt
      |> RefundReceiptParams.normalize_update_payload(
        latest_payload,
        build_form_payload(params, lines, socket_assigns)
      )

    with {:ok, %{document_id: id}} <-
           RefundReceiptWorkflow.process(tenant, payload,
             actor: actor,
             actor_provenance: form_provenance(:update, receipt.id, command_key),
             quarantine?: false
           ) do
      Procurement.get_canonical_refund_receipt(id, tenant: tenant.id, actor: actor)
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp build_form_payload(params, lines, socket_assigns) do
    total = LineItemsEditor.calculate_total(lines)
    refund_date = Parsing.parse_date(params["refund_date"])

    refund_date =
      if refund_date do
        DateTime.new!(refund_date, ~T[00:00:00], "Etc/UTC")
      end

    payload = %{
      "document_number" => Parsing.presence(params["document_number"]),
      "customer_id" => Parsing.presence(params["customer_id"]),
      "status" => params["status"] || "succeeded",
      "reason" => Parsing.presence(params["reason"]),
      "currency" => params["currency"],
      "total_amount" => total && Decimal.to_string(total),
      "document_date" =>
        if(refund_date, do: refund_date |> DateTime.to_date() |> Date.to_iso8601()),
      "effective_date" =>
        if(refund_date, do: refund_date |> DateTime.to_date() |> Date.to_iso8601()),
      "refund_date" => refund_date && DateTime.to_iso8601(refund_date),
      "payment_id" => Parsing.presence(params["payment_id"]),
      "charge_id" => Parsing.presence(params["charge_id"]),
      "lines" => build_refund_line_payloads(lines),
      "dimensions" => DocumentFormHelpers.header_dimensions(socket_assigns)
    }

    payload =
      if map_size(payload["dimensions"]) == 0,
        do: Map.delete(payload, "dimensions"),
        else: payload

    case socket_assigns[:from_sales_receipt_id] do
      source_id when is_binary(source_id) and source_id != "" ->
        Map.put(payload, "source_metadata", %{
          "origin_document_id" => source_id,
          "origin_document_type" => "sales_receipt"
        })

      _none ->
        payload
    end
  end

  defp build_refund_line_payloads(lines) do
    lines
    |> DocumentFormTotals.normalize_line_taxes(nil)
    |> Enum.with_index(1)
    |> Enum.map(fn {line, idx} ->
      line_key = line["line_key"] || line["line_ref"]

      %{
        "line_number" => idx,
        "line_key" => line_key,
        "line_ref" => line_key,
        "line_type" => "product",
        "description" => Parsing.presence(line["description"]),
        "amount" => decimal_string(LineItemsEditor.calculate_line_amount(line)),
        "quantity" =>
          decimal_string(LineItemsEditor.parse_decimal(line["quantity"], Decimal.new(1))),
        "unit_amount" =>
          decimal_string(LineItemsEditor.parse_decimal(line["unit_amount"] || line["rate"])),
        "product_id" => Parsing.presence(line["item_id"] || line["product_id"]),
        "account_id" => Parsing.presence(line["account_id"]),
        "account_code" => Parsing.presence(line["account_code"]),
        "discount_amount" => Parsing.presence(line["discount_amount"]),
        "tax_code" => Parsing.presence(line["tax_code"]),
        "taxable_amount" => Parsing.presence(line["taxable_amount"]),
        "tax_rate" => Parsing.presence(line["tax_rate"]),
        "tax_amount" => Parsing.presence(line["tax_amount"]),
        "tax_status" => Parsing.presence(line["tax_status"]),
        "tax_exempt_reason" => Parsing.presence(line["tax_exempt_reason"]),
        "amount_includes_tax" => line["amount_includes_tax"] in [true, "true"],
        "tax_details" => line["tax_details"] || [],
        "dimensions" => line["dimensions"] || %{},
        "metadata" => %{"item_id" => line["item_id"]}
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
    end)
  end

  defp form_provenance(action, target_document_id, command_key) do
    DocumentFormHelpers.command_provenance(
      action,
      target_document_id,
      command_key,
      "refund_receipt:ui:form",
      "BackfillWeb.Canonical.RefundReceiptLive:#{action}"
    )
  end

  # ============================================================================
  # Prefill from Source Documents
  # ============================================================================

  defp maybe_load_from_sales_receipt(socket, %{"from_sales_receipt" => sr_id})
       when sr_id != "" do
    tenant = socket.assigns.tenant

    case Finance.get_sales_receipt(sr_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, sr} ->
        line_items =
          DocumentLineItems.load_for_edit(sr.id, tenant.id,
            actor: socket.assigns.actor,
            empty_line_fun: fn ->
              %{
                "line_ref" => Ecto.UUID.generate(),
                "item_id" => nil,
                "description" => sr.customer_name || "Refund",
                "quantity" => "1",
                "rate" => to_string(sr.total_amount || ""),
                "amount" => to_string(sr.total_amount || "")
              }
            end
          )
          |> Data.ensure_form_line_identities()

        # Resolve customer: prefer customer_id, fall back to lookup by customer_name
        customer_id = resolve_customer_for_prefill(sr, tenant, socket.assigns[:actor])

        form_data = %{
          "document_number" => "",
          "currency" => sr.currency,
          "status" => "succeeded",
          "customer_id" => customer_id,
          "reason" => "requested_by_customer",
          "refund_date" => Date.to_iso8601(Date.utc_today()),
          "payment_id" => "",
          "charge_id" => ""
        }

        socket
        |> assign(:form, to_form(form_data))
        |> assign(:line_items, line_items)
        |> assign(:from_sales_receipt_id, sr.id)

      {:error, _} ->
        put_flash(socket, :error, "Sales receipt not found")
    end
  end

  defp maybe_load_from_sales_receipt(socket, _params), do: socket

  defp resolve_customer_for_prefill(sr, tenant, actor) do
    cond do
      sr.customer_id not in [nil, ""] ->
        sr.customer_id

      sr.customer_name not in [nil, ""] ->
        # Look up customer by name for the SearchableSelect
        case Backfill.Resources.Finance.Customer
             |> Query.for_read(:read, %{}, actor: actor, tenant: tenant.id)
             |> Query.filter(name == ^sr.customer_name)
             |> Ash.read_one() do
          {:ok, %{id: id}} when not is_nil(id) -> id
          _ -> ""
        end

      true ->
        ""
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp default_form_data(currency) do
    %{
      "document_number" => "",
      "currency" => currency,
      "status" => "succeeded",
      "customer_id" => "",
      "reason" => "",
      "refund_date" => Date.to_iso8601(Date.utc_today()),
      "payment_id" => "",
      "charge_id" => ""
    }
  end

  defp build_calculation_draft(socket) do
    params = socket.assigns.form.params || %{}
    customer = socket.assigns[:refund_customer]
    tenant_id = socket.assigns.tenant && socket.assigns.tenant.id

    %{
      "customer_id" => params["customer_id"],
      "currency" => params["currency"],
      "document_date" => params["refund_date"],
      "customer" =>
        Backfill.Addresses.CalculatorInput.customer_snapshot(tenant_id, customer,
          addressable_type: "customer"
        ),
      "addresses" =>
        Backfill.Addresses.CalculatorInput.addresses(
          tenant_id,
          "customer",
          customer && customer.id
        ),
      "lines" => Enum.map(socket.assigns.line_items, &DocumentFormTotals.calculation_line/1)
    }
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp transition_refund_status(socket, id, new_status, success_message) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]
    action = if new_status == :succeeded, do: :complete, else: :void

    case Procurement.get_canonical_refund_receipt(id, tenant: tenant.id, actor: actor) do
      {:ok, receipt} ->
        command_key =
          "#{socket.assigns.refund_receipt_action_command_key}:#{action}:#{receipt.id}"

        provenance = [
          surface: :ui,
          action: action,
          target_document_id: receipt.id,
          idempotency_key: command_key,
          idempotency_scope: "refund_receipt:ui:lifecycle",
          correlation_id: command_key,
          executor_id: "BackfillWeb.Canonical.RefundReceiptLive:#{action}"
        ]

        case RefundReceiptWorkflow.perform_action(tenant, receipt, action,
               actor: actor,
               actor_provenance: provenance
             ) do
          {:ok, updated} ->
            socket
            |> assign(:refund_receipt_action_command_key, Ecto.UUID.generate())
            |> put_flash(:info, success_message)
            |> assign(:selected_refund_receipt, updated)

          {:error, _reason} ->
            put_flash(socket, :error, "Failed to update refund status")
        end

      {:error, _} ->
        put_flash(socket, :error, "Refund receipt not found")
    end
  end

  defp ensure_trailing_refund_line([]), do: [Data.new_refund_line()]

  defp ensure_trailing_refund_line(lines) do
    if LineItemsEditor.line_blank?(List.last(lines)),
      do: lines,
      else: lines ++ [Data.new_refund_line(length(lines))]
  end

  defp decimal_string(nil), do: nil
  defp decimal_string(%Decimal{} = value), do: Decimal.to_string(value)
  defp decimal_string(value), do: to_string(value)

  defp load_refund_receipts(socket), do: Data.load_refund_receipts(socket)

  defp load_refund_receipt_detail(socket, id), do: Data.load_refund_receipt_detail(socket, id)
end

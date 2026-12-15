# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceFormLive.Form do
  @moduledoc """
  Form event handlers, CRUD operations, and parsing helpers for InvoiceFormLive.

  Public event handlers accept `(params, socket)` and return `{:noreply, socket}`.
  """
  import Phoenix.LiveView,
    only: [put_flash: 3, push_navigate: 2, push_event: 3, consume_uploaded_entries: 3]

  import Phoenix.Component, only: [assign: 2, assign: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Platform.TransactionCalculator
  alias Backfill.Uploads
  alias BackfillWeb.Canonical.InvoiceFormLive.Data
  alias BackfillWeb.Canonical.InvoiceFormLive.Form.Lines
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.TransactionCalculation

  @terms_options [
    {"due_on_receipt", "Due on Receipt", 0},
    {"net_15", "Net 15", 15},
    {"net_30", "Net 30", 30},
    {"net_60", "Net 60", 60}
  ]

  # ============================================================================
  # Form Data Helpers
  # ============================================================================

  def initial_form_data(currency) do
    today = Date.utc_today() |> Date.to_iso8601()

    %{
      "document_number" => "",
      "status" => "draft",
      "currency" => currency,
      "source_system" => "manual",
      "issued_at" => today,
      "due_at" => calculate_due_date(today, "net_30"),
      "terms" => "net_30",
      "customer_id" => nil
    }
  end

  defdelegate initial_line_item(index), to: Lines

  def ensure_server_line_ids(lines) do
    Enum.map(lines, fn line ->
      if line["id"] in [nil, ""], do: Map.put(line, "id", Ash.UUID.generate()), else: line
    end)
  end

  def terms_options, do: @terms_options

  def calculate_due_date(nil, _terms), do: ""
  def calculate_due_date("", _terms), do: ""

  def calculate_due_date(issued_at, terms) do
    case Date.from_iso8601(issued_at) do
      {:ok, date} ->
        days = get_term_days(terms)
        Date.add(date, days) |> Date.to_iso8601()

      _ ->
        ""
    end
  end

  # ============================================================================
  # Form Event Handlers
  # ============================================================================

  def handle_validate(%{"invoice" => invoice_params} = params, socket) do
    lines =
      Lines.validate_lines(params["lines"], params["_target"], socket.assigns[:line_items] || [])

    socket =
      socket
      |> assign(:form_data, Map.merge(socket.assigns.form_data, invoice_params))
      |> assign(:line_items, lines)
      |> TransactionCalculation.mark_stale()
      |> maybe_mark_dirty()

    {:noreply, socket}
  end

  def handle_validate(params, socket) do
    lines =
      Lines.validate_lines(params["lines"], params["_target"], socket.assigns[:line_items] || [])

    socket =
      socket
      |> assign(:line_items, lines)
      |> TransactionCalculation.mark_stale()
      |> maybe_mark_dirty()

    {:noreply, socket}
  end

  def handle_update_due_date(%{"invoice" => invoice_params}, socket) do
    form_data = Map.merge(socket.assigns.form_data, invoice_params)

    # Calculate due date based on terms and invoice date
    due_at = calculate_due_date(form_data["issued_at"], form_data["terms"])
    form_data = Map.put(form_data, "due_at", due_at)

    {:noreply, socket |> assign(:form_data, form_data) |> TransactionCalculation.mark_stale()}
  end

  def handle_add_line(_params, socket) do
    next_idx = length(socket.assigns.line_items)
    lines = socket.assigns.line_items ++ [initial_line_item(next_idx)]
    {:noreply, socket |> assign(:line_items, lines) |> TransactionCalculation.mark_stale()}
  end

  def handle_remove_line(%{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    {removed, lines} = List.pop_at(socket.assigns.line_items, index)
    lines = if Enum.empty?(lines), do: [initial_line_item(0)], else: lines

    # Deleting a row destroys hidden state (tax details, dimensions) too, so
    # offer undo instead of a confirm dialog. Blank rows aren't worth a banner.
    removed_line =
      if removed && not LineItemsEditor.line_blank?(removed),
        do: %{index: index, line: removed}

    {:noreply,
     socket
     |> assign(:line_items, lines)
     |> assign(:removed_line, removed_line)
     |> TransactionCalculation.mark_stale()}
  end

  defdelegate handle_undo_remove_line(socket), to: DocumentEditor, as: :undo_remove_line

  def handle_reorder_lines(params, socket),
    do: DocumentEditor.handle("reorder_lines", params, socket, :invoice_form)

  def handle_recalculate(_params, socket) do
    TransactionCalculation.recalculate(socket, &build_calculation_draft/1, calculation_options())
  end

  def handle_show_item_panel(params, socket) do
    pending_index =
      params
      |> Map.get("transaction-id", Map.get(params, "transaction_id"))
      |> Lines.parse_line_index()

    {:noreply,
     socket
     |> assign(:show_item_panel, true)
     |> assign(:item_panel_prefill_name, Lines.presence(params["name"]))
     |> assign(:pending_item_line_index, pending_index)}
  end

  def handle_close_item_panel(_params, socket) do
    # Don't close the item panel if the account panel is open (Escape key propagation)
    if socket.assigns[:show_account_panel] do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:show_item_panel, false)
       |> assign(:pending_item_line_index, nil)}
    end
  end

  def handle_save(%{"invoice" => invoice_params} = params, socket) do
    form_lines =
      params["lines"]
      |> Lines.parse_lines()
      |> Lines.preserve_prefilled_fields(socket.assigns.line_items, nil)
      |> Lines.sync_line_amounts(nil)
      |> merge_line_dimensions(socket.assigns.line_items)
      |> DocumentFormTotals.normalize_line_taxes(nil)

    # Keep the grid's row numbers for validation, but omit blank rows from calculations and writes.
    lines = LineItemsEditor.strip_empty_lines(form_lines)
    form_data = Map.merge(socket.assigns.form_data, invoice_params)
    socket = assign(socket, form_data: form_data, line_items: lines)

    with false <-
           TransactionCalculation.save_blocked_by_current_conflicts?(
             socket,
             &build_calculation_draft/1,
             calculation_options()
           ),
         {:ok, _} <- validate_form(form_data, form_lines) do
      case socket.assigns.live_action do
        :new -> create_invoice(socket, form_data, lines)
        :edit -> edit_invoice(socket, form_data, lines)
      end
    else
      true ->
        {:noreply, put_flash(socket, :error, "Resolve calculation conflicts before saving.")}

      {:error, errors} ->
        {:noreply, assign(socket, errors: errors, line_items: form_lines)}
    end
  end

  def handle_item_created(item, socket) do
    # Update line item if we were adding from a specific line
    socket =
      case socket.assigns.pending_item_line_index do
        nil ->
          socket

        index ->
          line_items = socket.assigns.line_items

          updated_line =
            line_items
            |> Enum.at(index)
            |> DocumentFormHelpers.apply_item_to_line(item,
              overwrite_rate: true,
              account_field: :revenue_account_id
            )

          updated_items = List.replace_at(line_items, index, updated_line)
          assign(socket, :line_items, updated_items)
      end

    socket
    |> assign(:show_item_panel, false)
    |> assign(:pending_item_line_index, nil)
    |> Data.load_items()
    |> TransactionCalculation.mark_stale()
    |> maybe_mark_dirty()
    |> put_flash(:success, "Item created")
  end

  # The path is supplied by LiveView's consume_uploaded_entries/3 callback.
  # sobelow_skip ["Traversal.FileModule"]
  def handle_attachment_upload(socket, invoice_id) do
    tenant = socket.assigns.tenant

    consume_uploaded_entries(socket, :attachment, fn %{path: path}, entry ->
      # Read file data
      data = File.read!(path)

      # Store in S3/Tigris
      case Backfill.Storage.put_attachment(tenant.id, invoice_id, entry.client_name, data) do
        {:ok, %{key: key}} ->
          # Fetch the invoice to update it
          case Finance.get_canonical_invoice(invoice_id,
                 tenant: tenant.id,
                 actor: socket.assigns[:actor]
               ) do
            {:ok, invoice} ->
              # Update the invoice with attachment info
              attrs = %{
                attachment_url: nil,
                attachment_filename: entry.client_name,
                attachment_content_type: entry.client_type,
                attachment_storage_path: key
              }

              case Finance.attach_invoice_file(invoice, attrs,
                     tenant: tenant.id,
                     actor: socket.assigns[:actor]
                   ) do
                {:ok, _} ->
                  # Create Upload record for File Cabinet tracking
                  track_attachment_upload(socket, entry, key, data, "invoice", invoice_id)
                  {:ok, key}

                {:error, reason} ->
                  {:error, reason}
              end

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp track_attachment_upload(socket, entry, storage_key, data, linked_type, linked_id) do
    attrs = %{
      filename: entry.client_name,
      content_type: entry.client_type,
      meta: %{
        "upload_type" => "#{linked_type}_attachment",
        "linked_type" => linked_type,
        "linked_id" => linked_id
      }
    }

    Uploads.track_attachment(
      socket.assigns.tenant,
      socket.assigns[:actor],
      attrs,
      storage_key,
      byte_size(data)
    )
  end

  # ============================================================================
  # Create Invoice
  # ============================================================================

  defp create_invoice(socket, form_data, lines) do
    case calculate_invoice(socket, :save) do
      {:ok, calculation} ->
        do_create_invoice(
          socket,
          form_data,
          lines,
          calculation_total(calculation, lines),
          calculation
        )

      {:error, calculation} ->
        {:noreply,
         socket
         |> TransactionCalculation.assign_result(calculation, :error)
         |> put_flash(:error, calculation_error_message(calculation))}
    end
  end

  defp do_create_invoice(socket, form_data, lines, total, calculation) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]
    payload = build_create_payload(socket, form_data, lines, total)

    payload
    |> TransactionCalculator.enrich_invoice_payload(calculation)
    |> create_invoice_result(tenant, actor, invoice_provenance(socket, :create))
    |> handle_create_invoice_result(socket)
  end

  defp build_create_payload(socket, form_data, lines, total) do
    %{
      "document_number" => Lines.presence(form_data["document_number"]),
      "currency" => form_data["currency"],
      "total_amount" => Decimal.to_string(total),
      "customer_id" => form_data["customer_id"],
      "status" => form_data["status"] || "draft",
      "issued_at" => Lines.format_datetime(form_data["issued_at"]),
      "due_at" => Lines.format_datetime(form_data["due_at"]),
      "lines" => Lines.build_payload_lines(lines),
      "dimensions" => DocumentFormHelpers.header_dimensions(socket.assigns),
      "metadata" => %{
        "document_number" => form_data["document_number"],
        "terms" => form_data["terms"]
      }
    }
  end

  defp create_invoice_result({:ok, payload}, tenant, actor, provenance),
    do: create_invoice_via_workflow(tenant, payload, actor, provenance)

  defp create_invoice_result({:error, calculation}, _tenant, _actor, _provenance),
    do: {:error, {:calculation_failed, calculation}}

  defp handle_create_invoice_result(result, socket) do
    case result do
      {:ok, result} ->
        # Handle attachment upload if any
        _upload_results = handle_attachment_upload(socket, result.document_id)

        # Link to source quote if created from quote conversion
        maybe_link_source_document(
          socket,
          result.document_id,
          :from_quote_id,
          "quote",
          "invoice"
        )

        {:noreply,
         socket
         |> put_flash(:success, "Invoice created successfully.")
         |> push_navigate(to: ~p"/invoices/#{result.document_id}")}

      {:error, {:reactor_failed, errors}} ->
        message = invoice_workflow_error(errors)

        {:noreply,
         socket
         |> put_flash(:error, message)
         |> assign(:errors, %{base: message})}

      {:error, {:calculation_failed, calculation}} ->
        {:noreply,
         socket
         |> TransactionCalculation.assign_result(calculation, :error)
         |> put_flash(:error, calculation_error_message(calculation))}

      {:error, reason} ->
        message = invoice_workflow_error(reason)

        {:noreply,
         socket
         |> put_flash(:error, message)
         |> assign(:errors, %{base: message})}
    end
  end

  defp create_invoice_via_workflow(tenant, payload, actor, provenance) do
    case InvoiceWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance
         ) do
      {:ok, result} -> {:ok, result}
      {:error, {:invalid_payload, errors, _meta}} -> {:error, {:reactor_failed, errors}}
      {:error, {:processing_failed, detail}} -> {:error, {:reactor_failed, detail}}
      {:error, errors} -> {:error, {:reactor_failed, errors}}
    end
  end

  # ============================================================================
  # Edit Invoice (Edit-as-New-Version)
  # ============================================================================

  defp edit_invoice(socket, form_data, lines) do
    case calculate_invoice(socket, :save) do
      {:ok, calculation} ->
        do_edit_invoice(socket, form_data, lines, calculation)

      {:error, calculation} ->
        {:noreply,
         socket
         |> TransactionCalculation.assign_result(calculation, :error)
         |> put_flash(:error, calculation_error_message(calculation))}
    end
  end

  defp do_edit_invoice(socket, form_data, lines, calculation) do
    invoice = socket.assigns.invoice
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]
    total = calculation_total(calculation, lines)

    payload =
      socket
      |> build_edit_payload(form_data, lines, total)
      |> TransactionCalculator.enrich_invoice_payload(calculation)

    payload
    |> create_invoice_result(tenant, actor, invoice_provenance(socket, :update, invoice.id))
    |> handle_edit_invoice_result(socket, invoice.id)
  end

  defp build_edit_payload(socket, form_data, lines, total) do
    invoice = socket.assigns.invoice
    source_id = invoice.source_id || invoice.id

    %{
      "source_system" => invoice.source_system || form_data["source_system"] || "manual",
      "connection_id" => invoice.connection_id,
      "source_id" => source_id,
      "invoice_id" => source_id,
      "document_number" => Lines.presence(form_data["document_number"]),
      "currency" => form_data["currency"],
      "total_amount" => Decimal.to_string(total),
      "customer_id" => form_data["customer_id"],
      "status" => form_data["status"] || "draft",
      "issued_at" => Lines.format_datetime(form_data["issued_at"]),
      "due_at" => Lines.format_datetime(form_data["due_at"]),
      "lines" => Lines.build_payload_lines(lines),
      "dimensions" => DocumentFormHelpers.header_dimensions(socket.assigns),
      "metadata" => %{
        "document_number" => form_data["document_number"],
        "terms" => form_data["terms"]
      }
    }
  end

  defp handle_edit_invoice_result({:ok, result}, socket, invoice_id) do
    _upload_results = handle_attachment_upload(socket, result.document_id)

    {:noreply,
     socket
     |> put_flash(:success, "Invoice updated successfully.")
     |> push_navigate(to: ~p"/invoices/#{invoice_id}")}
  end

  defp handle_edit_invoice_result({:error, {:reactor_failed, errors}}, socket, _invoice_id) do
    message = invoice_workflow_error(errors)

    {:noreply,
     socket
     |> put_flash(:error, message)
     |> assign(:errors, %{base: message})}
  end

  defp handle_edit_invoice_result({:error, reason}, socket, _invoice_id) do
    message = invoice_workflow_error(reason)

    {:noreply,
     socket
     |> put_flash(:error, message)
     |> assign(:errors, %{base: message})}
  end

  # ============================================================================
  # Validation
  # ============================================================================

  def validate_form(form_data, lines) do
    errors =
      %{}
      |> put_required_error(form_data, "customer_id", :customer_id, "Customer is required")
      |> put_required_error(form_data, "currency", :currency, "Currency is required")
      |> put_required_error(form_data, "issued_at", :issued_at, "Invoice date is required")
      |> put_line_presence_error(lines)
      |> put_line_identity_error(lines)
      |> put_line_input_errors(lines)

    if Enum.empty?(errors) do
      {:ok, nil}
    else
      {:error, errors}
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp put_required_error(errors, form_data, key, error_key, message) do
    if form_data[key] in [nil, ""], do: Map.put(errors, error_key, message), else: errors
  end

  defp put_line_presence_error(errors, lines) do
    if Enum.all?(lines, fn line ->
         line["description"] in [nil, ""] and line["amount"] in [nil, ""] and
           line["item_id"] in [nil, ""]
       end) do
      Map.put(errors, :lines, "At least one line item is required")
    else
      errors
    end
  end

  defp put_line_identity_error(errors, lines) do
    line_ids = Enum.map(lines, & &1["id"])

    if Enum.any?(line_ids, &(&1 in [nil, ""])) or
         length(line_ids) != MapSet.size(MapSet.new(line_ids)) do
      Map.put_new(
        errors,
        :lines,
        "Line item identity changed unexpectedly. Reload the invoice and try again."
      )
    else
      errors
    end
  end

  defp put_line_input_errors(%{lines: _} = errors, _lines), do: errors

  defp put_line_input_errors(errors, lines) do
    case line_input_errors(lines) do
      inputs when map_size(inputs) == 0 -> errors
      inputs -> Map.put(errors, :line_inputs, inputs)
    end
  end

  def line_input_errors(lines) do
    for {line, index} <- Enum.with_index(lines),
        not LineItemsEditor.line_blank?(line),
        line["rate"] in [nil, ""],
        into: %{} do
      message =
        if line["item_id"] in [nil, ""] do
          "Line #{index + 1} needs a rate. Select a product or service with a price, or enter a rate manually."
        else
          "Enter a rate for the product or service on line #{index + 1}."
        end

      {index, %{"rate" => message}}
    end
  end

  defp merge_line_dimensions(new_lines, old_lines) do
    Enum.map(new_lines, fn line ->
      old = Enum.find(old_lines, &(&1["id"] == line["id"]))

      case old do
        %{"dimensions" => dims} when is_map(dims) and dims != %{} ->
          Map.put(line, "dimensions", dims)

        _ ->
          line
      end
    end)
  end

  defp maybe_mark_dirty(socket) do
    if socket.assigns[:invoice] && !socket.assigns[:form_dirty] do
      socket
      |> assign(:form_dirty, true)
      |> push_event("set_dirty", %{dirty: true})
    else
      socket
    end
  end

  defp calculate_invoice(socket, mode) do
    TransactionCalculation.calculate(
      socket,
      mode,
      &build_calculation_draft/1,
      calculation_options()
    )
  end

  defp build_calculation_draft(socket) do
    build_invoice_calculation_draft(
      socket.assigns.form_data,
      socket.assigns.line_items,
      socket.assigns[:selected_customer],
      socket.assigns.tenant && socket.assigns.tenant.id
    )
  end

  defp build_invoice_calculation_draft(form_data, lines, customer, tenant_id) do
    customer_snapshot =
      Backfill.Addresses.CalculatorInput.customer_snapshot(tenant_id, customer,
        addressable_type: "customer"
      )

    %{
      "customer_id" => form_data["customer_id"],
      "currency" => form_data["currency"],
      "document_date" => form_data["issued_at"],
      "terms" => form_data["terms"],
      "customer" => customer_snapshot,
      "addresses" =>
        Backfill.Addresses.CalculatorInput.addresses(
          tenant_id,
          "customer",
          customer && customer.id
        ),
      "lines" =>
        lines
        |> DocumentFormTotals.normalize_line_taxes(nil)
        |> Enum.map(&DocumentFormTotals.calculation_line/1)
    }
  end

  defp calculation_options do
    [
      entity_type: "Invoice",
      operation: fn socket ->
        if(socket.assigns.live_action == :edit, do: "update", else: "create")
      end,
      previous: nil,
      changes: ["customer_id", "currency", "issued_at", "terms", "lines"]
    ]
  end

  defp calculation_total(
         %{"enrichmentEnabled" => true, "totals" => %{"total" => total}},
         _lines
       )
       when is_binary(total),
       do: Lines.parse_decimal(total)

  defp calculation_total(_calculation, lines), do: LineItemsEditor.calculate_total(lines)

  defp calculation_error_message(calculation) do
    cond do
      calculation["conflicts"] not in [nil, []] ->
        "Resolve calculation conflicts before saving."

      calculation["errors"] not in [nil, []] ->
        calculation["errors"]
        |> List.first()
        |> Map.get("message", "Calculation failed.")

      true ->
        "Calculation failed."
    end
  end

  defp get_term_days(term) do
    case Enum.find(@terms_options, fn {value, _, _} -> value == term end) do
      {_, _, days} -> days
      _ -> 30
    end
  end

  defp invoice_provenance(socket, action, target_document_id \\ nil) do
    command_key = socket.assigns.invoice_command_key

    provenance = [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.InvoiceFormLive.Form:#{action}"
    ]

    if target_document_id,
      do: Keyword.put(provenance, :target_document_id, target_document_id),
      else: provenance
  end

  defp invoice_workflow_error(reason) do
    detail = inspect(reason)

    cond do
      String.contains?(detail, [
        "group_idempotency_conflict",
        "event_idempotency_conflict"
      ]) ->
        "This invoice form was already submitted with different changes. Reload and try again."

      String.contains?(detail, [
        "stale_expected_base",
        "expected_base_content_hash_mismatch",
        "expected_base_reference_invalid"
      ]) ->
        "This invoice changed before your update was accepted. Reload and try again."

      String.contains?(detail, [
        "resource_update_target",
        "resource_head_missing",
        "resource_head_integrity_invalid"
      ]) ->
        "The invoice could not be matched to its current canonical version. Reload and try again."

      String.contains?(detail, [
        "invoice_line_key",
        "invoice_base_line_key"
      ]) ->
        "Invoice line identity is incomplete or conflicting. Reload and try again."

      String.contains?(detail, [
        "invoice_account_id_required",
        "invoice_base_account_id_required"
      ]) ->
        "Select an account for every invoice line that references an account code."

      String.contains?(detail, [
        "authenticated_after_save_hook_unsupported",
        "hook_execution_evidence",
        "hook_modified_target_locator"
      ]) ->
        "Invoice automation prerequisites changed before save. Reload and try again."

      true ->
        "Failed to save invoice. Please review the form and try again."
    end
  end

  defp maybe_link_source_document(socket, target_id, assign_key, source_type, target_type) do
    source_id = socket.assigns[assign_key]

    if source_id do
      tenant_id = socket.assigns.tenant.id

      Backfill.DocumentGraph.create_edge(
        tenant_id,
        {source_id, source_type},
        {target_id, target_type},
        :fulfills,
        source_system: "manual",
        actor: socket.assigns[:actor]
      )
    end
  end
end

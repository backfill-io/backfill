# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceFormLive.Data do
  @moduledoc """
  Data loading functions for InvoiceFormLive.

  All public functions accept a socket and return a socket (no tuple wrapping).
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_navigate: 2]
  import Phoenix.Component, only: [assign: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Contracts.Surface.InvoiceProjectionData
  alias Backfill.Domains.{Document, Finance, Procurement}
  alias Backfill.Provenance.InvoiceLineIdentity
  alias Backfill.Resources.CanonicalUtils
  alias BackfillWeb.Canonical.InvoiceFormLive.Form
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  @max_invoice_draft_bytes 20_000

  # ============================================================================
  # Data Loading
  # ============================================================================

  defdelegate load_items(socket),
    to: BackfillWeb.Live.Canonical.DocumentFormHelpers,
    as: :load_active_items

  def update_selected_customer(socket, customer_id) when customer_id in ["", nil] do
    form_data = Map.put(socket.assigns.form_data, "customer_id", nil)

    socket
    |> assign(:form_data, form_data)
    |> assign(:selected_customer, nil)
  end

  def update_selected_customer(socket, customer_id) do
    customer =
      case Finance.get_canonical_customer(customer_id,
             tenant: socket.assigns.tenant.id,
             actor: socket.assigns.actor,
             load: [:addresses]
           ) do
        {:ok, customer} -> customer
        {:error, _} -> nil
      end

    form_data = Map.put(socket.assigns.form_data, "customer_id", customer_id)

    socket
    |> assign(:form_data, form_data)
    |> assign(:selected_customer, customer)
  end

  # ============================================================================
  # Load Invoice for Edit
  # ============================================================================

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def load_invoice_for_edit(socket, invoice_id) do
    tenant = socket.assigns.tenant

    with {:ok, invoice} <-
           Finance.get_canonical_invoice(invoice_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, latest_version} <-
           Document.get_latest_document_version(invoice.id,
             tenant: tenant.id,
             actor: socket.assigns.actor,
             not_found_error?: false
           ) do
      payload = (latest_version && latest_version.payload) || %{}
      metadata = payload["metadata"] || %{}

      # Get terms from metadata (where we store it) or fall back to default
      terms = metadata["terms"] || payload["terms"] || "net_30"

      form_data = %{
        "document_number" => invoice.document_number || payload["id"],
        "status" => payload["approval_status"] || to_string(invoice.approval_status) || "draft",
        "currency" => payload["currency"] || invoice.currency,
        "source_system" => invoice.source_system || "manual",
        "issued_at" => format_date_for_input(payload["issued_at"] || invoice.document_date),
        "due_at" => invoice_due_date(invoice, payload),
        "terms" => terms,
        "customer_id" => payload["customer_id"] || invoice.customer_id
      }

      # Load selected customer if present
      socket = update_selected_customer(socket, form_data["customer_id"])

      # Load existing attachment if present
      existing_attachment =
        if invoice.attachment_storage_path do
          %{
            filename: invoice.attachment_filename,
            content_type: invoice.attachment_content_type,
            storage_path: invoice.attachment_storage_path
          }
        else
          nil
        end

      # Pre-populate dimensions from payload
      stored_dims = payload["dimensions"] || %{}

      socket
      |> assign(:page_title, if(latest_version, do: "Edit Invoice", else: "View Invoice"))
      |> assign(:invoice, invoice)
      |> assign(:latest_version, latest_version)
      |> assign(:form_data, form_data)
      |> assign(:line_items, edit_lines(latest_version))
      |> assign(:existing_attachment, existing_attachment)
      |> assign(:dimension_class, stored_dims["class"])
      |> assign(:dimension_location, stored_dims["location"])
    else
      {:error, _} ->
        socket
        |> put_flash(:error, "Invoice not found")
        |> push_navigate(to: ~p"/invoices")
    end
  end

  defp edit_lines(nil), do: []

  defp edit_lines(%{payload: payload}) do
    case parse_payload_lines(payload["lines"] || [], preserve_identity?: true) do
      [] -> [initial_line_item(0)]
      lines -> lines
    end
  end

  defp invoice_due_date(invoice, payload) do
    invoice
    |> InvoiceProjectionData.due_at(CanonicalUtils.to_date(payload["due_at"]))
    |> format_date_for_input()
  end

  # ============================================================================
  # Load Invoice for Duplicate
  # ============================================================================

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def load_invoice_for_duplicate(socket, source_invoice_id) do
    tenant = socket.assigns.tenant

    with {:ok, source_invoice} <-
           Finance.get_canonical_invoice(source_invoice_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, latest_version} <-
           Document.get_latest_document_version(source_invoice.id,
             tenant: tenant.id,
             actor: socket.assigns.actor
           ) do
      payload = latest_version.payload || %{}
      metadata = payload["metadata"] || %{}

      # Get terms from source invoice
      terms = metadata["terms"] || payload["terms"] || "net_30"

      # Get customer_id from payload or fall back to invoice resource
      customer_id = payload["customer_id"] || source_invoice.customer_id

      # Copy relevant fields, reset others for new invoice
      form_data = %{
        "document_number" => "",
        "approval_status" => "draft",
        "currency" => payload["currency"] || source_invoice.currency,
        "source_system" => "manual",
        "issued_at" =>
          format_date_for_input(payload["issued_at"] || source_invoice.document_date),
        "due_at" => invoice_due_date(source_invoice, payload),
        "terms" => terms,
        "customer_id" => customer_id
      }

      # Copy line items from source
      lines = parse_payload_lines(payload["lines"] || [])
      lines = if Enum.empty?(lines), do: [initial_line_item(0)], else: lines

      socket
      |> assign(:invoice, nil)
      |> assign(:latest_version, nil)
      |> assign(:form_data, form_data)
      |> assign(:line_items, lines)
      |> assign(:existing_attachment, nil)
      |> assign(:selected_id, nil)
      |> update_selected_customer(customer_id)
    else
      {:error, _} ->
        socket
        |> put_flash(:error, "Source invoice not found")
        |> push_navigate(to: ~p"/invoices")
    end
  end

  # ============================================================================
  # Load Invoice from Quote (Quote → Invoice conversion)
  # ============================================================================

  def load_invoice_from_quote(socket, quote_id) do
    tenant = socket.assigns.tenant

    with {:ok, quote} <-
           Procurement.get_canonical_quote(quote_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
      lines =
        quote.id
        |> DocumentLineItems.load_for_edit(tenant.id,
          dimension_keys: :accounting,
          actor: socket.assigns[:actor],
          empty_line_fun: fn -> initial_line_item(0) end
        )
        |> Enum.map(fn line ->
          line
          |> Map.drop(~w(line_key line_ref source_line_ref))
          |> Map.put("id", Ash.UUID.generate())
        end)

      customer_id =
        if quote.customer_id, do: to_string(quote.customer_id), else: nil

      form_data = %{
        "document_number" => "",
        "approval_status" => "draft",
        "currency" => quote.currency || tenant.functional_currency,
        "source_system" => "manual",
        "issued_at" => Date.to_iso8601(Date.utc_today()),
        "due_at" => "",
        "terms" => "net_30",
        "customer_id" => customer_id
      }

      socket
      |> assign(:invoice, nil)
      |> assign(:latest_version, nil)
      |> assign(:form_data, form_data)
      |> assign(:line_items, lines)
      |> assign(:existing_attachment, nil)
      |> assign(:selected_id, nil)
      |> update_selected_customer(customer_id)
      |> assign(:from_quote_id, quote.id)
    else
      {:error, _} ->
        socket
        |> put_flash(:error, "Quote not found")
        |> push_navigate(to: ~p"/invoices")
    end
  end

  # ============================================================================
  # Load Invoice Draft
  # ============================================================================

  def load_invoice_draft(socket, draft_json) when is_binary(draft_json) do
    tenant = socket.assigns.tenant

    with true <- byte_size(draft_json) <= @max_invoice_draft_bytes,
         {:ok, draft} <- Jason.decode(draft_json),
         true <- is_map(draft) do
      issued_at = format_date_for_input(draft["issued_at"] || draft["document_date"])
      terms = normalize_terms(draft["terms"])

      due_at =
        case format_date_for_input(draft["due_at"]) do
          "" -> Form.calculate_due_date(issued_at, terms)
          value -> value
        end

      form_data =
        Form.initial_form_data(tenant.functional_currency)
        |> Map.merge(%{
          "document_number" => "",
          "status" => "draft",
          "currency" => normalize_currency(draft["currency"]) || tenant.functional_currency,
          "source_system" => normalize_source_system(draft["source_system"]),
          "issued_at" => issued_at,
          "due_at" => due_at,
          "terms" => terms,
          "customer_id" => normalize_customer_id(draft["customer_id"])
        })

      lines = parse_payload_lines(draft["lines"] || [])
      lines = if Enum.empty?(lines), do: [initial_line_item(0)], else: lines

      socket
      |> assign(:invoice, nil)
      |> assign(:latest_version, nil)
      |> assign(:form_data, form_data)
      |> assign(:line_items, lines)
      |> assign(:existing_attachment, nil)
      |> assign(:selected_id, nil)
      |> update_selected_customer(form_data["customer_id"])
    else
      _ ->
        socket
        |> put_flash(:error, "Invoice draft could not be loaded.")
        |> assign(:invoice, nil)
        |> assign(:latest_version, nil)
        |> assign(:form_data, Form.initial_form_data(tenant.functional_currency))
        |> assign(:line_items, [initial_line_item(0)])
        |> assign(:selected_customer, nil)
        |> assign(:selected_id, nil)
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp initial_line_item(index), do: Form.initial_line_item(index)

  defp parse_payload_lines(lines, opts \\ []) when is_list(lines) do
    preserve_identity? = Keyword.get(opts, :preserve_identity?, false)

    lines
    |> Enum.reject(&calculation_line?/1)
    |> Enum.map(&parse_payload_line(&1, preserve_identity?))
  end

  defp parse_payload_line(line, preserve_identity?) do
    %{
      "id" => payload_line_id(line, preserve_identity?),
      "line_ref" => line["line_ref"],
      "item_id" => payload_item_id(line),
      "description" => value_or_default(line["description"], ""),
      "quantity" => string_value(line, "quantity", "1"),
      "rate" => payload_rate(line),
      "amount" => string_value(line, "amount", ""),
      "discount_amount" => string_value(line, "discount_amount", ""),
      "tax_code" => line["tax_code"],
      "taxable_amount" => string_value(line, "taxable_amount", ""),
      "tax_rate" => string_value(line, "tax_rate", ""),
      "tax_amount" => string_value(line, "tax_amount", ""),
      "tax_status" => line["tax_status"],
      "tax_exempt_reason" => line["tax_exempt_reason"],
      "tax_details" => value_or_default(line["tax_details"], []),
      "account_id" => line["account_id"],
      "account_code" => line["account_code"],
      "dimensions" => value_or_default(line["dimensions"], %{})
    }
  end

  defp payload_item_id(line),
    do: line["product_id"] || get_in(line, ["metadata", "item_id"]) || line["item_id"]

  defp payload_rate(line),
    do: to_string(line["unit_amount"] || line["unit_price"] || "")

  defp string_value(line, key, default),
    do: line |> Map.get(key) |> value_or_default(default) |> to_string()

  defp value_or_default(nil, default), do: default
  defp value_or_default(value, _default), do: value

  defp payload_line_id(line, true = _preserve_identity?),
    do:
      InvoiceLineIdentity.stable_key(line["line_key"], line["line_ref"]) ||
        Ash.UUID.generate()

  defp payload_line_id(_line, false = _preserve_identity?), do: Ash.UUID.generate()

  defp format_date_for_input(nil), do: ""
  defp format_date_for_input(%Date{} = date), do: Date.to_iso8601(date)
  defp format_date_for_input(%DateTime{} = dt), do: DateTime.to_date(dt) |> Date.to_iso8601()

  defp format_date_for_input(date_string) when is_binary(date_string) do
    case DateTime.from_iso8601(date_string) do
      {:ok, dt, _} -> DateTime.to_date(dt) |> Date.to_iso8601()
      _ -> date_string
    end
  end

  defp format_date_for_input(_), do: ""

  defp normalize_currency(currency) when is_binary(currency) and currency != "" do
    String.upcase(currency)
  end

  defp normalize_currency(_), do: nil

  defp normalize_source_system(source_system)
       when is_binary(source_system) and source_system != "",
       do: source_system

  defp normalize_source_system(_), do: "manual"

  defp normalize_customer_id(customer_id) when is_binary(customer_id) and customer_id != "",
    do: customer_id

  defp normalize_customer_id(_), do: nil

  defp normalize_terms("Net 15"), do: "net_15"
  defp normalize_terms("Net 30"), do: "net_30"
  defp normalize_terms("Net 60"), do: "net_60"
  defp normalize_terms("Due on Receipt"), do: "due_on_receipt"

  defp normalize_terms(terms)
       when terms in ["due_on_receipt", "net_15", "net_30", "net_60"],
       do: terms

  defp normalize_terms(_), do: "net_30"

  defp calculation_line?(line) do
    get_in(line, ["metadata", "calculation_owned"]) == true
  end
end

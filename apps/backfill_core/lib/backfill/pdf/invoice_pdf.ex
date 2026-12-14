# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.InvoicePDF do
  @moduledoc """
  Generates PDF documents for invoices using Typst.
  """

  alias Backfill.Contracts.Surface.InvoiceProjectionData
  alias Backfill.PDF.Helpers

  @template_dir Path.join(
                  :code.priv_dir(:backfill_core) |> to_string(),
                  "pdf/templates"
                )
  @external_resource Path.join(@template_dir, "invoice.typ")
  @template EEx.compile_string(File.read!(Path.join(@template_dir, "invoice.typ")))

  @doc """
  Generate a PDF for an invoice and return the binary data.
  """
  @spec generate(map(), map() | nil, list()) :: {:ok, binary()} | {:error, term()}
  @spec generate(map(), map() | nil, list(), Date.t() | nil) :: {:ok, binary()} | {:error, term()}
  def generate(invoice, customer, line_items, due_date \\ nil) do
    assigns = build_assigns(invoice, customer, line_items, due_date)
    {markup, _} = Code.eval_quoted(@template, assigns: assigns)
    Helpers.render_to_pdf(markup)
  end

  @doc """
  Generate a PDF and store it in storage, returning the storage path.
  """
  @spec generate_and_store(map(), map() | nil, list(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def generate_and_store(invoice, customer, line_items, tenant_id) do
    with {:ok, pdf_binary} <- generate(invoice, customer, line_items),
         {:ok, %{key: key}} <-
           Backfill.Storage.put_pdf(tenant_id, "invoice", invoice.id, pdf_binary) do
      {:ok, key}
    end
  end

  defp build_assigns(invoice, customer, line_items, due_date) do
    %{
      document_number: escape(invoice.document_number || "INV-#{String.slice(invoice.id, 0, 8)}"),
      document_date: Helpers.format_date(invoice.document_date),
      bill_to: render_bill_to(invoice, customer),
      status: escape(String.capitalize(to_string(invoice.approval_status || :draft))),
      due_date: Helpers.format_date(due_date || InvoiceProjectionData.due_at(invoice, nil)),
      currency: escape(invoice.currency),
      line_items_rows: render_line_items(line_items, invoice.currency),
      subtotal_row: render_subtotal(invoice),
      tax_row: render_tax(invoice),
      discount_row: render_discount(invoice),
      total_amount: Helpers.format_amount(invoice.total_amount, invoice.currency),
      generated_at: Helpers.format_datetime(DateTime.utc_now())
    }
  end

  defp render_bill_to(_invoice, nil), do: "—"

  defp render_bill_to(invoice, customer) do
    billing = invoice_billing_address(invoice)

    lines =
      [
        customer.name,
        customer.company_name,
        billing["line1"],
        [billing["city"], billing["state"], billing["postal_code"]]
        |> Enum.filter(& &1)
        |> Enum.join(", "),
        if(billing["country"] && billing["country"] != "US", do: billing["country"]),
        customer.email
      ]
      |> Enum.filter(&(&1 != nil && &1 != ""))
      |> Enum.map_join("\n    #linebreak()\n    ", &escape/1)

    lines
  end

  defp invoice_billing_address(invoice) do
    case Map.get(invoice, :billing_address) do
      addr when is_map(addr) and map_size(addr) > 0 -> addr
      _ -> %{}
    end
  end

  defp render_line_items([], _currency) do
    """
    table.cell(colspan: 4)[#text(fill: rgb("#6b7280"), size: 9pt)[No line items]],
    """
  end

  defp render_line_items(line_items, currency) do
    line_items
    |> Enum.map_join("\n  ", fn line ->
      description = line["description"] || "—"

      quantity =
        (line["quantity"] || "1")
        |> to_string()
        |> Decimal.new()
        |> Decimal.to_string(:normal)

      unit_amount = line["unit_amount"]
      amount = line["amount"]

      rate_str =
        if unit_amount,
          do: Helpers.format_amount(Decimal.new("#{unit_amount}"), currency),
          else: "—"

      amount_str =
        if amount,
          do: Helpers.format_amount(Decimal.new("#{amount}"), currency),
          else: "—"

      """
      table.cell(stroke: (bottom: 0.5pt + rgb("#f3f4f6")))[#{escape(description)}],
        table.cell(stroke: (bottom: 0.5pt + rgb("#f3f4f6")), align: right)[#{quantity}],
        table.cell(stroke: (bottom: 0.5pt + rgb("#f3f4f6")), align: right)[#text(font: ("IBM Plex Mono", "Courier New"))[#{rate_str}]],
        table.cell(stroke: (bottom: 0.5pt + rgb("#f3f4f6")), align: right)[#text(font: ("IBM Plex Mono", "Courier New"))[#{amount_str}]],
      """
    end)
  end

  defp render_subtotal(%{subtotal: subtotal, currency: currency}) when not is_nil(subtotal) do
    """
    #grid(
          columns: (1fr, auto),
          [#text(fill: rgb("#6b7280"))[Subtotal]],
          [#text(font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(subtotal, currency)}]],
        )
        #v(4pt)
    """
  end

  defp render_subtotal(_), do: ""

  defp render_tax(%{tax_amount: tax, currency: currency}) when not is_nil(tax) do
    """
    #grid(
          columns: (1fr, auto),
          [#text(fill: rgb("#6b7280"))[Tax]],
          [#text(font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(tax, currency)}]],
        )
        #v(4pt)
    """
  end

  defp render_tax(_), do: ""

  defp render_discount(%{discount_amount: discount, currency: currency})
       when not is_nil(discount) do
    """
    #grid(
          columns: (1fr, auto),
          [#text(fill: rgb("#6b7280"))[Discount]],
          [#text(font: ("IBM Plex Mono", "Courier New"))[-#{Helpers.format_amount(discount, currency)}]],
        )
        #v(4pt)
    """
  end

  defp render_discount(_), do: ""

  defdelegate escape(text), to: Helpers
end

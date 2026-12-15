# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.OrderDetailsForm do
  @moduledoc "Header fields for quotes and purchase orders."
  use BackfillWeb, :html

  alias Backfill.Resources.Finance.{PurchaseOrder, Quote}
  alias BackfillWeb.Components.SalesDocumentForm
  alias BackfillWeb.Live.Canonical.DocumentEditor

  def defaults(kind, currency) do
    today = Date.utc_today()

    {party_key, due_key} =
      case kind do
        :quote -> {"customer_id", "expires_at"}
        :purchase_order -> {"vendor_id", "expected_date"}
      end

    %{
      "document_number" => "",
      "description" => "",
      "currency" => currency,
      "issued_at" => Date.to_iso8601(today),
      party_key => "",
      due_key => Date.to_iso8601(Date.add(today, 30))
    }
  end

  def fields(record) do
    party_dates =
      case record do
        %Quote{} ->
          %{"customer_id" => record.customer_id, "expires_at" => date_input(record.expires_at)}

        %PurchaseOrder{} ->
          %{"vendor_id" => record.vendor_id, "expected_date" => date_input(record.expected_date)}
      end

    Map.merge(party_dates, %{
      "document_number" => record.document_number,
      "currency" => record.currency,
      "description" => record.description,
      "issued_at" => date_input(record.issued_at)
    })
  end

  def prefill_duplicate(socket, record, lines) do
    copied = Map.take(fields(record), ~w(customer_id vendor_id currency description))
    DocumentEditor.prefill(socket, copied, lines)
  end

  defp date_input(nil), do: ""
  defp date_input(date), do: Calendar.strftime(date, "%Y-%m-%d")

  attr(:form, :any, required: true)

  attr(:kind, :atom, required: true, values: [:quote, :purchase_order])

  def details(assigns) do
    {prefix, title, date_label, date_field, number, notes} =
      case assigns.kind do
        :quote ->
          {"quote", "Quote", "Expiration Date", :expires_at, "Q-001", "Quote"}

        :purchase_order ->
          {"po", "PO", "Expected Date", :expected_date, "PO-001", "Purchase order"}
      end

    assigns =
      assign(assigns,
        prefix: prefix,
        title: title,
        date_label: date_label,
        date_field: date_field,
        number: number,
        notes: notes
      )

    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-4">{@title} Details</h3>
      <div class="grid grid-cols-2 gap-4">
        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Document Number
          </label>
          <input
            type="text"
            name={"#{@prefix}[document_number]"}
            value={@form[:document_number].value}
            placeholder={"e.g., #{@number}"}
            class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
          />
        </div>

        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Issue Date <span class="text-error">*</span>
          </label>
          <input
            type="date"
            name={"#{@prefix}[issued_at]"}
            value={@form[:issued_at].value}
            required
            class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
          />
        </div>

        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            {@date_label}
          </label>
          <input
            type="date"
            name={"#{@prefix}[#{@date_field}]"}
            value={@form[@date_field].value}
            class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
          />
        </div>

        <SalesDocumentForm.currency name={"#{@prefix}[currency]"} value={@form[:currency].value} />

        <div class="col-span-2">
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Description / Notes
          </label>
          <textarea
            name={"#{@prefix}[description]"}
            value={@form[:description].value}
            rows="2"
            placeholder={"#{@notes} notes or memo..."}
            class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
          >{@form[:description].value}</textarea>
        </div>
      </div>
    </div>
    """
  end
end

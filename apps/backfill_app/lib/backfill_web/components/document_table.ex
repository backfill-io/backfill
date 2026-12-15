# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.DocumentTable do
  @moduledoc "Standard columns shared by purchasing and sales documents."
  use Phoenix.Component

  import BackfillWeb.Components.StatusBadge
  alias Backfill.Documents.RecordDisplay
  alias Backfill.Resources.Finance.{CreditMemo, VendorBill, VendorCredit}
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.Formatting

  attr(:document, :map, required: true)
  attr(:column, :string, required: true)

  def cell(assigns) do
    ~H"""
    <%= case @column do %>
      <% "document_number" -> %>
        <span class="font-medium">{number(@document)}</span>
      <% "total_amount" -> %>
        <span class="tabular-nums">{Formatting.format_currency(@document.total_amount, @document.currency)}</span>
      <% "currency" -> %>
        <span>{@document.currency}</span>
      <% "approval_status" -> %>
        <.status_badge status={@document.approval_status} />
      <% "source_system" -> %>
        <span class="text-base-content/70">{Formatting.format_source(@document.source_system)}</span>
      <% "inserted_at" -> %>
        <span class="text-xs text-base-content/60">{Formatting.format_datetime(@document.inserted_at)}</span>
      <% _ -> %>
        <span>-</span>
    <% end %>
    """
  end

  defp number(%VendorBill{} = bill), do: DocumentReference.label(bill, :vendor_bill)
  defp number(%VendorCredit{} = credit), do: DocumentReference.label(credit, :vendor_credit)
  defp number(%CreditMemo{} = memo), do: DocumentReference.label(memo, :credit_memo)
  defp number(record), do: RecordDisplay.label(record)

  attr(:lines, :list, required: true)
  attr(:currency, :string, required: true)
  slot(:product)

  def line_items(assigns) do
    ~H"""
    <div :if={@lines != []} class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-4">Line Items</h3>
      <div class="detail-line-items">
        <table class="w-full text-sm">
          <thead>
            <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
              <th :if={@product != []} class="text-left pb-2">Product/Service</th>
              <th class="text-left pb-2">Description</th>
              <th class="text-right pb-2">Qty</th>
              <th class="text-right pb-2">Rate</th>
              <th class="text-right pb-2">Amount</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-neutral/50">
            <tr :for={line <- @lines}>
              <td :if={@product != []} class="py-2" data-label="Product/Service">
                {render_slot(@product, line)}
              </td>
              <td class="py-2" data-label="Description">{line["description"] || "-"}</td>
              <td class="py-2 text-right" data-label="Qty">{line["quantity"] || "1"}</td>
              <td class="py-2 text-right" data-label="Rate">{line_currency(line["unit_amount"], @currency)}</td>
              <td class="py-2 text-right font-medium" data-label="Amount">{line_currency(line["amount"], @currency)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp line_currency(nil, _currency), do: "-"

  defp line_currency(amount, currency),
    do: Formatting.format_currency(Decimal.new(to_string(amount)), currency)

  attr(:title, :string, required: true)
  attr(:count, :integer, required: true)
  attr(:view_all_path, :string, required: true)
  attr(:empty_message, :string, required: true)
  attr(:records, :list, required: true)
  slot(:header, required: true)
  slot(:row, required: true)

  def transaction_section(assigns) do
    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50 flex items-center justify-between">
        <h3 class="text-sm font-medium text-base-content">
          {@title}
          <span class="ml-1.5 text-base-content/50">({@count})</span>
        </h3>
        <.link navigate={@view_all_path} class="text-xs text-primary hover:underline">
          View all &rarr;
        </.link>
      </div>
      <%= if Enum.empty?(@records) do %>
        <div class="px-4 py-6 text-center text-sm text-base-content/50">
          {@empty_message}
        </div>
      <% else %>
        <table class="w-full">
          <thead class="bg-base-200/30">
            <tr>{render_slot(@header)}</tr>
          </thead>
          <tbody class="divide-y divide-neutral">
            <%= for record <- @records do %>
              <tr class="hover:bg-base-200/20">{render_slot(@row, record)}</tr>
            <% end %>
          </tbody>
        </table>
      <% end %>
    </div>
    """
  end
end

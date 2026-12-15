# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.RelatedTab do
  @moduledoc """
  Shared component for displaying related documents via DocumentEdge.

  Shows documents linked to the current document through edges
  (e.g., payments linked to invoices) as compact linked rows.

  ## Usage

      <RelatedTab.render
        related={@related_documents}
        document_id={@invoice.id}
        document_type="invoice"
      />
  """
  use Phoenix.Component

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router,
    statics: BackfillWeb.static_paths()

  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.Formatting

  @doc """
  Renders related documents with enriched row summaries.
  """
  attr(:related, :list, required: true, doc: "List of DocumentEdge structs (optionally enriched)")
  attr(:document_id, :string, required: true, doc: "Current document ID")
  attr(:document_type, :string, required: true, doc: "Current document type (e.g., 'invoice')")

  def render(assigns) do
    related =
      assigns.related
      |> Enum.map(&display_edge/1)
      |> Enum.reject(&withdrawn_settlement?/1)

    assigns =
      assigns
      |> assign(:related, related)
      |> assign(:count_label, count_label(related))

    ~H"""
    <%= if @related != [] do %>
      <div class="mt-6 bg-base-200/30 rounded-lg border border-neutral overflow-hidden">
        <div class="px-4 py-3 border-b border-neutral bg-base-200/40 flex items-center justify-between gap-3">
          <h3 class="text-sm font-medium text-base-content">Related</h3>
          <span class="text-xs text-base-content/50">
            {@count_label}
          </span>
        </div>
        <div class="divide-y divide-neutral">
          <%= for edge <- @related do %>
            <.edge_row
              edge={edge}
              document_id={@document_id}
              document_type={@document_type}
            />
          <% end %>
        </div>
      </div>
    <% end %>
    """
  end

  defp edge_row(assigns) do
    # Determine which side of the edge to display
    {doc_type, doc_id, relationship} =
      if assigns.edge.source_document_id == assigns.document_id do
        {assigns.edge.target_document_type, assigns.edge.target_document_id,
         assigns.edge.edge_type}
      else
        {assigns.edge.source_document_type, assigns.edge.source_document_id,
         reverse_label(assigns.edge.edge_type)}
      end

    summary = Map.get(assigns.edge, :summary, %{})
    {amount, total} = amounts(assigns.edge, doc_type, summary)

    assigns =
      assigns
      |> assign(:relationship, relationship_label(relationship, assigns.document_type))
      |> assign(:summary, summary)
      |> assign(:primary_label, primary_label(doc_type, summary))
      |> assign(:metadata, metadata_for(doc_type, summary))
      |> assign(:amount, amount)
      |> assign(:total, total)
      |> assign(:link_path, doc_link_path(doc_type, doc_id, summary))

    ~H"""
    <.link
      navigate={@link_path}
      class="group grid grid-cols-[minmax(0,1fr)_auto] gap-4 px-4 py-3 hover:bg-base-200/70 transition-colors"
    >
      <div class="min-w-0">
        <div class="text-xs text-base-content/60">{@relationship}</div>
        <div class="mt-1 text-sm font-medium text-primary truncate group-hover:underline">
          {@primary_label}
        </div>
        <%= if @metadata != [] do %>
          <div class="mt-1 flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-base-content/55">
            <%= for {item, index} <- Enum.with_index(@metadata) do %>
              <span :if={index > 0} class="text-base-content/30">•</span>
              <span class="truncate max-w-[18rem]">{item}</span>
            <% end %>
          </div>
        <% end %>
      </div>
      <div class="flex flex-col items-end gap-1 text-right">
        <%= if @amount do %>
          <span class="text-sm font-semibold text-base-content whitespace-nowrap">
            {@amount}
          </span>
        <% end %>
        <span :if={@total} class="text-xs text-base-content/60">{@total} total</span>
        <%= if @summary[:status] do %>
          <.status_badge status={@summary[:status]} />
        <% end %>
      </div>
    </.link>
    """
  end

  defp count_label([_one]), do: "1 record"
  defp count_label(related), do: "#{length(related)} records"

  # Older vendor credits recorded applications as refunds.
  defp display_edge(
         %{
           edge_type: :refunds,
           source_document_type: "vendor_credit",
           target_document_type: "vendor_bill"
         } = edge
       ),
       do: %{edge | edge_type: :settles}

  defp display_edge(edge), do: edge

  defp withdrawn_settlement?(%{edge_type: edge_type, metadata: metadata}) do
    to_string(edge_type) == "settles" and
      get_in(metadata || %{}, ["application_status"]) == "withdrawn"
  end

  defp withdrawn_settlement?(_edge), do: false

  defp primary_label(type, summary) do
    [humanize_doc_type(type), DocumentReference.reference(summary)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # The edge records this allocation. The other document may cover additional balances.
  defp amounts(edge, type, summary) do
    currency = summary[:currency]
    amount = amount_for(type, summary)
    total = amount && Formatting.format_currency(amount, currency)

    with %{edge_type: kind, metadata: %{"amount" => allocation}}
         when kind in [:settles, "settles"] <- edge,
         {:ok, applied} <- Decimal.cast(allocation),
         true <- Decimal.positive?(applied),
         {:ok, full} <- Decimal.cast(amount) do
      {"#{Formatting.format_currency(applied, currency)} applied",
       unless(Decimal.eq?(applied, full), do: total)}
    else
      _ -> {total, nil}
    end
  end

  defp amount_for("payment", summary), do: summary[:amount]
  defp amount_for("expense", summary), do: summary[:amount]
  defp amount_for("bill_payment", summary), do: summary[:amount]
  defp amount_for("bank_transaction", summary), do: summary[:amount]
  defp amount_for(_doc_type, summary), do: summary[:total_amount]

  defp metadata_for("invoice", summary),
    do: present_metadata([format_date(summary[:document_date]), summary[:customer_name]])

  defp metadata_for("payment", summary),
    do: present_metadata([format_date(summary[:occurred_at]), payment_method(summary)])

  defp metadata_for("expense", summary),
    do: present_metadata([format_date(summary[:expense_date]), summary[:vendor_name]])

  defp metadata_for("sales_receipt", summary),
    do: present_metadata([format_date(summary[:receipt_date]), summary[:customer_name]])

  defp metadata_for("refund_receipt", summary),
    do: present_metadata([format_date(summary[:refund_date])])

  defp metadata_for("vendor_bill", summary),
    do: present_metadata([format_date(summary[:bill_date])])

  defp metadata_for("bill_payment", summary),
    do: present_metadata([format_date(summary[:payment_date]), payment_method(summary)])

  defp metadata_for("bank_transaction", summary),
    do:
      present_metadata([
        format_date(summary[:document_date]),
        summary[:merchant_name] || summary[:description]
      ])

  defp metadata_for("quote", summary),
    do: present_metadata([format_date(summary[:issued_at]), summary[:customer_name]])

  defp metadata_for("credit_memo", summary),
    do: present_metadata([format_date(summary[:issued_at])])

  defp metadata_for("vendor_credit", summary),
    do: present_metadata([format_date(summary[:credit_date]), summary[:vendor_name]])

  defp metadata_for("purchase_order", summary),
    do: present_metadata([format_date(summary[:issued_at]), summary[:vendor_name]])

  defp metadata_for(_doc_type, _summary), do: []

  defp present_metadata(items), do: Enum.reject(items, &(&1 in [nil, ""]))

  defp payment_method(%{payment_method: method}) when is_binary(method) do
    if String.trim(method) != "", do: "via #{Formatting.format_payment_method(method)}"
  end

  defp payment_method(_summary), do: nil

  @settlement_labels %{
    "payment" => "Payment applied to",
    "bill_payment" => "Payment applied to",
    "credit_memo" => "Credit applied to",
    "vendor_credit" => "Credit applied to",
    "invoice" => "Applied to this invoice",
    "vendor_bill" => "Applied to this bill"
  }

  defp relationship_label(kind, type)
       when kind in [:settles, "settles", "settled by"] and is_map_key(@settlement_labels, type),
       do: @settlement_labels[type]

  defp relationship_label(relationship, _type) do
    relationship
    |> to_string()
    |> String.replace("_", " ")
  end

  defp status_badge(assigns) do
    status_str = to_string(assigns.status)
    {bg, text} = status_colors(status_str)

    assigns =
      assigns
      |> assign(:bg, bg)
      |> assign(:text, text)
      |> assign(:label, status_str |> String.replace("_", " ") |> String.capitalize())

    ~H"""
    <span class={["px-2 py-0.5 text-xs font-medium rounded-full", @bg, @text]}>
      {@label}
    </span>
    """
  end

  defp status_colors("posted"), do: {"bg-success/20", "text-success"}
  defp status_colors("paid"), do: {"bg-success/20", "text-success"}
  defp status_colors("succeeded"), do: {"bg-success/20", "text-success"}
  defp status_colors("completed"), do: {"bg-success/20", "text-success"}
  defp status_colors("active"), do: {"bg-success/20", "text-success"}
  defp status_colors("approved"), do: {"bg-success/20", "text-success"}
  defp status_colors("open"), do: {"bg-info/20", "text-info"}
  defp status_colors("partially_paid"), do: {"bg-info/20", "text-info"}
  defp status_colors("draft"), do: {"bg-base-300", "text-base-content/70"}
  defp status_colors("pending"), do: {"bg-warning/20", "text-warning"}
  defp status_colors("pending_approval"), do: {"bg-warning/20", "text-warning"}
  defp status_colors("unpaid"), do: {"bg-warning/20", "text-warning"}
  defp status_colors("void"), do: {"bg-error/20", "text-error"}
  defp status_colors("voided"), do: {"bg-error/20", "text-error"}
  defp status_colors("failed"), do: {"bg-error/20", "text-error"}
  defp status_colors("rejected"), do: {"bg-error/20", "text-error"}
  defp status_colors("uncollectible"), do: {"bg-error/20", "text-error"}
  defp status_colors(_), do: {"bg-base-300", "text-base-content/70"}

  # Generate link paths for supported document types
  defp doc_link_path("payment", doc_id, _summary), do: ~p"/payments/#{doc_id}"
  defp doc_link_path("sales_receipt", doc_id, _summary), do: ~p"/sales-receipts/#{doc_id}"
  defp doc_link_path("refund_receipt", doc_id, _summary), do: ~p"/refund-receipts/#{doc_id}"
  defp doc_link_path("invoice", doc_id, _summary), do: ~p"/invoices/#{doc_id}"
  defp doc_link_path("expense", doc_id, _summary), do: ~p"/expenses/#{doc_id}"
  defp doc_link_path("vendor_bill", doc_id, _summary), do: ~p"/vendor-bills/#{doc_id}"
  defp doc_link_path("bill_payment", doc_id, _summary), do: ~p"/bill-payments/#{doc_id}"
  defp doc_link_path("quote", doc_id, _summary), do: ~p"/quotes/#{doc_id}"
  defp doc_link_path("purchase_order", doc_id, _summary), do: ~p"/purchase-orders/#{doc_id}"
  defp doc_link_path("credit_memo", doc_id, _summary), do: ~p"/credit-memos/#{doc_id}"
  defp doc_link_path("vendor_credit", doc_id, _summary), do: ~p"/vendor-credits/#{doc_id}"

  defp doc_link_path("bank_transaction", doc_id, summary) do
    case summary[:bank_account_id] do
      nil -> ~p"/banking"
      account_id -> ~p"/banking/#{account_id}/transactions/#{doc_id}"
    end
  end

  defp doc_link_path(_, doc_id, _summary), do: "##{doc_id}"

  defp humanize_doc_type("payment"), do: "Payment"
  defp humanize_doc_type("sales_receipt"), do: "Sales Receipt"
  defp humanize_doc_type("refund_receipt"), do: "Refund Receipt"
  defp humanize_doc_type("invoice"), do: "Invoice"
  defp humanize_doc_type("expense"), do: "Expense"
  defp humanize_doc_type("vendor_bill"), do: "Vendor Bill"
  defp humanize_doc_type("bill_payment"), do: "Bill Payment"
  defp humanize_doc_type("credit_memo"), do: "Credit Memo"
  defp humanize_doc_type("vendor_credit"), do: "Vendor Credit"
  defp humanize_doc_type("bank_transaction"), do: "Bank Transaction"
  defp humanize_doc_type("quote"), do: "Quote"
  defp humanize_doc_type("purchase_order"), do: "Purchase Order"
  defp humanize_doc_type(type), do: Phoenix.Naming.humanize(type)

  defp reverse_label(edge_type) when is_binary(edge_type) do
    reverse_label(String.to_existing_atom(edge_type))
  rescue
    ArgumentError -> "#{edge_type} (reverse)"
  end

  defp reverse_label(:settles), do: "settled by"
  defp reverse_label(:fulfills), do: "fulfilled by"
  defp reverse_label(:causes), do: "caused by"
  defp reverse_label(:refunds), do: "refunded by"
  defp reverse_label(:matches), do: "matched by"
  defp reverse_label(:relates_to), do: "related to"
  defp reverse_label(:transfers_to), do: "transferred from"
  defp reverse_label(:disputes), do: "disputed by"
  defp reverse_label(other), do: "#{other}"

  defp format_date(nil), do: nil
  defp format_date(%Date{} = date), do: Calendar.strftime(date, "%b %d, %Y")
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(date) when is_binary(date), do: date
  defp format_date(_), do: nil
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.RelatedDocuments do
  @moduledoc """
  Enriches both ends of a document's edges with authorized overview fields.
  Each supported type takes one batched read, plus invoice customer names.
  """

  alias Backfill.Documents.RecordDisplay
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Procurement
  alias Backfill.Resources.Finance.Customer

  @sources %{
    "invoice" =>
      {&Finance.list_canonical_invoices/1,
       ~w(document_number total_amount currency approval_status document_date customer_id)a},
    "payment" =>
      {&Finance.list_canonical_payments/1,
       ~w(metadata amount currency status occurred_at payment_method)a},
    "expense" =>
      {&Finance.list_expenses/1,
       ~w(expense_number amount currency approval_status expense_date vendor_name)a},
    "vendor_bill" =>
      {&Procurement.list_canonical_vendor_bills/1,
       ~w(document_number total_amount currency approval_status bill_date)a},
    "bill_payment" =>
      {&Procurement.list_canonical_bill_payments/1,
       ~w(payment_number amount currency status payment_date payment_method)a},
    "bank_transaction" =>
      {&Banking.list_bank_transactions/1,
       ~w(reference_number check_number amount currency status posted_at description merchant_name bank_account_id)a},
    "quote" =>
      {&Procurement.list_canonical_quotes/1,
       ~w(document_number total_amount currency approval_status issued_at customer_name)a},
    "purchase_order" =>
      {&Procurement.list_canonical_purchase_orders/1,
       ~w(document_number total_amount currency approval_status issued_at vendor_name)a},
    "vendor_credit" =>
      {&Procurement.list_canonical_vendor_credits/1,
       ~w(document_number total_amount currency approval_status credit_date vendor_name)a},
    "credit_memo" =>
      {&Procurement.list_canonical_credit_memos/1,
       ~w(document_number total_amount currency approval_status issued_at)a},
    "sales_receipt" =>
      {&Finance.list_sales_receipts/1,
       ~w(document_number receipt_number total_amount amount currency approval_status receipt_date customer_name)a},
    "refund_receipt" =>
      {&Procurement.list_canonical_refund_receipts/1,
       ~w(document_number total_amount currency status refund_date reason)a}
  }

  def load_summaries(edges, document_id, scope) do
    summaries =
      edges
      |> Enum.map(&other_end(&1, document_id))
      |> Enum.uniq()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.flat_map(fn {type, ids} -> summaries_for_type(type, ids, scope) end)
      |> Map.new()

    Enum.map(edges, fn edge ->
      Map.put(edge, :summary, Map.get(summaries, other_end(edge, document_id), %{}))
    end)
  end

  defp other_end(%{source_document_id: id} = edge, id),
    do: {edge.target_document_type, edge.target_document_id}

  defp other_end(edge, _id), do: {edge.source_document_type, edge.source_document_id}

  defp summaries_for_type(type, ids, scope) do
    with {:ok, {read, overview}} <- Map.fetch(@sources, type),
         fields = [:source_id | overview],
         query = [filter: [id: [in: ids]], select: fields],
         {:ok, rows} <- read.([query: query] ++ loads(type) ++ scope) do
      Enum.map(rows, fn row ->
        {{type, row.id}, summary(type, row, Map.take(row, fields))}
      end)
    else
      # Preserve the link for unknown types or a restricted linked resource.
      _ -> []
    end
  end

  defp loads("invoice"), do: [load: [customer: Ash.Query.select(Customer, [:name])]]
  defp loads(_type), do: []

  defp summary("invoice", row, fields) do
    fields
    |> Map.delete(:customer_id)
    |> Map.put(:customer_name, row.customer && row.customer.name)
    |> with_status()
  end

  defp summary("sales_receipt", row, fields) do
    fields
    |> Map.drop([:receipt_number, :amount])
    |> Map.put(:document_number, RecordDisplay.number(row))
    |> Map.put(:total_amount, row.total_amount || row.amount)
    |> with_status()
  end

  defp summary("payment", row, fields) do
    fields
    |> Map.delete(:metadata)
    |> Map.put(:reference_number, RecordDisplay.number(row))
  end

  defp summary("bank_transaction", row, fields) do
    fields
    |> Map.drop([:reference_number, :check_number, :posted_at])
    |> Map.put(:document_number, RecordDisplay.number(row))
    |> Map.put(:document_date, DateTime.to_date(row.posted_at))
  end

  defp summary(_type, _row, fields), do: with_status(fields)

  defp with_status(%{approval_status: status} = fields),
    do: fields |> Map.delete(:approval_status) |> Map.put(:status, status)

  defp with_status(fields), do: fields
end

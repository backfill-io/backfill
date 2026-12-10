# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.RelatedDocuments do
  @moduledoc """
  Helper module for loading and enriching related document information.

  Takes DocumentEdge records and batch-loads summary information for the
  related documents to display in the Overview related-documents section.

  ## Usage

      edges = Document.get_edges_for_document(invoice_id, tenant: tenant_id)
      enriched = RelatedDocuments.load_summaries(edges, document_id, tenant_id)
  """

  alias Backfill.Domains.Document

  require Ash.Query

  alias Ash.Query

  def has_fulfilling_edge?(edges), do: Enum.any?(edges, &(to_string(&1.edge_type) == "fulfills"))

  @doc """
  Loads related documents for a given document, enriched with summaries.
  """
  def load_related_documents(document_id, tenant_id, opts \\ []) do
    case Document.get_edges_for_document(document_id, Keyword.put(opts, :tenant, tenant_id)) do
      {:ok, edges} -> load_summaries(edges, document_id, tenant_id, opts)
      _ -> []
    end
  end

  @doc """
  Enriches document edges with summary information for the related documents.

  Returns the edges with a `:summary` field attached containing document-specific
  details like number, amount, status, and date.
  """
  def load_summaries(edges, current_document_id, tenant_id, opts \\ [])

  def load_summaries(edges, current_document_id, tenant_id, opts) when is_list(edges) do
    # Group edges by document type for batch loading
    edges_by_type =
      edges
      |> Enum.map(fn edge ->
        if edge.source_document_id == current_document_id do
          {edge.target_document_type, edge.target_document_id, edge}
        else
          {edge.source_document_type, edge.source_document_id, edge}
        end
      end)
      |> Enum.group_by(fn {type, _id, _edge} -> type end)

    # Batch load summaries for each document type
    summaries_by_id =
      edges_by_type
      |> Enum.flat_map(fn {doc_type, items} ->
        doc_ids = Enum.map(items, fn {_type, id, _edge} -> id end)
        load_summaries_for_type(doc_type, doc_ids, Keyword.put(opts, :tenant, tenant_id))
      end)
      |> Map.new()

    # Attach summaries to edges
    Enum.map(edges, fn edge ->
      related_id =
        if edge.source_document_id == current_document_id do
          edge.target_document_id
        else
          edge.source_document_id
        end

      summary = Map.get(summaries_by_id, related_id, %{})
      Map.put(edge, :summary, summary)
    end)
  end

  def load_summaries(edges, _current_document_id, _tenant_id, _opts), do: edges

  defp load_summaries_for_type("invoice", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.Invoice
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, invoices} ->
        Enum.map(invoices, fn inv ->
          {inv.id,
           %{
             document_number: inv.document_number,
             total_amount: inv.total_amount,
             currency: inv.currency,
             status: inv.approval_status,
             document_date: inv.document_date,
             customer_name: get_customer_name(inv)
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("payment", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.Payment
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, payments} ->
        Enum.map(payments, fn pmt ->
          {pmt.id,
           %{
             source_id: pmt.source_id,
             amount: pmt.amount,
             currency: pmt.currency,
             status: pmt.status,
             occurred_at: pmt.occurred_at,
             payment_method: pmt.payment_method
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("expense", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.Expense
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, expenses} ->
        Enum.map(expenses, fn exp ->
          {exp.id,
           %{
             expense_number: exp.expense_number,
             amount: exp.amount,
             currency: exp.currency,
             status: exp.approval_status,
             expense_date: exp.expense_date
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("vendor_bill", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.VendorBill
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, bills} ->
        Enum.map(bills, fn bill ->
          {bill.id,
           %{
             document_number: bill.document_number,
             total_amount: bill.total_amount,
             currency: bill.currency,
             status: bill.approval_status,
             bill_date: bill.bill_date
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("bill_payment", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.BillPayment
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, payments} ->
        Enum.map(payments, fn pmt ->
          {pmt.id,
           %{
             amount: pmt.amount,
             currency: pmt.currency,
             status: pmt.status,
             payment_date: pmt.payment_date,
             payment_method: pmt.payment_method
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("bank_transaction", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.BankTransaction
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, transactions} ->
        Enum.map(transactions, fn txn ->
          {txn.id,
           %{
             document_number: txn.reference_number,
             amount: txn.amount,
             currency: txn.currency,
             status: txn.status,
             document_date: DateTime.to_date(txn.posted_at),
             description: txn.description,
             merchant_name: txn.merchant_name,
             bank_account_id: txn.bank_account_id
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("quote", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.Quote
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, quotes} ->
        Enum.map(quotes, fn q ->
          {q.id,
           %{
             document_number: q.document_number,
             total_amount: q.total_amount,
             currency: q.currency,
             status: q.approval_status,
             issued_at: q.issued_at,
             customer_name: q.customer_name
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("purchase_order", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.PurchaseOrder
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, pos} ->
        Enum.map(pos, fn po ->
          {po.id,
           %{
             document_number: po.document_number,
             total_amount: po.total_amount,
             currency: po.currency,
             status: po.approval_status,
             issued_at: po.issued_at,
             vendor_name: po.vendor_name
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("vendor_credit", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.VendorCredit
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, credits} ->
        Enum.map(credits, fn vc ->
          {vc.id,
           %{
             document_number: vc.document_number,
             total_amount: vc.total_amount,
             currency: vc.currency,
             status: vc.approval_status,
             credit_date: vc.credit_date,
             vendor_name: vc.vendor_name
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("credit_memo", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.CreditMemo
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, memos} ->
        Enum.map(memos, fn cm ->
          {cm.id,
           %{
             document_number: cm.document_number,
             total_amount: cm.total_amount,
             currency: cm.currency,
             status: cm.approval_status,
             issued_at: cm.issued_at
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("sales_receipt", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.SalesReceipt
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, receipts} ->
        Enum.map(receipts, fn sr ->
          {sr.id,
           %{
             document_number: sr.receipt_number,
             total_amount: sr.total_amount || sr.amount,
             currency: sr.currency,
             status: sr.approval_status,
             receipt_date: sr.receipt_date,
             customer_name: sr.customer_name
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type("refund_receipt", doc_ids, opts) do
    query =
      Backfill.Resources.Finance.RefundReceipt
      |> Query.filter(id in ^doc_ids)

    case Ash.read(query, opts) do
      {:ok, receipts} ->
        Enum.map(receipts, fn rr ->
          {rr.id,
           %{
             document_number: rr.document_number,
             total_amount: rr.total_amount,
             currency: rr.currency,
             status: rr.status,
             refund_date: rr.refund_date,
             reason: rr.reason
           }}
        end)

      _ ->
        []
    end
  end

  defp load_summaries_for_type(_doc_type, _doc_ids, _opts), do: []

  defp get_customer_name(%{customer: %{name: name}}) when is_binary(name), do: name
  defp get_customer_name(_), do: nil
end

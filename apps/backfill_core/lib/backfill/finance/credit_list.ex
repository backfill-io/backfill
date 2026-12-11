# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.CreditList do
  @moduledoc "Actor-scoped queries for credit memo and vendor credit lists and exports."

  alias Ash.Query
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Domains.{Document, Finance, Ledger, Procurement}
  alias Backfill.Resources.CanonicalUtils

  alias Backfill.Resources.Finance.{
    CreditMemo,
    Invoice,
    VendorBill,
    VendorCredit
  }

  require Query

  @credit_sort_fields %{
    "document_number" => :document_number,
    "total_amount" => :total_amount,
    "status" => :application_status,
    "source_system" => :source_system,
    "inserted_at" => :inserted_at
  }

  def credit_memos(tenant_id, actor, filters, sort) do
    CreditMemo
    |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
    |> filter_common(filters)
    |> ListFilters.equal(:customer_id, filters[:customer_id])
    |> ListFilters.filter_datetime_range(:issued_at, filters[:date_from], filters[:date_to])
    |> ListPage.sort(sort, @credit_sort_fields, :issued_at)
  end

  def vendor_credits(tenant_id, actor, filters, sort) do
    VendorCredit
    |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
    |> filter_common(filters)
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListFilters.filter_date_range(:document_date, filters[:date_from], filters[:date_to])
    |> ListPage.sort(sort, @credit_sort_fields, :credit_date)
  end

  def fetch(:customer, id, opts), do: Procurement.get_canonical_credit_memo(id, opts)
  def fetch(:vendor, id, opts), do: Procurement.get_canonical_vendor_credit(id, opts)

  def party(%CreditMemo{customer_id: id}, opts),
    do: party(id, opts, &Finance.get_canonical_customer/2)

  def party(%VendorCredit{vendor_id: id}, opts),
    do: party(id, opts, &Ledger.get_canonical_vendor/2)

  def applications(credit, opts) do
    edges = Document.get_edges_from_document!(credit.id, Keyword.put(opts, :authorize?, true))
    applications_from_edges(credit, edges)
  end

  @doc "Reuse a detail's authorized edges, ignoring incoming links and withdrawn settlements."
  def applications_from_edges(%CreditMemo{id: id}, edges) do
    for %{source_document_id: ^id, edge_type: :settles} = edge <- edges,
        edge.metadata["application_status"] != "withdrawn",
        do: %{invoice_id: edge.target_document_id, amount: application_amount(edge)}
  end

  def applications_from_edges(%VendorCredit{id: id}, edges) do
    for %{source_document_id: ^id, edge_type: :refunds} = edge <- edges,
        do: %{bill_id: edge.target_document_id, amount: application_amount(edge)}
  end

  defp application_amount(edge),
    do: CanonicalUtils.to_decimal(edge.metadata["amount"]) || Decimal.new(0)

  def open_documents(%CreditMemo{customer_id: id}, opts),
    do: open_documents(Invoice, :customer_id, id, :document_date, opts)

  def open_documents(%VendorCredit{vendor_id: id}, opts),
    do: open_documents(VendorBill, :vendor_id, id, :bill_date, opts)

  defp party(nil, _opts, _get), do: nil

  defp party(id, opts, get) do
    case get.(id, opts) do
      {:ok, party} -> party
      _ -> nil
    end
  end

  defp open_documents(_, _, id, _, _) when id in [nil, ""], do: []

  defp open_documents(resource, field, id, date, opts) do
    resource
    |> ListFilters.equal(field, id)
    |> Query.filter(approval_status == :approved and payment_status in [:unpaid, :partially_paid])
    |> Query.sort([{date, :asc}])
    |> Ash.read!(opts)
  end

  def status(%{approval_status: :approved, application_status: status}), do: status
  def status(credit), do: credit.approval_status

  def date(%CreditMemo{} = memo), do: memo.issued_at
  def date(%VendorCredit{} = credit), do: credit.document_date || credit.credit_date

  def group(_credits, nil, _party_key, _party_name), do: nil
  def group(credits, party_key, party_key, party_name), do: Enum.group_by(credits, party_name)
  def group(credits, "status", _party_key, _party_name), do: Enum.group_by(credits, &status/1)

  def group(credits, "month", _party_key, _party_name),
    do: ListPage.group_by_month(credits, &date/1)

  def group(credits, _other, _party_key, _party_name), do: %{"All" => credits}

  defp filter_common(query, filters) do
    query
    |> ListFilters.document_search(filters[:search])
    |> filter_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.import_job(filters[:import_job_id])
  end

  defp filter_status(query, status) when status in [nil, ""], do: query
  defp filter_status(query, "void"), do: Query.filter(query, approval_status == :void)

  defp filter_status(%Query{resource: VendorCredit} = query, status)
       when status not in ~w(open partially_applied applied),
       do: ListFilters.equal(query, :approval_status, status)

  defp filter_status(query, status), do: ListFilters.equal(query, :application_status, status)
end

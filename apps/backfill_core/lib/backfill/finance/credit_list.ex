# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.CreditList do
  @moduledoc "Actor-scoped queries for credit memo and vendor credit lists and exports."

  alias Ash.Query
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Documents.RelatedDocuments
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
    |> filter_common(:credit_memos, filters)
    |> ListFilters.equal(:customer_id, filters[:customer_id])
    |> ListFilters.filter_datetime_range(:issued_at, filters[:date_from], filters[:date_to])
    |> ListPage.sort(sort, @credit_sort_fields, :issued_at)
  end

  def vendor_credits(tenant_id, actor, filters, sort) do
    VendorCredit
    |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
    |> filter_common(:vendor_credits, filters)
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
    opts = Keyword.put(opts, :authorize?, true)
    edges = Document.get_edges_from_document!(credit.id, opts)

    # A fully paid target no longer appears in the open documents list.
    credit
    |> application_edges(edges)
    |> RelatedDocuments.load_summaries(credit.id, opts)
    |> Enum.map(&application/1)
  end

  @doc "Reuse a detail's authorized edges, ignoring incoming links and withdrawn settlements."
  def applications_from_edges(credit, edges) do
    credit |> application_edges(edges) |> Enum.map(&application/1)
  end

  defp application_edges(%{id: id} = credit, edges) do
    # New vendor credits settle bills. Older applications used refund edges.
    {target, types} =
      case credit do
        %CreditMemo{} -> {"invoice", [:settles]}
        %VendorCredit{} -> {"vendor_bill", [:settles, :refunds]}
      end

    for %{source_document_id: ^id, target_document_type: ^target} = edge <- edges,
        edge.edge_type in types,
        edge.metadata["application_status"] != "withdrawn",
        do: edge
  end

  defp application(edge) do
    key = if edge.target_document_type == "invoice", do: :invoice_id, else: :bill_id

    %{
      key => edge.target_document_id,
      amount: application_amount(edge),
      document: edge.summary,
      edge_type: edge.edge_type
    }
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

  defp filter_common(query, scope, filters) do
    {approval, application} = ListFilters.credit_status(query.resource, filters[:status])

    query
    |> ListFilters.search(scope, filters[:search])
    |> ListFilters.equal(:approval_status, approval)
    |> ListFilters.equal(:application_status, application)
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.import_job(filters[:import_job_id])
  end
end

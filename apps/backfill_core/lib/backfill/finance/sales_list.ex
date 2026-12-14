# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.SalesList do
  @moduledoc "Actor-scoped list and export queries for sales documents."

  import Ash.Expr

  alias Ash.Query
  alias Backfill.Contracts.Surface.InvoiceProjectionData
  alias Backfill.Contracts.Surface.SalesReceiptProjectionData
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Invoice, Quote, RefundReceipt, SalesOrder, SalesReceipt}

  require Query

  @quote_sort_fields %{
    "issued_at" => :issued_at,
    "document_number" => :document_number,
    "total_amount" => :total_amount,
    "expires_at" => :expires_at,
    "status" => :status,
    "source_system" => :source_system,
    "inserted_at" => :inserted_at
  }

  def invoices(tenant_id, actor, filters, {field, direction}) do
    Invoice
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.search(:invoices, filters[:search])
    |> ListFilters.payment_or_approval_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:document_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:customer_id, filters[:customer_id])
    |> ListFilters.import_job(filters[:import_job_id])
    |> sort_invoice(field, direction)
  end

  def project_invoice_rows(invoices, tenant_id, actor) do
    payloads = latest_invoice_payloads(invoices, tenant_id, actor)

    Enum.map(invoices, fn invoice ->
      InvoiceProjectionData.list_row(invoice, payload: Map.get(payloads, invoice.id, %{}))
    end)
  end

  def latest_invoice_payloads([], _tenant_id, _actor), do: %{}

  def latest_invoice_payloads(invoices, tenant_id, actor) do
    document_ids = Enum.map(invoices, & &1.id)

    CanonicalVersion
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(
      document_id in ^document_ids and latest == true and document_type == "finance.invoice"
    )
    |> Query.select([:document_id, :payload])
    |> Ash.read!()
    |> Map.new(fn version -> {version.document_id, version.payload || %{}} end)
  end

  @doc """
  Returns ordered {receipt_id, projected_row} pairs for the table and CSV export.
  """
  def sales_receipt_rows(sales_receipts, tenant_id, actor) do
    payloads = latest_sales_receipt_payloads(sales_receipts, tenant_id, actor)

    Enum.map(sales_receipts, fn sales_receipt ->
      payload = Map.get(payloads, sales_receipt.id, %{})
      {sales_receipt.id, SalesReceiptProjectionData.list_row(sales_receipt, payload: payload)}
    end)
  end

  @doc """
  Loads latest canonical sales receipt payloads keyed by document id.
  """
  def latest_sales_receipt_payloads([], _tenant_id, _actor), do: %{}

  def latest_sales_receipt_payloads(sales_receipts, tenant_id, actor) do
    document_ids = Enum.map(sales_receipts, & &1.id)

    CanonicalVersion
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(document_id in ^document_ids and latest == true)
    |> Ash.read!()
    |> Map.new(fn version -> {version.document_id, version.payload || %{}} end)
  end

  def quotes(tenant_id, actor, filters, sort) do
    Quote
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.search(:quotes, filters[:search])
    |> ListFilters.filter_enum_status(:status, filters[:status])
    |> ListFilters.filter_approval_status(filters[:approval_status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_datetime_range(:issued_at, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:customer_id, filters[:customer_id])
    |> ListFilters.import_job(filters[:import_job_id])
    |> ListPage.sort(sort, @quote_sort_fields, :issued_at)
  end

  @sales_order_sort_fields %{
    "issued_at" => :issued_at,
    "approval_status" => :approval_status,
    "document_number" => :document_number,
    "total_amount" => :total_amount,
    "status" => :status,
    "currency" => :currency,
    "source_system" => :source_system,
    "inserted_at" => :inserted_at
  }

  def sales_orders(tenant_id, actor, filters, sort) do
    SalesOrder
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> sales_order_search(filters[:search])
    |> ListFilters.filter_enum_status(:status, filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_datetime_range(:issued_at, filters[:date_from], filters[:date_to])
    |> ListPage.sort(sort, @sales_order_sort_fields, :issued_at)
    |> Query.sort(id: :asc)
  end

  defp sales_order_search(query, search) when search in [nil, ""], do: query

  defp sales_order_search(query, search) do
    like = "%#{search}%"

    Query.filter(
      query,
      ilike(document_number, ^like) or ilike(source_id, ^like) or
        exists(customer, tenant_id == ^query.tenant and ilike(name, ^like))
    )
  end

  def sales_receipts(tenant_id, actor, filters, {field, direction}) do
    SalesReceipt
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.search(:sales_receipts, filters[:search])
    |> ListFilters.filter_approval_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.equal(:category, filters[:category])
    |> ListFilters.filter_date_range(:receipt_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:customer_id, filters[:customer_id])
    |> sort_sales_receipt(field, direction)
  end

  def refund_receipts(tenant_id, actor, filters, {field, direction}) do
    RefundReceipt
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.search(:refund_receipts, filters[:search])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_enum_status(:status, filters[:status])
    |> ListFilters.filter_datetime_range(:refund_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:customer_id, filters[:customer_id])
    |> sort_refund_receipt(field, direction)
    |> Query.sort(id: :asc)
  end

  @doc "The invoice table needs the version due date, without decoding every line and attachment."
  def invoice_dates([], _tenant_id, _actor), do: %{}

  def invoice_dates(invoices, tenant_id, actor) do
    ids = Enum.map(invoices, & &1.id)

    CanonicalVersion
    |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
    |> Query.filter(document_id in ^ids and latest == true and document_type == "finance.invoice")
    |> Query.select([:document_id])
    |> Query.calculate(:due_at, :string, expr(fragment("?->>'due_at'", payload)))
    |> Ash.read!(authorize?: true)
    |> Map.new(fn version -> {version.document_id, version.calculations.due_at} end)
  end

  @invoice_sort_fields %{
    "document_date" => :document_date,
    "document_number" => :document_number,
    "customer" => :customer_id,
    "total_amount" => :total_amount,
    "balance_due" => :balance_due,
    "tax_amount" => :tax_amount,
    "effective_date" => :effective_date,
    "status" => :status,
    "source_system" => :source_system,
    "inserted_at" => :inserted_at
  }

  @doc "Sort the list and REST pages by the same date as InvoiceProjectionData.due_at/2."
  def invoice_due_date_sort do
    calc(
      fragment(
        """
        COALESCE((
          SELECT NULLIF(LEFT(cv.payload->>'due_at', 10), '')::date
          FROM canonical_versions cv
          WHERE cv.document_id = ? AND cv.tenant_id = ?
            AND cv.document_type = 'finance.invoice' AND cv.latest = TRUE
          LIMIT 1
        ), ?, ?)
        """,
        id,
        tenant_id,
        due_date,
        effective_date
      ),
      type: :date
    )
  end

  defp sort_invoice(query, "due_date", direction),
    do: Query.sort(query, [{invoice_due_date_sort(), direction}])

  defp sort_invoice(query, column, direction),
    do: ListPage.sort(query, {column, direction}, @invoice_sort_fields, :document_date)

  @sales_receipt_sort_fields %{
    "receipt_date" => :receipt_date,
    "document_number" => :document_number,
    "customer_name" => :customer_name,
    "amount" => :total_amount,
    "category" => :category,
    "approval_status" => :approval_status,
    "status" => :approval_status,
    "currency" => :currency,
    "source_system" => :source_system
  }

  defp sort_sales_receipt(query, column, direction),
    do: ListPage.sort(query, {column, direction}, @sales_receipt_sort_fields, :receipt_date)

  @refund_receipt_sort_fields %{
    "refund_date" => :refund_date,
    "document_date" => :refund_date,
    "document_number" => :document_number,
    "total_amount" => :total_amount,
    "reason" => :reason,
    "status" => :status,
    "net_amount" => :net_amount,
    "source_system" => :source_system,
    "inserted_at" => :inserted_at
  }

  defp sort_refund_receipt(query, "customer_name", direction),
    do: Query.sort(query, [{calc(customer.name, type: :string), direction}])

  defp sort_refund_receipt(query, column, direction),
    do: ListPage.sort(query, {column, direction}, @refund_receipt_sort_fields, :refund_date)
end

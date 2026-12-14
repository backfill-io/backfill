# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.SalesList do
  @moduledoc "Actor-scoped list and export queries for invoices, quotes, sales receipts and refund receipts."

  import Ash.Expr

  alias Ash.Query
  alias Backfill.Contracts.Surface.InvoiceProjectionData
  alias Backfill.Contracts.Surface.SalesReceiptProjectionData
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Invoice, Quote, RefundReceipt, SalesReceipt}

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
    |> Ash.read!()
    |> Map.new(fn version ->
      payload = version.payload || %{}

      payload =
        if Map.get(payload, "due_at") in [nil, ""] do
          Map.put(payload, "due_at", version.effective_date)
        else
          payload
        end

      {version.document_id, payload}
    end)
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
  end

  @doc "The invoice table needs the version due date, without decoding every line and attachment."
  def invoice_dates([], _tenant_id, _actor), do: %{}

  def invoice_dates(invoices, tenant_id, actor) do
    ids = Enum.map(invoices, & &1.id)

    CanonicalVersion
    |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
    |> Query.filter(document_id in ^ids and latest == true and document_type == "finance.invoice")
    |> Query.select([:document_id, :effective_date])
    |> Query.calculate(:due_at, :string, expr(fragment("?->>'due_at'", payload)))
    |> Ash.read!(authorize?: true)
    |> Map.new(fn version ->
      due_at = version.calculations.due_at
      {version.document_id, if(due_at in [nil, ""], do: version.effective_date, else: due_at)}
    end)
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

  defp sort_invoice(query, "due_date", sort_dir) do
    Query.sort(query, [
      {calc(
         fragment(
           "COALESCE((SELECT COALESCE(NULLIF(LEFT(cv.payload->>'due_at', 10), '')::date, cv.effective_date) FROM canonical_versions cv WHERE cv.document_id = ? AND cv.tenant_id = ? AND cv.document_type = 'finance.invoice' AND cv.latest = TRUE LIMIT 1), ?, ?)",
           id,
           tenant_id,
           due_date,
           effective_date
         ),
         type: :date
       ), sort_dir}
    ])
  end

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

  defp sort_refund_receipt(query, sort_field, sort_dir) do
    field =
      case sort_field do
        "document_date" -> :refund_date
        "refund_date" -> :refund_date
        _ -> String.to_existing_atom(sort_field)
      end

    Query.sort(query, [{field, sort_dir}])
  rescue
    ArgumentError -> Query.sort(query, [{:refund_date, :desc}])
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetCanonicalFilters do
  @moduledoc false

  alias Backfill.Documents.{DateRange, ListFilters}
  alias Backfill.Finance.ListFilterSpec
  alias Backfill.Ledger.Explorer

  alias Backfill.Resources.Finance.{
    BankTransfer,
    BillPayment,
    CreditMemo,
    Deposit,
    Expense,
    Invoice,
    Payment,
    RefundReceipt,
    SalesReceipt,
    VendorBill
  }

  alias Backfill.SavedViews.DatasetFilters

  import Backfill.SavedViews.DatasetFilters
  import Ecto.Query

  def apply_document_filters(query, filters) do
    query
    |> document_search(filters["search"])
    |> equal(:subtype, filters["subtype_filter"])
    |> equal(:status, filters["status_filter"])
    |> filter_date_range(:document_date, filters["date_from"], filters["date_to"])
  end

  def apply_ledger_entry_filters(query, filters) do
    Explorer.apply_filters(query, DatasetFilters.ledger_entries(filters))
  end

  def apply_invoice_filters(query, params) do
    filters = ListFilterSpec.from_saved(:invoices, params)
    {field, status} = ListFilters.invoice_status(Invoice, filters.status)

    query
    |> search(:invoices, filters.search)
    |> equal(:source_system, filters.source)
    |> equal(field, status)
    |> filter_date_range(:document_date, filters.date_from, filters.date_to)
    |> filter_uuid(:customer_id, filters.customer_id)
    |> filter_import_job(filters.import_job_id)
  end

  def apply_credit_memo_filters(query, params) do
    filters = ListFilterSpec.from_saved(:credit_memos, params)
    {approval, application} = ListFilters.credit_status(CreditMemo, filters.status)

    query
    |> search(:credit_memos, filters.search)
    |> filter_uuid(:customer_id, filters.customer_id)
    |> filter_import_job(filters.import_job_id)
    |> equal(:source_system, filters.source)
    |> equal(:approval_status, approval)
    |> equal(:application_status, application)
    |> filter_datetime_range(:issued_at, filters.date_from, filters.date_to)
  end

  def apply_payment_filters(query, params) do
    filters = ListFilterSpec.from_saved(:payments, params)

    query
    |> payment_search(filters.search)
    |> equal(:source_system, filters.source)
    |> equal(:status, ListFilters.status_value(Payment, :status, filters.status))
    |> payment_date_range(filters.date_from, filters.date_to)
    |> filter_uuid(:customer_id, filters.customer_id)
    |> filter_import_job(filters.import_job_id)
  end

  def apply_refund_receipt_filters(query, params) do
    filters = ListFilterSpec.from_saved(:refund_receipts, params)

    query
    |> search(:refund_receipts, filters.search)
    |> equal(:source_system, filters.source)
    |> equal(:status, ListFilters.status_value(RefundReceipt, :status, filters.status))
    |> filter_datetime_range(:refund_date, filters.date_from, filters.date_to)
    |> filter_uuid(:customer_id, filters.customer_id)
  end

  def apply_bill_payment_filters(query, params) do
    filters = ListFilterSpec.from_saved(:bill_payments, params)

    query
    |> search(:bill_payments, filters.search)
    |> filter_vendor(filters.vendor_id)
    |> equal(:source_system, filters.source)
    |> equal(:status, ListFilters.status_value(BillPayment, :status, filters.status))
    |> filter_date_range(:payment_date, filters.date_from, filters.date_to)
  end

  def apply_transfer_filters(query, params) do
    filters = ListFilterSpec.from_saved(:transfers, params)

    query
    |> search(:transfers, filters.search)
    |> filter_uuid(:from_account_id, filters.from_acct)
    |> filter_uuid(:to_account_id, filters.to_acct)
    |> equal(:source_system, filters.source)
    |> equal(:status, ListFilters.status_value(BankTransfer, :status, filters.status))
    |> filter_date_range(:transfer_date, filters.date_from, filters.date_to)
  end

  def apply_deposit_filters(query, params) do
    filters = ListFilterSpec.from_saved(:deposits, params)

    query
    |> search(:deposits, filters.search)
    |> filter_uuid(:deposit_to_account_id, filters.account)
    |> equal(:source_system, filters.source)
    |> equal(:status, ListFilters.status_value(Deposit, :status, filters.status))
    |> filter_date_range(:deposit_date, filters.date_from, filters.date_to)
  end

  def apply_sales_receipt_filters(query, params) do
    filters = ListFilterSpec.from_saved(:sales_receipts, params)

    query
    |> search(:sales_receipts, filters.search)
    |> filter_uuid(:customer_id, filters.customer_id)
    |> equal(:source_system, filters.source)
    |> equal(
      :approval_status,
      ListFilters.status_value(SalesReceipt, :approval_status, filters.status)
    )
    |> equal(:category, filters.category)
    |> filter_date_range(:receipt_date, filters.date_from, filters.date_to)
  end

  def apply_vendor_bill_filters(query, params) do
    filters = ListFilterSpec.from_saved(:vendor_bills, params)
    {field, status} = ListFilters.invoice_status(VendorBill, filters.status)

    query
    |> search(:vendor_bills, filters.search)
    |> filter_vendor(filters.vendor_id)
    |> equal(:source_system, filters.source)
    |> equal(field, status)
    |> filter_date_range(:document_date, filters.date_from, filters.date_to)
  end

  def apply_expense_filters(query, params) do
    filters = ListFilterSpec.from_saved(:expenses, params)

    query
    |> search(:expenses, filters.search)
    |> filter_vendor(filters.vendor_id)
    |> filter_import_job(filters.import_job_id)
    |> equal(:source_system, filters.source)
    |> equal(
      :approval_status,
      ListFilters.status_value(Expense, :approval_status, filters.status)
    )
    |> equal(:category, filters.category)
    |> filter_date_range(:document_date, filters.date_from, filters.date_to)
  end

  defp payment_search(query, nil), do: query

  defp payment_search(query, search) do
    pattern = "%#{search}%"

    where(
      query,
      [r],
      ilike(r.source_id, ^pattern) or ilike(r.invoice_id, ^pattern) or
        ilike(fragment("?::text", r.customer_id), ^pattern)
    )
  end

  defp payment_date_range(query, date_from, date_to) do
    {from, until} = DateRange.utc_bounds(date_from, date_to)

    query =
      if from, do: where(query, [r], coalesce(r.occurred_at, r.inserted_at) >= ^from), else: query

    if until, do: where(query, [r], coalesce(r.occurred_at, r.inserted_at) < ^until), else: query
  end

  defp document_search(query, value) when value in [nil, ""], do: query

  defp document_search(query, value) do
    pattern = "%#{value}%"
    where(query, [r], ilike(r.document_type, ^pattern) or ilike(r.subtype, ^pattern))
  end
end

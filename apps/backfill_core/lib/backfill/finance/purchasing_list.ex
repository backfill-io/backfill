# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.PurchasingList do
  @moduledoc "Actor-scoped list and export queries for bills, bill payments, expenses and purchase orders."

  alias Ash.Query
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Resources.Finance.{BillPayment, Expense, PurchaseOrder, VendorBill}

  require Query

  @vendor_bill_sort_fields %{
    "document_date" => :document_date,
    "document_number" => :document_number,
    "total_amount" => :total_amount,
    "amount_remaining" => :amount_remaining,
    "due_date" => :due_date,
    "inserted_at" => :inserted_at
  }

  @bill_payment_sort_fields %{
    "payment_date" => :payment_date,
    "vendor" => :vendor_id,
    "amount" => :amount,
    "payment_method" => :payment_method,
    "status" => :status
  }

  @expense_sort_fields %{
    "document_date" => :expense_date,
    "expense_date" => :expense_date,
    "amount" => :amount,
    "merchant" => :vendor_name,
    "inserted_at" => :inserted_at
  }

  @purchase_order_sort_fields %{
    "issued_at" => :issued_at,
    "document_number" => :document_number,
    "total_amount" => :total_amount,
    "expected_date" => :expected_date,
    "source_system" => :source_system,
    "inserted_at" => :inserted_at
  }

  def vendor_bills(tenant_id, actor, filters, sort) do
    VendorBill
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> bill_search(filters[:search])
    |> ListFilters.payment_or_approval_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:document_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListPage.sort(sort, @vendor_bill_sort_fields, :document_date)
  end

  def bill_payments(tenant_id, actor, filters, sort) do
    BillPayment
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.filter_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:payment_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListPage.sort(sort, @bill_payment_sort_fields, :payment_date)
  end

  def expenses(tenant_id, actor, filters, sort) do
    Expense
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> expense_search(filters[:search])
    |> ListFilters.equal(:approval_status, filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:document_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListFilters.import_job(filters[:import_job_id])
    |> ListPage.sort(sort, @expense_sort_fields, :expense_date)
  end

  def purchase_orders(tenant_id, actor, filters, sort) do
    PurchaseOrder
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.document_search(filters[:search], :vendor_name)
    |> ListFilters.filter_approval_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_datetime_range(:issued_at, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListFilters.import_job(filters[:import_job_id])
    |> ListPage.sort(sort, @purchase_order_sort_fields, :issued_at)
  end

  defp bill_search(query, value) when value in [nil, ""], do: query

  defp bill_search(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(document_number, ^like))
  end

  defp expense_search(query, value) when value in [nil, ""], do: query

  defp expense_search(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(vendor_name, ^like) or ilike(description, ^like))
  end
end

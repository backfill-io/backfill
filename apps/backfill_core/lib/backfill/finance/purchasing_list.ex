# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.PurchasingList do
  @moduledoc "Actor-scoped list and export queries for bills, bill payments, expenses and purchase orders."

  alias Ash.Query
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.{BillPayment, Expense, PurchaseOrder, Vendor, VendorBill}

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
    |> ListFilters.search(:vendor_bills, filters[:search])
    |> ListFilters.payment_or_approval_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:document_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListPage.sort(sort, @vendor_bill_sort_fields, :document_date)
  end

  def bill_payments(tenant_id, actor, filters, sort) do
    BillPayment
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.search(:bill_payments, filters[:search])
    |> ListFilters.filter_enum_status(:status, filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:payment_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListPage.sort(sort, @bill_payment_sort_fields, :payment_date)
  end

  @doc "Resolve only the vendors and bills referenced by this page or selected payment."
  def bill_payment_references(payments, tenant_id, actor) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")
    scope = [tenant: tenant_id, actor: actor]

    %{
      vendors: references(Vendor, Enum.map(payments, & &1.vendor_id), [:name], scope),
      bills:
        references(
          VendorBill,
          Enum.map(payments, & &1.bill_id),
          [:document_number, :bill_date, :document_date],
          scope
        )
    }
  end

  defp references(resource, values, fields, scope) do
    refs = values |> Enum.uniq() |> Enum.reject(&(&1 in [nil, ""]))
    ids = for ref <- refs, byte_size(ref) == 36, {:ok, id} <- [Ecto.UUID.cast(ref)], do: id

    if refs == [] do
      %{}
    else
      resource
      |> Query.for_read(:read, %{}, scope)
      |> Query.filter(id in ^ids or source_id in ^refs)
      |> Query.select([:id, :source_id | fields])
      |> Ash.read!(authorize?: true)
      |> index_references()
    end
  end

  # Legacy payment references may contain source IDs. Canonical IDs take
  # precedence and duplicate external references must never pick an arbitrary row.
  defp index_references(rows) do
    external =
      for {source_id, [row]} <- Enum.group_by(rows, & &1.source_id),
          into: %{},
          do: {source_id, row}

    Map.merge(external, Map.new(rows, &{&1.id, &1}))
  end

  def expenses(tenant_id, actor, filters, sort) do
    Expense
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.search(:expenses, filters[:search])
    |> ListFilters.equal(:category, filters[:category])
    |> ListFilters.filter_approval_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:document_date, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListFilters.import_job(filters[:import_job_id])
    |> ListPage.sort(sort, @expense_sort_fields, :expense_date)
  end

  def purchase_orders(tenant_id, actor, filters, sort) do
    PurchaseOrder
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.search(:purchase_orders, filters[:search])
    |> ListFilters.filter_approval_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_datetime_range(:issued_at, filters[:date_from], filters[:date_to])
    |> ListFilters.equal(:vendor_id, filters[:vendor_id])
    |> ListFilters.import_job(filters[:import_job_id])
    |> ListPage.sort(sort, @purchase_order_sort_fields, :issued_at)
  end
end

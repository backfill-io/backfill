# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.DirectoryList do
  @moduledoc "Actor-scoped list and export queries for customers, vendors, items and the chart of accounts."

  alias Ash.Query
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Resources.Finance
  alias Backfill.Resources.Finance.{Account, Customer, Item, Vendor}

  require Query

  @vendor_sort_fields %{
    "name" => :name,
    "email" => :email,
    "company_name" => :company_name,
    "inserted_at" => :inserted_at
  }

  @item_sort_fields %{
    "name" => :name,
    "sku" => :sku,
    "item_type" => :item_type,
    "source_system" => :source_system,
    "active" => :active,
    "updated_at" => :updated_at
  }

  @doc "Filtered chart rows and filter choices from the tenant's complete chart."
  def chart_of_accounts(tenant_id, actor, filters, sort) do
    base = Query.for_read(Account, :read, %{}, actor: actor, tenant: tenant_id)

    query =
      base
      |> ListFilters.equal(:type, filters.type_filter)
      |> ListFilters.filter_source(filters.source_filter)
      |> ListFilters.equal(:sub_type, filters.sub_type_filter)
      |> filter_slot(filters.slot_filter)
      |> account_search(filters.search)

    accounts = query |> Query.sort([sort]) |> Ash.read!()

    choices =
      if query == base do
        accounts
      else
        base |> Query.select([:type, :source_system, :sub_type]) |> Ash.read!()
      end

    {accounts, choices}
  end

  @doc "Returns the active bank and card accounts available for cash document selectors."
  def cash_accounts!(tenant_id, actor), do: Ash.read!(cash_accounts_query(tenant_id, actor))

  def cash_accounts_query(tenant_id, actor) do
    Account
    |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
    |> Query.filter(active == true and sub_type in ["bank", "credit_card"])
    |> Query.select([:id, :name, :sub_type])
    |> Query.sort(name: :asc)
  end

  def active_accounts!(tenant_id, actor), do: Ash.read!(active_accounts_query(tenant_id, actor))

  def active_accounts_query(tenant_id, actor) do
    Account
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(active == true)
    |> Query.sort(code: :asc)
  end

  def expense_accounts(tenant_id, actor) do
    Account
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(active == true and type in ["expense", "cost_of_goods_sold"])
    |> Query.sort(code: :asc)
    |> Ash.read()
  end

  @doc "Register purchase choices include expenses followed by active non-bank assets."
  def register_purchase_accounts(tenant_id, actor, current_gl_id) do
    query =
      Account
      |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
      |> Query.filter(
        type == "expense" or
          (type == "asset" and active == true and (is_nil(sub_type) or sub_type != "bank") and
             (is_nil(slot) or slot not in ["bank", "credit_card"]))
      )

    query =
      if current_gl_id,
        do: Query.filter(query, type == "expense" or id != ^current_gl_id),
        else: query

    query
    |> Query.sort(type: :desc, name: :asc, id: :asc)
    |> Ash.read(authorize?: true)
  end

  @doc "Transfer choices include inactive accounts and accounts identified only by their slot."
  def transfer_accounts(tenant_id, actor, current_gl_id \\ nil) do
    query =
      Account
      |> Query.for_read(:read, %{}, tenant: tenant_id, actor: actor)
      |> Query.filter(
        slot in ["bank", "credit_card"] or (type == "asset" and sub_type == "bank") or
          (type == "liability" and sub_type == "credit_card")
      )

    query = if current_gl_id, do: Query.filter(query, id != ^current_gl_id), else: query
    query |> Query.sort(name: :asc, id: :asc) |> Ash.read(authorize?: true)
  end

  defp filter_slot(query, "assigned"), do: Query.filter(query, not is_nil(slot))
  defp filter_slot(query, "unassigned"), do: Query.filter(query, is_nil(slot))
  defp filter_slot(query, _), do: query

  defp account_search(query, value) when value in [nil, ""], do: query

  defp account_search(query, search) do
    pattern = "%#{search}%"
    Query.filter(query, ilike(name, ^pattern) or ilike(code, ^pattern))
  end

  @recent_documents %{
    bill_payment: {Finance.BillPayment, :vendor_id, :payment_date},
    credit_memo: {Finance.CreditMemo, :customer_id, :issued_at},
    expense: {Finance.Expense, :vendor_id, :expense_date},
    invoice: {Finance.Invoice, :customer_id, :document_date},
    payment: {Finance.Payment, :customer_id, :occurred_at},
    refund_receipt: {Finance.RefundReceipt, :customer_id, :refund_date},
    sales_receipt: {Finance.SalesReceipt, :customer_id, :receipt_date},
    vendor_bill: {Finance.VendorBill, :vendor_id, :bill_date},
    vendor_credit: {Finance.VendorCredit, :vendor_id, :credit_date}
  }

  def recent_documents(type, tenant_id, actor, party_id) do
    {resource, party_field, date_field} = Map.fetch!(@recent_documents, type)

    query =
      resource
      |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
      |> Query.filter(^[{party_field, party_id}])

    records = query |> Query.sort([{date_field, :desc}]) |> Query.limit(6) |> Ash.read!()

    if length(records) > 5,
      do: {Enum.take(records, 5), Ash.count!(query)},
      else: {records, length(records)}
  end

  def vendor_credit_summary(tenant_id, actor, vendor_id) do
    {records, count} = recent_documents(:vendor_credit, tenant_id, actor, vendor_id)

    approved =
      if count > 5 do
        Finance.VendorCredit
        |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
        |> Query.filter(vendor_id == ^vendor_id and approval_status == :approved)
        |> Query.select([:amount_remaining])
        |> Ash.read!()
      else
        Enum.filter(records, &(&1.approval_status == :approved))
      end

    balance = Enum.reduce(approved, Decimal.new(0), &Decimal.add(&2, &1.amount_remaining || 0))
    {records, count, balance}
  end

  def page_parties(resource, tenant_id, actor, ids, cached_options)
      when resource in [Customer, Vendor] do
    ids = ids |> Enum.reject(&is_nil/1) |> MapSet.new()

    case cached_options do
      [] ->
        directory = parties(resource, tenant_id, actor, :all)

        {Enum.filter(directory, &MapSet.member?(ids, &1.id)),
         Enum.map(directory, &Map.take(&1, [:id, :name]))}

      options ->
        {parties(resource, tenant_id, actor, MapSet.to_list(ids)), options}
    end
  end

  def parties(resource, tenant_id, actor, ids \\ :all)
  def parties(_resource, _tenant_id, _actor, []), do: []

  def parties(resource, tenant_id, actor, ids) do
    case Ash.read(party_query(resource, tenant_id, actor, ids)) do
      {:ok, parties} -> parties
      {:error, _} -> []
    end
  end

  def party_query(resource, tenant_id, actor, ids \\ :all) when resource in [Customer, Vendor] do
    query = Query.for_read(resource, :read, %{}, tenant: tenant_id, actor: actor)

    case ids do
      :all -> Query.sort(query, name: :asc)
      ids -> Query.filter(query, id in ^ids)
    end
  end

  def customers(tenant_id, actor, filters, {field, direction}) do
    Customer
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> party_search(filters[:search])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.import_job(filters[:import_job_id])
    |> sort_customer(field, direction)
  end

  def vendors(tenant_id, actor, filters, sort) do
    Vendor
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> party_search(filters[:search])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.import_job(filters[:import_job_id])
    |> ListPage.sort(sort, @vendor_sort_fields, :name)
  end

  def items(tenant_id, actor, filters, sort) do
    Item
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> maybe_filter_type(filters[:type])
    |> maybe_filter_active(filters[:active])
    |> item_search(filters[:search])
    |> ListPage.sort(sort, @item_sort_fields, :name)
  end

  defp party_search(query, value) when value in [nil, ""], do: query

  defp party_search(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(name, ^like) or ilike(email, ^like))
  end

  defp sort_customer(query, sort_field, sort_dir) do
    field = String.to_existing_atom(sort_field)
    Query.sort(query, [{field, sort_dir}])
  rescue
    ArgumentError -> Query.sort(query, [{:name, :asc}])
  end

  defp item_search(query, value) when value in [nil, ""], do: query

  defp item_search(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(name, ^like) or ilike(sku, ^like) or ilike(description, ^like))
  end

  defp maybe_filter_type(query, ""), do: query

  defp maybe_filter_type(query, "service"), do: Query.filter(query, item_type == :service)

  defp maybe_filter_type(query, "good"), do: Query.filter(query, item_type == :good)

  defp maybe_filter_type(query, _type), do: query

  defp maybe_filter_active(query, ""), do: query

  defp maybe_filter_active(query, "true"), do: Query.filter(query, active == true)

  defp maybe_filter_active(query, "false"), do: Query.filter(query, active == false)

  defp maybe_filter_active(query, _), do: query
end

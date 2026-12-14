# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetProjectionFilters do
  @moduledoc false

  alias Backfill.Contracts.ItemTypeNormalizer
  alias Backfill.Documents.ListFilters
  alias Backfill.Finance.ListFilterSpec
  alias Backfill.Resources.Finance.{PurchaseOrder, Quote, SalesOrder, VendorCredit}

  import Backfill.SavedViews.DatasetFilters
  import Ecto.Query

  def apply_quote_filters(query, params) do
    filters = ListFilterSpec.from_saved(:quotes, params)

    query
    |> search(:quotes, filters.search)
    |> filter_uuid(:customer_id, filters.customer_id)
    |> filter_import_job(filters.import_job_id)
    |> equal(:source_system, filters.source)
    |> equal(:status, ListFilters.status_value(Quote, :status, filters.status))
    |> equal(
      :approval_status,
      ListFilters.status_value(Quote, :approval_status, filters.approval_status)
    )
    |> filter_datetime_range(:issued_at, filters.date_from, filters.date_to)
  end

  def apply_purchase_order_filters(query, params) do
    filters = ListFilterSpec.from_saved(:purchase_orders, params)

    query
    |> search(:purchase_orders, filters.search)
    |> filter_uuid(:vendor_id, filters.vendor_id)
    |> filter_import_job(filters.import_job_id)
    |> equal(:source_system, filters.source)
    |> equal(
      :approval_status,
      ListFilters.status_value(PurchaseOrder, :approval_status, filters.status)
    )
    |> filter_datetime_range(:issued_at, filters.date_from, filters.date_to)
  end

  def apply_sales_order_filters(query, params) do
    filters = ListFilterSpec.from_saved(:sales_orders, params)

    query
    |> maybe_filter_sales_order_search(filters.search)
    |> equal(:source_system, filters.source)
    |> equal(:status, ListFilters.status_value(SalesOrder, :status, filters.status))
    |> filter_datetime_range(:issued_at, filters.date_from, filters.date_to)
  end

  def apply_vendor_credit_filters(query, params) do
    filters = ListFilterSpec.from_saved(:vendor_credits, params)
    {approval, application} = ListFilters.credit_status(VendorCredit, filters.status)

    query
    |> search(:vendor_credits, filters.search)
    |> filter_uuid(:vendor_id, filters.vendor_id)
    |> filter_import_job(filters.import_job_id)
    |> equal(:source_system, filters.source)
    |> equal(:approval_status, approval)
    |> equal(:application_status, application)
    |> filter_date_range(:document_date, filters.date_from, filters.date_to)
  end

  def apply_customer_filters(query, params), do: party_filters(query, :customers, params)
  def apply_vendor_filters(query, params), do: party_filters(query, :vendors, params)

  defp party_filters(query, scope, params) do
    filters = ListFilterSpec.from_saved(scope, params)

    query
    |> search(scope, filters.search)
    |> equal(:source_system, filters.source)
    |> filter_import_job(filters.import_job_id)
  end

  def apply_account_filters(query, params) do
    filters = ListFilterSpec.from_saved(:accounts, params)

    query
    |> account_search(filters.search)
    |> equal(:source_system, filters.source)
    |> equal(:type, filters.type)
    |> equal(:sub_type, filters.sub_type)
    |> active(filters.active)
    |> slot(filters.slot)
  end

  def apply_item_filters(query, params) do
    filters = ListFilterSpec.from_saved(:items, params)

    query
    |> search(:items, filters.search)
    |> item_type(filters.type)
    |> active(filters.active)
  end

  defp slot(query, "assigned"), do: where(query, [r], not is_nil(r.slot))
  defp slot(query, "unassigned"), do: where(query, [r], is_nil(r.slot))
  defp slot(query, value), do: equal(query, :slot, value)

  defp account_search(query, nil), do: query

  defp account_search(query, search) do
    pattern = "%#{search}%"

    where(
      query,
      [r, parent],
      ilike(r.name, ^pattern) or ilike(r.code, ^pattern) or
        ilike(r.source_id, ^pattern) or ilike(parent.name, ^pattern)
    )
  end

  defp maybe_filter_sales_order_search(query, nil), do: query

  defp maybe_filter_sales_order_search(query, search) do
    pattern = "%#{search}%"

    where(
      query,
      [r, customer],
      ilike(r.document_number, ^pattern) or ilike(r.source_id, ^pattern) or
        ilike(customer.name, ^pattern)
    )
  end

  defp item_type(query, value) do
    case ItemTypeNormalizer.resource_atom(value) do
      nil ->
        query

      type ->
        aliases = ItemTypeNormalizer.aliases(type)

        where(
          query,
          [r],
          r.item_type == ^type or
            (is_nil(r.item_type) and fragment("lower(?)", r.type) in ^aliases)
        )
    end
  end

  defp active(query, value) when value in [true, "true"], do: equal(query, :active, true)
  defp active(query, value) when value in [false, "false"], do: equal(query, :active, false)
  defp active(query, _), do: query
end

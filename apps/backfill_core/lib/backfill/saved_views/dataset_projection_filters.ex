# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetProjectionFilters do
  @moduledoc false

  alias Backfill.Contracts.ItemTypeNormalizer
  alias Backfill.Contracts.Surface.VendorCreditStatus

  import Backfill.SavedViews.DatasetFilters,
    only: [
      filter_value: 2,
      maybe_filter_customer: 2,
      maybe_filter_source: 3,
      maybe_filter_vendor: 3
    ]

  import Ecto.Query

  def apply_quote_filters(query, filters) do
    query
    |> maybe_filter_quote_search(filters)
    |> maybe_filter_customer(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_quote_status(filters)
    |> maybe_filter_quote_approval_status(filters)
    |> maybe_filter_quote_date_from(filters)
    |> maybe_filter_quote_date_to(filters)
  end

  def apply_purchase_order_filters(query, filters) do
    query
    |> maybe_filter_purchase_order_search(filters)
    |> maybe_filter_vendor(filters, :uuid)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_purchase_order_status(filters)
    |> maybe_filter_purchase_order_date_from(filters)
    |> maybe_filter_purchase_order_date_to(filters)
  end

  def apply_vendor_credit_filters(query, filters) do
    query
    |> maybe_filter_vendor_credit_search(filters)
    |> maybe_filter_vendor(filters, :uuid)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_vendor_credit_status(filters)
    |> maybe_filter_vendor_credit_date_from(filters)
    |> maybe_filter_vendor_credit_date_to(filters)
  end

  def apply_customer_filters(query, filters) do
    query
    |> maybe_filter_entity_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
  end

  def apply_vendor_filters(query, filters) do
    query
    |> maybe_filter_entity_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
  end

  def apply_account_filters(query, filters) do
    query
    |> maybe_filter_account_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_account_type(filters)
    |> maybe_filter_active_any_key(filters, ["active", "active_filter"])
    |> maybe_filter_account_slot(filters)
  end

  def apply_sales_order_filters(query, filters) do
    query
    |> maybe_filter_sales_order_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_sales_order_status(filters)
    |> maybe_filter_sales_order_date_from(filters)
    |> maybe_filter_sales_order_date_to(filters)
  end

  def apply_item_filters(query, filters) do
    query
    |> maybe_filter_item_search(filters)
    |> maybe_filter_item_type(filters)
    |> maybe_filter_active_any_key(filters, ["active", "active_filter"])
  end

  defp maybe_filter_quote_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.document_number, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.customer_name), ^"%#{search}%") or
            ilike(r.source_id, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_quote_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_existing_atom(status) do
          nil -> query
          status_atom -> where(query, [r], r.status == ^status_atom)
        end
    end
  end

  defp maybe_filter_quote_approval_status(query, filters) do
    case filter_value(filters, ["approval_status", "approval"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_existing_atom(status) do
          nil -> query
          status_atom -> where(query, [r], r.approval_status == ^status_atom)
        end
    end
  end

  defp maybe_filter_quote_date_from(query, filters) do
    maybe_filter_datetime_field_from(query, filters, ["date_from", "from"], :issued_at)
  end

  defp maybe_filter_quote_date_to(query, filters) do
    maybe_filter_datetime_field_to(query, filters, ["date_to", "to"], :issued_at)
  end

  defp maybe_filter_purchase_order_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.document_number, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.vendor_name), ^"%#{search}%") or
            ilike(r.source_id, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_purchase_order_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_existing_atom(status) do
          nil -> query
          status_atom -> where(query, [r], r.approval_status == ^status_atom)
        end
    end
  end

  defp maybe_filter_purchase_order_date_from(query, filters) do
    maybe_filter_datetime_field_from(query, filters, ["date_from", "from"], :issued_at)
  end

  defp maybe_filter_purchase_order_date_to(query, filters) do
    maybe_filter_datetime_field_to(query, filters, ["date_to", "to"], :issued_at)
  end

  defp maybe_filter_vendor_credit_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.document_number, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.vendor_name), ^"%#{search}%") or
            ilike(r.source_id, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_vendor_credit_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        apply_vendor_credit_status_filter(query, status)
    end
  end

  defp apply_vendor_credit_status_filter(query, status) do
    cond do
      VendorCreditStatus.approval_filter?(status) ->
        apply_vendor_credit_approval_status_filter(query, status)

      VendorCreditStatus.application_filter?(status) ->
        apply_vendor_credit_application_status_filter(query, status)

      true ->
        query
    end
  end

  defp apply_vendor_credit_approval_status_filter(query, status) do
    case VendorCreditStatus.parse_approval_status(status) do
      nil -> query
      status_atom -> where(query, [r], r.approval_status == ^status_atom)
    end
  end

  defp apply_vendor_credit_application_status_filter(query, status) do
    case VendorCreditStatus.parse_application_status(status) do
      nil ->
        query

      status_atom ->
        where(
          query,
          [r],
          r.approval_status == ^:approved and r.application_status == ^status_atom
        )
    end
  end

  defp maybe_filter_vendor_credit_date_from(query, filters) do
    maybe_filter_date_field_from(query, filters, ["date_from", "from"], :document_date)
  end

  defp maybe_filter_vendor_credit_date_to(query, filters) do
    maybe_filter_date_field_to(query, filters, ["date_to", "to"], :document_date)
  end

  defp maybe_filter_entity_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        pattern = "%#{search}%"

        where(
          query,
          [r],
          ilike(r.name, ^pattern) or ilike(r.email, ^pattern) or ilike(r.source_id, ^pattern)
        )
    end
  end

  defp maybe_filter_account_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r, parent],
          ilike(r.name, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.code), ^"%#{search}%") or
            ilike(r.source_id, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", parent.name), ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_account_type(query, filters) do
    case filter_value(filters, ["type", "type_filter"]) do
      nil ->
        query

      "" ->
        query

      type ->
        where(query, [r], r.type == ^type)
    end
  end

  defp maybe_filter_account_slot(query, filters) do
    case filter_value(filters, ["slot", "slot_filter"]) do
      nil ->
        query

      "" ->
        query

      slot ->
        where(query, [r], r.slot == ^slot)
    end
  end

  defp maybe_filter_sales_order_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r, customer],
          ilike(fragment("coalesce(?, '')", r.document_number), ^"%#{search}%") or
            ilike(r.source_id, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", customer.name), ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_sales_order_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_existing_atom(status) do
          nil -> query
          status_atom -> where(query, [r], r.status == ^status_atom)
        end
    end
  end

  defp maybe_filter_sales_order_date_from(query, filters) do
    maybe_filter_datetime_field_from(query, filters, ["date_from", "from"], :issued_at)
  end

  defp maybe_filter_sales_order_date_to(query, filters) do
    maybe_filter_datetime_field_to(query, filters, ["date_to", "to"], :issued_at)
  end

  defp maybe_filter_item_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        pattern = "%#{search}%"

        where(
          query,
          [r],
          ilike(r.name, ^pattern) or ilike(r.sku, ^pattern) or ilike(r.description, ^pattern)
        )
    end
  end

  defp maybe_filter_item_type(query, filters) do
    case filter_value(filters, ["type", "item_type", "type_filter"]) do
      nil ->
        query

      "" ->
        query

      type ->
        case ItemTypeNormalizer.resource_atom(type) do
          nil -> query
          item_type -> where(query, [r], r.item_type == ^item_type)
        end
    end
  end

  defp maybe_filter_active_any_key(query, filters, keys) when is_list(keys) do
    case filter_value(filters, keys) do
      nil -> query
      "true" -> where(query, [r], r.active == true)
      "false" -> where(query, [r], r.active == false)
      _ -> query
    end
  end

  defp maybe_filter_date_field_from(query, filters, keys, field) do
    case filter_value(filters, List.wrap(keys)) do
      nil ->
        query

      "" ->
        query

      value ->
        case Date.from_iso8601(value) do
          {:ok, date} -> where(query, [r], field(r, ^field) >= ^date)
          _ -> query
        end
    end
  end

  defp maybe_filter_date_field_to(query, filters, keys, field) do
    case filter_value(filters, List.wrap(keys)) do
      nil ->
        query

      "" ->
        query

      value ->
        case Date.from_iso8601(value) do
          {:ok, date} -> where(query, [r], field(r, ^field) <= ^date)
          _ -> query
        end
    end
  end

  defp maybe_filter_datetime_field_from(query, filters, keys, field) do
    case filter_value(filters, List.wrap(keys)) do
      nil ->
        query

      "" ->
        query

      value ->
        case Date.from_iso8601(value) do
          {:ok, date} ->
            day_start = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
            where(query, [r], field(r, ^field) >= ^day_start)

          _ ->
            query
        end
    end
  end

  defp maybe_filter_datetime_field_to(query, filters, keys, field) do
    case filter_value(filters, List.wrap(keys)) do
      nil ->
        query

      "" ->
        query

      value ->
        case Date.from_iso8601(value) do
          {:ok, date} ->
            day_end = DateTime.new!(date, ~T[23:59:59], "Etc/UTC")
            where(query, [r], field(r, ^field) <= ^day_end)

          _ ->
            query
        end
    end
  end

  defp parse_existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  defp parse_existing_atom(_value), do: nil
end

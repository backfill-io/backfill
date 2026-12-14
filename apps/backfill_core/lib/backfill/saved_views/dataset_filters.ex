# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetFilters do
  @moduledoc "Shared saved-view filters for timestamps, party IDs and source systems."
  alias Backfill.Documents.DateRange

  import Ecto.Query

  @doc "Resolve saved and URL filter names identically for Ledger Explorer and datasets."
  def ledger_entries(params) do
    %{
      date_from: filter_value(params, ["date_from", "from"]),
      date_to: filter_value(params, ["date_to", "to"]),
      account_filter: filter_value(params, ["account_filter", "account"]) || "",
      status_filter: filter_value(params, ["status_filter", "status"]) || "",
      import_job_id: filter_value(params, ["import_job_id"]),
      search: text_filter(params, ["search"]),
      functional_currency:
        text_filter(params, ["functional_currency", "functional_currency_filter"]),
      transaction_currency: text_filter(params, ["transaction_currency", "currency_filter"])
    }
  end

  defp text_filter(params, keys) do
    case filter_value(params, keys) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  def maybe_filter_customer(query, filters) do
    filter_uuid(query, :customer_id, party_id(filters, "customer_id", "customer_filter"))
  end

  def maybe_filter_datetime_range(query, filters, field) do
    filter_datetime_range(
      query,
      field,
      filter_value(filters, ["date_from", "from"]),
      filter_value(filters, ["date_to", "to"])
    )
  end

  def filter_datetime_range(query, field, date_from, date_to) do
    {from, until} = DateRange.utc_bounds(date_from, date_to)
    query = if from, do: where(query, [r], field(r, ^field) >= ^from), else: query
    if until, do: where(query, [r], field(r, ^field) < ^until), else: query
  end

  def filter_import_job(query, id) when id in [nil, ""], do: query

  def filter_import_job(query, id) when is_binary(id),
    do: where(query, [r], fragment("?->>'import_job_id' = ?", r.metadata, ^id))

  def filter_import_job(query, _invalid), do: where(query, false)

  # Purchase orders and vendor credits store UUIDs. Bills, bill payments and
  # expenses can also refer to a vendor by its original source identifier.
  def maybe_filter_vendor(query, filters, :uuid) do
    filter_uuid(query, :vendor_id, party_id(filters, "vendor_id", "vendor_filter"))
  end

  def maybe_filter_vendor(query, filters, :string) do
    case party_id(filters, "vendor_id", "vendor_filter") do
      nil -> query
      id when is_binary(id) -> where(query, [r], r.vendor_id == ^id)
      _ -> where(query, false)
    end
  end

  # Preserve malformed values, including false, so they cannot widen the result.
  defp party_id(filters, key, legacy) do
    Enum.find([filters[key], filters[legacy]], &(&1 not in [nil, ""]))
  end

  def filter_uuid(query, _field, nil), do: query

  def filter_uuid(query, key, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [r], field(r, ^key) == ^uuid)
      :error -> where(query, false)
    end
  end

  def maybe_filter_source(query, filters, keys) do
    source = if is_binary(keys), do: Map.get(filters, keys), else: filter_value(filters, keys)

    case source do
      "" -> query
      nil -> query
      source -> where(query, [r], r.source_system == ^source)
    end
  end

  def filter_value(filters, keys) when is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(filters, key) do
        nil -> nil
        "" -> nil
        value -> value
      end
    end)
  end
end

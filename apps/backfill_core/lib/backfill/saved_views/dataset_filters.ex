# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetFilters do
  @moduledoc "Shared saved-view filters for timestamps, party IDs and source systems."
  alias Backfill.Documents.DateRange
  alias Backfill.Finance.ListFilterSpec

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
      transaction_currency: text_filter(params, ["transaction_currency", "currency_filter"]),
      currency_status: currency_status(params["currency_status"])
    }
  end

  defp currency_status("unresolved"), do: "unresolved"
  defp currency_status(_), do: nil

  defp text_filter(params, keys) do
    case filter_value(params, keys) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp filter_value(filters, keys) when is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(filters, key) do
        nil -> nil
        "" -> nil
        value -> value
      end
    end)
  end

  def equal(query, _field, value) when value in [nil, ""], do: query
  def equal(query, key, value), do: where(query, [r], field(r, ^key) == ^value)

  def search(query, _scope, nil), do: query

  def search(query, scope, search) do
    pattern = "%#{search}%"

    matches =
      Enum.reduce(ListFilterSpec.search_fields(scope), dynamic(false), fn key, acc ->
        dynamic([r], ^acc or ilike(field(r, ^key), ^pattern))
      end)

    where(query, ^matches)
  end

  def filter_date_range(query, field, date_from, date_to) do
    from = DateRange.parse(date_from)
    through = DateRange.parse(date_to)
    query = if from, do: where(query, [r], field(r, ^field) >= ^from), else: query
    if through, do: where(query, [r], field(r, ^field) <= ^through), else: query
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

  # Bills, bill payments and expenses can refer to a vendor by its source identifier.
  def filter_vendor(query, nil), do: query
  def filter_vendor(query, id) when is_binary(id), do: equal(query, :vendor_id, id)
  def filter_vendor(query, _invalid), do: where(query, false)

  def filter_uuid(query, _field, nil), do: query

  def filter_uuid(query, key, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [r], field(r, ^key) == ^uuid)
      :error -> where(query, false)
    end
  end
end

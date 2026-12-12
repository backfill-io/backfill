# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetFilters do
  @moduledoc "Shared saved-view filter aliases and source-system selection."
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

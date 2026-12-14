# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.ListFilters do
  @moduledoc """
  Shared filter primitives for list views.

  Provides status, source, and date-range filter helpers that are identical
  across every entity list page.
  """

  alias Ash.Query

  require Query

  @approval_status_filters %{
    "draft" => :draft,
    "pending_approval" => :pending_approval,
    "approved" => :approved,
    "rejected" => :rejected,
    "void" => :void
  }

  def filter_approval_status(query, value),
    do: equal(query, :approval_status, @approval_status_filters[value])

  def equal(query, _field, value) when value in [nil, ""], do: query
  def equal(query, field, value), do: Query.do_filter(query, [{field, [eq: value]}])

  def import_job(query, value) when value in [nil, ""], do: query
  def import_job(query, value), do: Query.filter(query, metadata["import_job_id"] == ^value)

  def document_search(query, value) when value in [nil, ""], do: query

  def document_search(query, search) do
    pattern = "%#{search}%"
    Query.filter(query, ilike(document_number, ^pattern) or ilike(source_id, ^pattern))
  end

  def payment_or_approval_status(query, value)
      when value in ~w(paid unpaid partially_paid uncollectible),
      do: equal(query, :payment_status, value)

  def payment_or_approval_status(query, value), do: filter_approval_status(query, value)

  def filter_status(query, value) when value in [nil, ""], do: query
  def filter_status(query, status), do: Ash.Query.do_filter(query, status: [eq: status])

  def filter_source(query, value) when value in [nil, ""], do: query
  def filter_source(query, source), do: Ash.Query.do_filter(query, source_system: [eq: source])

  @doc """
  Filters a query by a date range on the given field.

  Accepts `Date` structs, ISO 8601 date strings, `nil`, or `""` for `from`/`to`.
  """
  def filter_date_range(query, _field, from, to) when from in [nil, ""] and to in [nil, ""],
    do: query

  def filter_date_range(query, field, from, to) do
    query
    |> apply_gte(field, parse_date(from))
    |> apply_lte(field, parse_date(to))
  end

  @doc """
  Like `filter_date_range/4` but for DateTime fields.

  Includes the full UTC day through its last microsecond.
  """
  def filter_datetime_range(query, _field, from, to) when from in [nil, ""] and to in [nil, ""],
    do: query

  def filter_datetime_range(query, field, from, to) do
    query
    |> apply_gte(field, to_start_of_day(parse_date(from)))
    |> apply_lte(field, to_end_of_day(parse_date(to)))
  end

  defp parse_date(nil), do: nil
  defp parse_date(""), do: nil
  defp parse_date(%Date{} = date), do: date

  defp parse_date(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp to_start_of_day(nil), do: nil
  defp to_start_of_day(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  defp to_end_of_day(nil), do: nil
  defp to_end_of_day(%Date{} = date), do: DateTime.new!(date, ~T[23:59:59.999999], "Etc/UTC")

  defp apply_gte(query, _field, nil), do: query
  defp apply_gte(query, field, value), do: Ash.Query.do_filter(query, [{field, [gte: value]}])

  defp apply_lte(query, _field, nil), do: query
  defp apply_lte(query, field, value), do: Ash.Query.do_filter(query, [{field, [lte: value]}])
end

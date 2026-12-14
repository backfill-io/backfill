# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.ListFilters do
  @moduledoc """
  Shared filter primitives for list views.

  Provides status, source, and date-range filter helpers that are identical
  across every entity list page.
  """

  alias Ash.Query
  alias Ash.Resource.Info
  alias Backfill.Documents.DateRange

  require Query

  @doc "Resolve a list or dataset status against the resource's allowed atoms."
  def status_value(resource, field, value) when is_binary(value) and value != "" do
    allowed = Info.attribute(resource, field).constraints[:one_of]
    Enum.find(allowed, &(Atom.to_string(&1) == value))
  end

  def status_value(_resource, _field, _value), do: nil

  def filter_enum_status(query, field, value),
    do: equal(query, field, status_value(query.resource, field, value))

  def filter_approval_status(query, value),
    do: filter_enum_status(query, :approval_status, value)

  def equal(query, _field, value) when value in [nil, ""], do: query
  def equal(query, field, value), do: Query.do_filter(query, [{field, [eq: value]}])

  def import_job(query, value) when value in [nil, ""], do: query
  def import_job(query, value), do: Query.filter(query, metadata["import_job_id"] == ^value)

  def document_search(query, value) when value in [nil, ""], do: query

  def document_search(query, search) do
    pattern = "%#{search}%"
    Query.filter(query, ilike(document_number, ^pattern) or ilike(source_id, ^pattern))
  end

  def document_search(query, value, _name_field) when value in [nil, ""], do: query

  def document_search(query, search, name_field) do
    pattern = "%#{search}%"

    Query.filter(
      query,
      ilike(document_number, ^pattern) or ilike(source_id, ^pattern) or
        ilike(^Ash.Expr.ref(name_field), ^pattern)
    )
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
  def filter_date_range(query, field, from, to) do
    query
    |> apply_bound(field, :gte, DateRange.parse(from))
    |> apply_bound(field, :lte, DateRange.parse(to))
  end

  @doc """
  Like `filter_date_range/4` but for DateTime fields.

  Includes the full UTC day by excluding the following midnight.
  """
  def filter_datetime_range(query, field, date_from, date_to) do
    {from, until} = DateRange.utc_bounds(date_from, date_to)

    query
    |> apply_bound(field, :gte, from)
    |> apply_bound(field, :lt, until)
  end

  defp apply_bound(query, _field, _operator, nil), do: query

  defp apply_bound(query, field, operator, value) do
    Query.do_filter(query, [{field, [{operator, value}]}])
  end
end

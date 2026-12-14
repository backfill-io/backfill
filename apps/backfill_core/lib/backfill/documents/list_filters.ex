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
  alias Backfill.Finance.ListFilterSpec
  alias Backfill.Resources.Finance.SalesReceipt

  require Ash.Expr
  require Query

  @doc "Resolve a list or dataset status against the resource's allowed atoms."
  def status_value(SalesReceipt, :approval_status, "closed"), do: :approved
  def status_value(SalesReceipt, :approval_status, "pending"), do: :pending_approval

  def status_value(resource, field, value) when is_atom(value) and not is_nil(value),
    do: status_value(resource, field, Atom.to_string(value))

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

  def search(query, _scope, value) when value in [nil, ""], do: query

  def search(query, scope, search) do
    pattern = "%#{search}%"

    expression =
      Enum.reduce(ListFilterSpec.search_fields(scope), Ash.Expr.expr(false), fn field, acc ->
        Ash.Expr.expr(^acc or ilike(^Ash.Expr.ref(field), ^pattern))
      end)

    Query.filter(query, ^expression)
  end

  def invoice_status(resource, value) do
    case status_value(resource, :payment_status, value) do
      nil -> {:approval_status, status_value(resource, :approval_status, value)}
      status -> {:payment_status, status}
    end
  end

  def payment_or_approval_status(query, value) do
    {field, status} = invoice_status(query.resource, value)
    equal(query, field, status)
  end

  @doc "An application status is displayed only for an approved credit."
  def credit_status(resource, value) do
    case status_value(resource, :application_status, value) do
      nil -> {status_value(resource, :approval_status, value), nil}
      status -> {:approved, status}
    end
  end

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

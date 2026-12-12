# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.CashList do
  @moduledoc "Actor-scoped list and export queries for deposits, bank transfers and payments."

  alias Ash.Query
  alias Backfill.Documents.ListFilters
  alias Backfill.Documents.ListPage
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{BankTransfer, Deposit, Payment}

  require Query

  @deposit_sort_fields %{
    "deposit_date" => :deposit_date,
    "document_number" => :document_number,
    "total_amount" => :total_amount,
    "status" => :status,
    "source_system" => :source_system,
    "inserted_at" => :inserted_at
  }

  def deposits(tenant_id, actor, filters, sort) do
    Deposit
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> ListFilters.document_search(filters[:search])
    |> ListFilters.equal(:deposit_to_account_id, filters[:account])
    |> ListFilters.filter_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:deposit_date, filters[:date_from], filters[:date_to])
    |> ListPage.sort(sort, @deposit_sort_fields, :deposit_date)
  end

  def bank_transfers(tenant_id, actor, filters, {field, direction}) do
    BankTransfer
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> transfer_search(filters[:search])
    |> ListFilters.equal(:from_account_id, filters[:from_acct])
    |> ListFilters.equal(:to_account_id, filters[:to_acct])
    |> ListFilters.filter_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_date_range(:transfer_date, filters[:date_from], filters[:date_to])
    |> sort_bank_transfer(field, direction)
    |> Query.load([:from_account, :to_account])
  end

  def payments(tenant_id, actor, filters, {field, direction}) do
    Payment
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> payment_search(filters[:search])
    |> ListFilters.filter_status(filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> maybe_filter_date_from(filters[:date_from])
    |> maybe_filter_date_to(filters[:date_to])
    |> ListFilters.equal(:customer_id, filters[:customer_id])
    |> ListFilters.import_job(filters[:import_job_id])
    |> sort_payment(field, direction)
  end

  def latest_payment_payloads([], _tenant_id, _actor), do: %{}

  def latest_payment_payloads(payments, tenant_id, actor) do
    document_ids = Enum.map(payments, & &1.id)

    CanonicalVersion
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(
      document_id in ^document_ids and latest == true and
        document_type in ["payment", "finance.payment"]
    )
    |> Ash.read!()
    |> Map.new(fn version -> {version.document_id, version.payload || %{}} end)
  end

  defp transfer_search(query, value) when value in [nil, ""], do: query

  defp transfer_search(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(memo, ^like))
  end

  defp sort_bank_transfer(query, field, dir),
    do: Query.sort(query, [{String.to_existing_atom(field), dir}])

  defp payment_search(query, value) when value in [nil, ""], do: query

  defp payment_search(query, search) do
    like = "%#{search}%"

    Query.filter(
      query,
      ilike(source_id, ^like) or ilike(invoice_id, ^like) or
        ilike(fragment("?::text", customer_id), ^like)
    )
  end

  defp maybe_filter_date_from(query, nil), do: query

  defp maybe_filter_date_from(query, ""), do: query

  defp maybe_filter_date_from(query, date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} ->
        datetime = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
        Query.filter(query, (occurred_at || inserted_at) >= ^datetime)

      _ ->
        query
    end
  end

  defp maybe_filter_date_to(query, nil), do: query

  defp maybe_filter_date_to(query, ""), do: query

  defp maybe_filter_date_to(query, date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} ->
        next_day = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")
        Query.filter(query, (occurred_at || inserted_at) < ^next_day)

      _ ->
        query
    end
  end

  defp sort_payment(query, sort_field, sort_dir) do
    field =
      case sort_field do
        "payment_date" -> :occurred_at
        "amount" -> :amount
        "inserted_at" -> :inserted_at
        _ -> :inserted_at
      end

    Query.sort(query, [{field, sort_dir}])
  rescue
    ArgumentError -> Query.sort(query, [{:inserted_at, :desc}])
  end
end

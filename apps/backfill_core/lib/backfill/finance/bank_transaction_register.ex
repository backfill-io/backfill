# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.BankTransactionRegister do
  @moduledoc "Account transactions and date-scoped status counts for the bank register."

  alias Ash.Query
  alias Backfill.Documents.ListFilters
  alias Backfill.Resources.Finance.BankTransaction

  require Query

  def read(account_id, tenant_id, actor, filters) do
    opts = [tenant: tenant_id, actor: actor, authorize?: true]

    scope =
      BankTransaction
      |> from_date(filters[:date_from])
      |> through_date(filters[:date_to])
      |> Query.for_read(:for_bank_account, %{bank_account_id: account_id}, opts)

    rows =
      scope
      |> status(filters[:status])
      |> ListFilters.equal(:transaction_type, filters[:transaction_type])
      |> filter_id(:customer_id, filters[:customer_id])
      |> filter_id(:vendor_id, filters[:vendor_id])
      |> filter_id(:category_id, filters[:category_id])
      |> search(filters[:search])
      |> sort(filters[:sort_field], filters[:sort_direction])

    counts =
      for status <- BankTransaction.valid_statuses() do
        {status, :count, query: [filter: [status: status]]}
      end

    with {:ok, transactions} <- Ash.read(rows, opts),
         {:ok, status_counts} <- Ash.aggregate(scope, counts, opts) do
      {:ok, transactions, status_counts}
    end
  end

  defp from_date(query, nil), do: query

  defp from_date(query, date) do
    beginning = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    Query.filter(query, posted_at >= ^beginning)
  end

  defp through_date(query, nil), do: query

  defp through_date(query, date) do
    ending = DateTime.new!(date, ~T[23:59:59.999999], "Etc/UTC")
    Query.filter(query, posted_at <= ^ending)
  end

  defp status(query, value) when value in [nil, "", :all, "all"], do: query

  defp status(query, value) do
    case Enum.find(BankTransaction.valid_statuses(), &(value in [&1, Atom.to_string(&1)])) do
      nil -> Query.filter(query, false)
      status -> ListFilters.equal(query, :status, status)
    end
  end

  defp filter_id(query, _field, value) when value in [nil, ""], do: query

  defp filter_id(query, field, value) do
    case Ash.Type.cast_input(:uuid, value) do
      {:ok, id} when field == :category_id ->
        Query.filter(
          query,
          expense_account_id == ^id or revenue_account_id == ^id or transfer_account_id == ^id
        )

      {:ok, id} ->
        ListFilters.equal(query, field, id)

      _ ->
        Query.filter(query, false)
    end
  end

  defp search(query, term) when term in [nil, ""], do: query

  defp search(query, term) do
    Query.filter(
      query,
      fragment(
        "strpos(lower(concat_ws(' ', ?, ?, ?, ?, ?)), lower(?::text))",
        merchant_name,
        description,
        category,
        expense_account_code,
        revenue_account_code,
        ^term
      ) > 0
    )
  end

  # The LiveView orders merchant names using the same Unicode formatter it renders.
  defp sort(query, "merchant", _direction), do: Query.sort(query, id: :asc)

  defp sort(query, field, direction) do
    key =
      case field do
        "amount" -> :amount
        "status" -> :status
        _ -> :posted_at
      end

    Query.sort(query, [{key, if(direction == :asc, do: :asc, else: :desc)}, {:id, :asc}])
  end
end

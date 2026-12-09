# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Banking.CurrencyReconciliation do
  @moduledoc """
  Produces immutable native and functional reconciliation snapshots.

  Statement and book amounts are compared in the bank-account currency. Functional
  values, fees, tolerances, and any FX residual are calculated independently so a
  native match can never be mistaken for a functional-currency match.
  """

  alias Ash.Query
  alias Backfill.Domains.Banking
  alias Backfill.Finance.FxRates
  alias Backfill.Money.Currency
  alias Backfill.Resources.Finance.{BankReconciliation, BankTransaction}

  require Query

  @doc "Opens a feed statement using posted book activity through the statement end."
  def start_statement(account_id, tenant, start_date, end_date, amount, actor) do
    opts = [tenant: tenant.id, actor: actor, authorize?: true]

    with :ok <- BankReconciliation.validate_statement_period(start_date, end_date),
         {:ok, account} <- Banking.get_bank_account(account_id, opts),
         {:ok, balances} <- book_balances(account, start_date, end_date, opts),
         {:ok, snapshot} <-
           snapshot(
             tenant.id,
             account.currency,
             tenant.functional_currency,
             end_date,
             amount,
             balances.ending,
             actor: actor
           ) do
      snapshot
      |> Map.take(Ash.Resource.Info.action(BankReconciliation, :create).accept)
      |> Map.merge(%{
        tenant_id: tenant.id,
        bank_account_id: account.id,
        statement_start_date: start_date,
        statement_end_date: end_date,
        beginning_balance: balances.opening
      })
      |> Banking.create_bank_reconciliation(opts)
    end
  end

  defp book_balances(account, start_date, end_date, opts) do
    opening_at = DateTime.new!(start_date, ~T[00:00:00], "Etc/UTC")
    closing_at = DateTime.new!(Date.add(end_date, 1), ~T[00:00:00], "Etc/UTC")

    query =
      BankTransaction
      |> Query.for_read(:for_bank_account, %{bank_account_id: account.id}, opts)
      |> Query.filter(status in [:posted, :reconciled] and posted_at < ^closing_at)

    opening = Query.filter(BankTransaction, posted_at < ^opening_at)

    mismatch =
      BankTransaction
      |> Query.filter(is_nil(currency) or currency != ^account.currency)
      |> Query.sort(posted_at: :asc, id: :asc)

    aggregates = [
      {:opening, :sum, field: :amount, query: opening, default: Decimal.new(0)},
      {:ending, :sum, field: :amount, default: Decimal.new(0)},
      {:mismatch_id, :first, field: :id, query: mismatch},
      {:mismatch_currency, :first, field: :currency, query: mismatch, include_nil?: true}
    ]

    case Ash.aggregate(query, aggregates, opts) do
      {:ok, %{mismatch_id: nil} = balances} ->
        {:ok, balances}

      {:ok, %{mismatch_id: id, mismatch_currency: currency}} ->
        {:error,
         {:currency_mismatch, %{transaction_id: id, expected: account.currency, got: currency}}}

      error ->
        error
    end
  end

  @spec snapshot(
          String.t(),
          String.t(),
          String.t(),
          Date.t(),
          Decimal.t(),
          Decimal.t(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def snapshot(
        tenant_id,
        statement_currency,
        functional_currency,
        rate_date,
        statement_balance,
        book_balance,
        opts \\ []
      ) do
    statement_currency = Currency.normalize_code!(statement_currency)
    functional_currency = Currency.normalize_code!(functional_currency)
    fee_amount = Keyword.get(opts, :fee_amount, Decimal.new(0))
    statement_tolerance = Keyword.get(opts, :statement_tolerance, Decimal.new(0))
    functional_tolerance = Keyword.get(opts, :functional_tolerance, Decimal.new(0))

    with {:ok, quote} <-
           FxRates.rate_on(
             tenant_id,
             statement_currency,
             functional_currency,
             rate_date,
             Keyword.take(opts, [:actor, :rate_type])
           ) do
      functional_statement =
        Keyword.get_lazy(opts, :functional_statement_balance, fn ->
          convert(statement_balance, quote.rate, functional_currency)
        end)

      functional_book =
        Keyword.get_lazy(opts, :functional_book_balance, fn ->
          convert(book_balance, quote.rate, functional_currency)
        end)

      functional_fee =
        Keyword.get_lazy(opts, :functional_fee_amount, fn ->
          convert(fee_amount, quote.rate, functional_currency)
        end)

      statement_difference =
        statement_balance
        |> Decimal.sub(book_balance)
        |> Decimal.sub(fee_amount)
        |> Currency.round!(statement_currency)

      functional_difference =
        functional_statement
        |> Decimal.sub(functional_book)
        |> Decimal.sub(functional_fee)
        |> Currency.round!(functional_currency)

      expected_functional_difference =
        convert(statement_difference, quote.rate, functional_currency)

      fx_residual =
        functional_difference
        |> Decimal.sub(expected_functional_difference)
        |> Currency.round!(functional_currency)

      {:ok,
       %{
         statement_currency: statement_currency,
         functional_currency: functional_currency,
         fx_rate: quote.rate,
         statement_ending_balance: statement_balance,
         ending_book_balance: book_balance,
         functional_statement_ending_balance: functional_statement,
         functional_ending_book_balance: functional_book,
         difference: statement_difference,
         functional_difference: functional_difference,
         fee_amount: fee_amount,
         functional_fee_amount: functional_fee,
         fx_residual: fx_residual,
         statement_tolerance: statement_tolerance,
         functional_tolerance: functional_tolerance,
         native_balanced?: within?(statement_difference, statement_tolerance),
         functional_balanced?: within?(functional_difference, functional_tolerance),
         fx_balanced?: within?(fx_residual, functional_tolerance),
         rate_source: quote.source,
         rate_effective_date: quote.effective_date,
         rate_record_ids: quote.rate_record_ids
       }}
    end
  end

  @spec balanced?(map()) :: boolean()
  def balanced?(reconciliation) do
    within?(reconciliation.difference || Decimal.new(0), reconciliation.statement_tolerance) and
      within?(
        reconciliation.functional_difference || Decimal.new(0),
        reconciliation.functional_tolerance
      ) and
      within?(reconciliation.fx_residual || Decimal.new(0), reconciliation.functional_tolerance)
  end

  defp convert(amount, rate, currency) do
    amount
    |> Decimal.mult(rate)
    |> Currency.round!(currency)
  end

  defp within?(amount, tolerance),
    do:
      Decimal.compare(Decimal.abs(amount), Decimal.abs(tolerance || Decimal.new(0))) in [
        :lt,
        :eq
      ]
end

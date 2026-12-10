# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Banking.CurrencyReconciliation do
  @moduledoc """
  Produces immutable native and functional reconciliation snapshots.

  Statement and book amounts are compared in the bank-account currency. Functional
  values, fees, tolerances, and any FX residual are calculated independently so a
  native match can never be mistaken for a functional-currency match.
  """

  alias Ash.{Changeset, Query}
  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Resource.Info
  alias Backfill.Banking.Validations.StatementAmount
  alias Backfill.Domains.Banking
  alias Backfill.Finance.FxRates
  alias Backfill.Money.Currency
  alias Backfill.Resources.Finance.{BankAccount, BankReconciliation, BankTransaction}

  require Query

  @doc "Locks the bank account and checks for overlapping statements inside the create or completion action."
  def check_period_available(changeset, opts) do
    opts = Keyword.put(opts, :tenant, changeset.tenant)
    account_id = Changeset.get_attribute(changeset, :bank_account_id)
    start_date = Changeset.get_attribute(changeset, :statement_start_date)
    end_date = Changeset.get_attribute(changeset, :statement_end_date)

    overlap =
      Query.filter(
        BankReconciliation,
        bank_account_id == ^account_id and statement_start_date <= ^end_date and
          statement_end_date >= ^start_date
      )

    # A legacy pair of overlapping drafts may still exist. The first may close;
    # the second cannot create another completed report for the same period.
    overlap =
      if changeset.action_type == :create,
        do: overlap,
        else: Query.filter(overlap, status == "completed")

    with {:ok, _account} <- lock_account(account_id, opts),
         {:ok, false} <- Ash.exists(overlap, opts) do
      changeset
    else
      {:ok, true} ->
        Changeset.add_error(changeset,
          field: :statement_start_date,
          message: "This account already has a reconciliation for this period."
        )

      {:error, error} ->
        Changeset.add_error(changeset, error)
    end
  end

  defp lock_account(account_id, opts) do
    query = BankAccount |> Query.select([:id, :currency]) |> Query.lock(:for_update)
    Banking.get_bank_account(account_id, Keyword.put(opts, :query, query))
  end

  @doc "Opens a feed statement using posted book activity through the statement end."
  def start_statement(account_id, tenant, start_date, end_date, amount, actor) do
    opts = [tenant: tenant.id, actor: actor, authorize?: true]

    with :ok <- BankReconciliation.validate_statement_period(start_date, end_date),
         {:ok, account} <- Banking.get_bank_account(account_id, opts),
         {:ok, amount} <- StatementAmount.cast(amount, account.currency),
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
      |> Map.take(Info.action(BankReconciliation, :create).accept)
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

  @doc "Rechecks the reviewed feed statement and refreshes a changed draft before it can complete."
  def complete_statement(expected, bank_account_id, actor) do
    opts = [tenant: expected.tenant_id, actor: actor, authorize?: true]

    query =
      BankReconciliation
      |> Query.filter(bank_account_id == ^bank_account_id and status == "in_progress")
      |> Query.lock(:for_update)

    Ash.transact(
      BankReconciliation,
      fn ->
        with {:ok, account} <- lock_account(bank_account_id, opts),
             {:ok, statement} <-
               Banking.get_bank_reconciliation(expected.id, Keyword.put(opts, :query, query)),
             {:ok, balances} <-
               book_balances(
                 account,
                 statement.statement_start_date,
                 statement.statement_end_date,
                 opts
               ) do
          finish_or_refresh(statement, expected, account, balances, opts)
        else
          {:error, {:currency_mismatch, _}} ->
            {:error,
             InvalidAttribute.exception(
               field: :statement_currency,
               message:
                 "The posted transactions include a different currency. Review the account before continuing."
             )}

          {:error, error} ->
            {:error, error}
        end
      end,
      tenant: expected.tenant_id
    )
  end

  defp finish_or_refresh(statement, expected, account, balances, opts) do
    cond do
      account.currency != statement.statement_currency ->
        {:error,
         InvalidAttribute.exception(
           field: :statement_currency,
           message: "The bank account currency changed. Review the account before continuing."
         )}

      not same_balances?(statement, balances) ->
        refresh_book_snapshot(statement, balances, opts)

      statement.updated_at != expected.updated_at or not balanced?(statement) ->
        {:review, statement}

      true ->
        with {:ok, completed} <- Banking.complete_bank_reconciliation(statement, %{}, opts),
             do: {:completed, completed}
    end
  end

  defp same_balances?(statement, balances) do
    not is_nil(statement.beginning_balance) and not is_nil(statement.ending_book_balance) and
      Decimal.equal?(statement.beginning_balance, balances.opening) and
      Decimal.equal?(statement.ending_book_balance, balances.ending)
  end

  defp refresh_book_snapshot(statement, balances, opts) do
    with {:ok, updated} <-
           Banking.update_bank_reconciliation(statement, book_snapshot(statement, balances), opts),
         do: {:review, updated}
  end

  defp book_snapshot(statement, balances) do
    # Keep the reviewed exchange rate, fees and functional statement valuation.
    recalculated =
      amounts(
        statement.statement_currency,
        statement.functional_currency,
        statement.fx_rate,
        statement.statement_ending_balance,
        balances.ending,
        fee_amount: statement.fee_amount,
        functional_fee_amount: statement.functional_fee_amount,
        functional_statement_balance: statement.functional_statement_ending_balance,
        statement_tolerance: statement.statement_tolerance,
        functional_tolerance: statement.functional_tolerance
      )

    recalculated
    |> Map.take([
      :ending_book_balance,
      :functional_ending_book_balance,
      :difference,
      :functional_difference,
      :fx_residual
    ])
    |> Map.put(:beginning_balance, balances.opening)
  end

  @doc "Verifies the book snapshot and selected feed transactions inside the final statement write."
  def verify_completed_statement(statement, actor) do
    opts = [tenant: statement.tenant_id, actor: actor, authorize?: true]

    with {:ok, account} <- Banking.get_bank_account(statement.bank_account_id, opts),
         {:ok, balances} <-
           book_balances(
             account,
             statement.statement_start_date,
             statement.statement_end_date,
             opts
           ),
         true <- account.currency == statement.statement_currency and balanced?(statement),
         true <-
           Enum.all?(book_snapshot(statement, balances), fn {field, value} ->
             not is_nil(Map.get(statement, field)) and
               Decimal.equal?(Map.fetch!(statement, field), value)
           end),
         :ok <- verify_selections(statement, opts) do
      {:ok, statement}
    else
      false ->
        {:error,
         InvalidAttribute.exception(
           field: :difference,
           message: "Review the current book balance before completing the statement."
         )}

      {:error, {:currency_mismatch, _}} ->
        {:error,
         InvalidAttribute.exception(
           field: :statement_currency,
           message: "The posted transactions include a different currency."
         )}

      {:error, error} ->
        {:error, error}
    end
  end

  defp verify_selections(statement, opts) do
    ids = statement.reconciled_transaction_ids || []
    from = DateTime.new!(statement.statement_start_date, ~T[00:00:00], "Etc/UTC")
    until = DateTime.new!(Date.add(statement.statement_end_date, 1), ~T[00:00:00], "Etc/UTC")

    selected =
      Query.filter(
        BankTransaction,
        id in ^ids and bank_account_id == ^statement.bank_account_id and status == :reconciled and
          posted_at >= ^from and posted_at < ^until
      )

    with {:ok, count} <- Ash.count(selected, opts) do
      if count == length(ids) and count == statement.transaction_count do
        :ok
      else
        {:error,
         InvalidAttribute.exception(
           field: :reconciled_transaction_ids,
           message: "Review the selected transactions before completing the statement."
         )}
      end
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

    with {:ok, quote} <-
           FxRates.rate_on(
             tenant_id,
             statement_currency,
             functional_currency,
             rate_date,
             Keyword.take(opts, [:actor, :rate_type])
           ) do
      values =
        amounts(
          statement_currency,
          functional_currency,
          quote.rate,
          statement_balance,
          book_balance,
          opts
        )

      {:ok,
       Map.merge(values, %{
         rate_source: quote.source,
         rate_effective_date: quote.effective_date,
         rate_record_ids: quote.rate_record_ids
       })}
    end
  end

  defp amounts(
         statement_currency,
         functional_currency,
         rate,
         statement_balance,
         book_balance,
         opts
       ) do
    fee_amount = Keyword.get(opts, :fee_amount, Decimal.new(0))
    statement_tolerance = Keyword.get(opts, :statement_tolerance, Decimal.new(0))
    functional_tolerance = Keyword.get(opts, :functional_tolerance, Decimal.new(0))

    functional_statement =
      Keyword.get_lazy(opts, :functional_statement_balance, fn ->
        convert(statement_balance, rate, functional_currency)
      end)

    functional_book =
      Keyword.get_lazy(opts, :functional_book_balance, fn ->
        convert(book_balance, rate, functional_currency)
      end)

    functional_fee =
      Keyword.get_lazy(opts, :functional_fee_amount, fn ->
        convert(fee_amount, rate, functional_currency)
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
      convert(statement_difference, rate, functional_currency)

    fx_residual =
      functional_difference
      |> Decimal.sub(expected_functional_difference)
      |> Currency.round!(functional_currency)

    %{
      statement_currency: statement_currency,
      functional_currency: functional_currency,
      fx_rate: rate,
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
      fx_balanced?: within?(fx_residual, functional_tolerance)
    }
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

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Banking.ReconciliationReport do
  @moduledoc "Reads a reconciliation and its statement details for the screen and PDF."

  alias Ash.Query
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.Banking
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Ledger.Reports.Reconciliation, as: LedgerReport
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Money.Currency
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.{Account, BankAccount, BankReconciliation}

  import Ash.Expr, only: [expr: 1]

  require Query

  def list_completed(tenant_id, actor) do
    query =
      visible_reports(tenant_id, actor)
      |> Query.select([
        :id,
        :bank_account_id,
        :gl_account_id,
        :statement_start_date,
        :statement_end_date,
        :statement_currency,
        :statement_ending_balance,
        :completed_at
      ])
      |> Query.calculate(
        :saved_selections,
        :integer,
        expr(length(reconciled_transaction_ids || []))
      )
      |> Query.filter(status == "completed")
      |> Query.sort(completed_at: :desc, id: :asc)

    Banking.list_bank_reconciliations(
      tenant: tenant_id,
      actor: actor,
      authorize?: true,
      query: query
    )
  end

  def read(tenant_id, actor, id) do
    opts = [
      tenant: tenant_id,
      actor: actor,
      authorize?: true,
      query: visible_reports(tenant_id, actor)
    ]

    with {:ok, reconciliation} <- Banking.get_bank_reconciliation(id, opts),
         {:ok, data} <- statement_data(tenant_id, actor, reconciliation) do
      {:ok,
       %{
         id: reconciliation.id,
         draft?: reconciliation.status == "in_progress",
         gl?: is_nil(reconciliation.bank_account_id),
         account_name: data.account.name,
         statement_start_date: reconciliation.statement_start_date,
         statement_end_date: reconciliation.statement_end_date,
         statement_currency: reconciliation.statement_currency,
         statement_balance: data.statement_balance,
         cleared_transactions: data.cleared,
         outstanding_transactions: data.outstanding,
         cleared_total: data.cleared_total,
         missing_count: Map.get(data, :missing_count, 0),
         summary: summary(reconciliation, data),
         difference: data.difference,
         balanced?: balanced?(reconciliation, data.difference),
         adjustment_je_id: reconciliation.adjustment_je_id,
         completed_at: reconciliation.completed_at
       }}
    end
  rescue
    UnresolvedCurrencyError -> {:error, :unresolved_currency}
  end

  defp visible_reports(tenant_id, actor) do
    query = Query.load(BankReconciliation, gl_account: Query.select(Account, [:name, :type]))

    if Permissions.permitted_in_tenant?(actor, tenant_id, "banking:read") do
      Query.load(query, bank_account: Query.select(BankAccount, [:name]))
    else
      Query.filter(query, is_nil(bank_account_id))
    end
  end

  defp statement_data(tenant_id, actor, %{bank_account_id: id} = reconciliation)
       when is_binary(id) do
    case reconciliation.bank_account do
      %{id: ^id} = account -> feed_statement(tenant_id, actor, reconciliation, account)
      _ -> {:error, :missing_account}
    end
  end

  defp statement_data(tenant_id, actor, %{gl_account: %{id: _} = account} = reconciliation) do
    with {:ok, data} <- LedgerReport.generate(tenant_id, actor, reconciliation) do
      {:ok, Map.put(data, :account, account)}
    end
  end

  defp statement_data(_tenant_id, _actor, _reconciliation), do: {:error, :missing_account}

  defp summary(%{bank_account_id: nil, statement_currency: currency}, data) do
    [
      {"Opening Balance", data.opening, currency},
      {"+ Cleared Items", data.cleared_total, currency},
      {"= Cleared Balance", data.cleared_balance, currency},
      {"Statement Balance", data.statement_balance, currency}
    ]
  end

  defp summary(reconciliation, data) do
    native = reconciliation.statement_currency
    functional = reconciliation.functional_currency

    rows = [
      {"Statement Balance", data.statement_balance, native},
      {"Book Balance", reconciliation.ending_book_balance, native},
      {"Fees", reconciliation.fee_amount, native}
    ]

    if native != functional or not Decimal.eq?(reconciliation.fx_residual, 0) or
         not Decimal.eq?(reconciliation.functional_difference, reconciliation.difference || 0) do
      rows ++
        [
          {"Functional Difference (#{functional})", reconciliation.functional_difference,
           functional},
          {"FX Residual (#{functional})", reconciliation.fx_residual, functional}
        ]
    else
      rows
    end
  end

  defp balanced?(_reconciliation, nil), do: nil

  defp balanced?(%{bank_account_id: nil} = statement, difference),
    do: BalanceAdjustment.statement_balanced?(statement, %{difference: difference})

  defp balanced?(reconciliation, _difference),
    do: CurrencyReconciliation.balanced?(reconciliation)

  # Feed reconciliations persist the IDs of selected bank transactions. The
  # amount and memo on each row come from the current transaction record.
  defp feed_statement(tenant_id, actor, reconciliation, account) do
    opts = [actor: actor, authorize?: true, tenant: tenant_id]
    ids = Enum.uniq(reconciliation.reconciled_transaction_ids || [])

    with :ok <- validate_feed_valuation(reconciliation),
         {:ok, transactions} <- cleared_transactions(account.id, ids, opts) do
      cleared = Enum.map(transactions, &report_row/1)
      missing_count = length(ids) - length(cleared)

      {:ok,
       %{
         account: account,
         cleared: cleared,
         outstanding: nil,
         missing_count: missing_count,
         cleared_total: cleared_total(cleared, missing_count, reconciliation.statement_currency),
         statement_balance: reconciliation.statement_ending_balance,
         difference: reconciliation.difference
       }}
    end
  end

  defp validate_feed_valuation(statement) do
    with {:ok, _} <- Currency.normalize_code(statement.statement_currency),
         {:ok, _} <- Currency.normalize_code(statement.functional_currency),
         %Decimal{} <- statement.fx_rate,
         %Decimal{} <- statement.functional_statement_ending_balance,
         %Decimal{} <- statement.functional_ending_book_balance do
      :ok
    else
      _ -> {:error, :missing_feed_valuation}
    end
  end

  defp cleared_transactions(_account_id, [], _opts), do: {:ok, []}

  defp cleared_transactions(account_id, ids, opts) do
    query = [
      filter: [id: [in: ids]],
      select: [:id, :source_id, :posted_at, :description, :merchant_name, :amount, :currency],
      sort: [posted_at: :asc, id: :asc]
    ]

    Banking.list_bank_transactions_for_account(account_id, Keyword.put(opts, :query, query))
  end

  defp report_row(transaction) do
    memo =
      Enum.find(
        [transaction.description, transaction.merchant_name, transaction.source_id],
        &(&1 not in [nil, ""])
      )

    currency =
      case Currency.normalize_code(transaction.currency) do
        {:ok, code} -> code
        {:error, _} -> nil
      end

    %{
      entry_id: transaction.id,
      source_id: transaction.source_id,
      entry_date: DateTime.to_date(transaction.posted_at),
      entry_memo: memo,
      line_memo: nil,
      amount: transaction.amount,
      currency: currency
    }
  end

  defp cleared_total(_cleared, missing_count, _currency) when missing_count > 0, do: nil

  defp cleared_total(cleared, _missing_count, currency) do
    Enum.reduce_while(cleared, Decimal.new(0), fn
      %{currency: ^currency, amount: amount}, total -> {:cont, Decimal.add(total, amount)}
      _, _total -> {:halt, nil}
    end)
  end
end

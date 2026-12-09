# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Reconciliation do
  @moduledoc "Cleared and outstanding GL lines for a reconciliation's full statement period."

  alias Ash.Query
  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.{BankReconciliation, JournalEntry, JournalEntryLine}

  import Ash.Expr, only: [expr: 1]

  require Query

  def generate(tenant_id, actor, %BankReconciliation{} = reconciliation) do
    opts = [tenant: tenant_id, actor: actor, authorize?: true, lazy?: true]

    with :ok <- validate_statement(tenant_id, actor, reconciliation),
         {:ok, %{gl_account: %{type: type}}} <- Ash.load(reconciliation, :gl_account, opts),
         {:ok, entries} <- statement_entries(reconciliation, actor) do
      {:ok, summarize(reconciliation, type, entries)}
    else
      {:ok, _} -> {:error, :missing_gl_account}
      {:error, _} = error -> error
    end
  end

  @doc "Reads the cleared balance and distinct entry counts for the whole GL statement."
  def progress(
        %BankReconciliation{tenant_id: tenant_id, gl_account_id: account_id} = reconciliation,
        %{tenant_id: tenant_id, id: account_id, type: type},
        actor
      ) do
    with :ok <- validate_statement(tenant_id, actor, reconciliation),
         {:ok, totals} <- progress_totals(reconciliation, actor) do
      ensure_resolved!(reconciliation, totals.unresolved_count)
      net = AccountBalance.calculate_balance(type, totals.debits, totals.credits)
      {cleared_balance, difference} = balances(reconciliation, net)

      {:ok,
       %{
         cleared_balance: cleared_balance,
         difference: difference,
         cleared_count: totals.cleared_count,
         total_count: totals.total_count
       }}
    end
  rescue
    UnresolvedCurrencyError -> {:error, :unresolved_currency}
  end

  def progress(_reconciliation, _account, _actor), do: {:error, :missing_gl_account}

  @doc "Returns the entries on a register page that can be cleared on this GL statement."
  def eligible_ids_on_page(%BankReconciliation{} = statement, entry_ids, actor) do
    query =
      statement_query(statement)
      |> Query.filter(id in ^entry_ids)
      |> Query.select([:id])

    with :ok <- validate_statement(statement.tenant_id, actor, statement),
         {:ok, entries} <-
           Ledger.list_journal_entries(
             tenant: statement.tenant_id,
             actor: actor,
             authorize?: true,
             query: query
           ) do
      {:ok, MapSet.new(entries, & &1.id)}
    end
  end

  defp validate_statement(tenant_id, actor, reconciliation) do
    cond do
      reconciliation.tenant_id != tenant_id or
          not Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") ->
        {:error, :forbidden}

      not is_nil(reconciliation.bank_account_id) ->
        {:error, :not_gl_reconciliation}

      is_nil(reconciliation.gl_account_id) ->
        {:error, :missing_gl_account}

      true ->
        :ok
    end
  end

  defp eligible_entry(reconciliation) do
    start_date = reconciliation.statement_start_date
    end_date = reconciliation.statement_end_date
    posted_reversal = expr(status in [:posted, :pending_reversal, :reversed])

    # A later-dated reversal must not erase the original from an earlier statement.
    # If both sides fall within this statement, their amounts already cancel.
    expr(
      entry_date >= ^start_date and entry_date <= ^end_date and
        (is_nil(reverses_entry_id) or exists(reverses_entry, entry_date < ^start_date)) and
        not exists(reversal_entries, ^posted_reversal and entry_date <= ^end_date) and
        (status == :posted or
           (status == :reversed and
              exists(reversal_entries, ^posted_reversal and entry_date > ^end_date)))
    )
  end

  defp resolved_entry_currency do
    expr(
      not is_nil(functional_currency) and currency_conversion_status in [:complete, :not_required]
    )
  end

  defp resolved_line_currency do
    expr(
      not is_nil(functional_currency) and
        (is_nil(debit_amount) or not is_nil(functional_debit_amount)) and
        (is_nil(credit_amount) or not is_nil(functional_credit_amount))
    )
  end

  defp progress_totals(reconciliation, actor) do
    account_id = reconciliation.gl_account_id
    entry = eligible_entry(reconciliation)

    query =
      Query.filter(JournalEntryLine, account_id == ^account_id and exists(journal_entry, ^entry))

    selected_ids = cleared_entry_ids(reconciliation)
    selected = Query.filter(JournalEntryLine, journal_entry_id in ^selected_ids)
    resolved_line = resolved_line_currency()
    resolved_entry = resolved_entry_currency()

    unresolved =
      Query.filter(
        JournalEntryLine,
        not (^resolved_line) or not exists(journal_entry, ^resolved_entry)
      )

    aggregates = [
      {:debits, :sum, field: :functional_debit_amount, query: selected},
      {:credits, :sum, field: :functional_credit_amount, query: selected},
      {:cleared_count, :count, field: :journal_entry_id, uniq?: true, query: selected},
      {:total_count, :count, field: :journal_entry_id, uniq?: true},
      {:unresolved_count, :count, field: :journal_entry_id, uniq?: true, query: unresolved}
    ]

    Ash.aggregate(query, aggregates,
      tenant: reconciliation.tenant_id,
      actor: actor,
      authorize?: true
    )
  end

  defp statement_query(reconciliation) do
    account_id = reconciliation.gl_account_id
    entry = eligible_entry(reconciliation)

    Query.filter(JournalEntry, ^entry and exists(lines, account_id == ^account_id))
  end

  defp statement_entries(reconciliation, actor) do
    query =
      reconciliation
      |> statement_query()
      |> Query.select([:entry_date, :memo])
      |> Query.calculate(:currency_resolved?, :boolean, resolved_entry_currency())
      |> Query.sort([:entry_date, :inserted_at, :id])
      |> Query.load(lines: account_lines(reconciliation.gl_account_id))

    with {:ok, entries} <-
           Ledger.list_journal_entries(
             tenant: reconciliation.tenant_id,
             actor: actor,
             authorize?: true,
             query: query
           ) do
      unresolved_count =
        Enum.count(entries, fn entry ->
          unresolved_currency?(entry) or Enum.any?(entry.lines, &unresolved_currency?/1)
        end)

      ensure_resolved!(reconciliation, unresolved_count)

      {:ok, entries}
    end
  end

  defp account_lines(account_id) do
    JournalEntryLine
    |> Query.filter(account_id == ^account_id)
    |> Query.select([:memo, :functional_debit_amount, :functional_credit_amount])
    |> Query.calculate(:currency_resolved?, :boolean, resolved_line_currency())
    |> Query.sort([:line_number, :id])
  end

  defp unresolved_currency?(record), do: record.calculations.currency_resolved? != true

  defp ensure_resolved!(reconciliation, count) do
    CurrencyResolution.ensure_resolved_count!(
      reconciliation.tenant_id,
      reconciliation.statement_start_date,
      reconciliation.statement_end_date,
      count
    )
  end

  defp statement_line(entry, line, account_type) do
    %{
      entry_id: entry.id,
      entry_date: entry.entry_date,
      entry_memo: entry.memo,
      line_memo: line.memo,
      amount:
        AccountBalance.calculate_balance(
          account_type,
          line.functional_debit_amount,
          line.functional_credit_amount
        )
    }
  end

  defp summarize(reconciliation, account_type, entries) do
    lines =
      for entry <- entries, line <- entry.lines, do: statement_line(entry, line, account_type)

    cleared_ids = MapSet.new(cleared_entry_ids(reconciliation))
    {cleared, outstanding} = Enum.split_with(lines, &MapSet.member?(cleared_ids, &1.entry_id))

    zero = Decimal.new(0)

    cleared_total = Enum.reduce(cleared, zero, &Decimal.add(&1.amount, &2))
    {cleared_balance, difference} = balances(reconciliation, cleared_total)

    %{
      cleared: cleared,
      outstanding: outstanding,
      cleared_total: cleared_total,
      opening: reconciliation.beginning_balance || zero,
      cleared_balance: cleared_balance,
      statement_balance: reconciliation.statement_ending_balance,
      difference: difference
    }
  end

  defp cleared_entry_ids(reconciliation) do
    List.wrap(reconciliation.adjustment_je_id) ++
      (reconciliation.reconciled_transaction_ids || [])
  end

  defp balances(reconciliation, cleared_total) do
    balance = Decimal.add(reconciliation.beginning_balance || 0, cleared_total)
    {balance, Decimal.sub(reconciliation.statement_ending_balance, balance)}
  end
end

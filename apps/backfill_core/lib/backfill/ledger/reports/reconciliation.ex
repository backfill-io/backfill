# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Reconciliation do
  @moduledoc "Cleared and outstanding GL lines for a reconciliation's full statement period."

  alias Ash.Query
  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.{BankReconciliation, JournalEntry, JournalEntryLine}

  import Ash.Expr, only: [expr: 1]

  require Query

  def generate(tenant_id, actor, %BankReconciliation{} = reconciliation) do
    cond do
      reconciliation.tenant_id != tenant_id or
          not Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") ->
        {:error, :forbidden}

      not is_nil(reconciliation.bank_account_id) ->
        {:error, :not_gl_reconciliation}

      is_nil(reconciliation.gl_account_id) ->
        {:error, :missing_gl_account}

      true ->
        opts = [tenant: tenant_id, actor: actor, authorize?: true, lazy?: true]

        with {:ok, %{gl_account: %{type: type}}} <- Ash.load(reconciliation, :gl_account, opts),
             {:ok, entries} <- statement_entries(reconciliation, actor) do
          {:ok, summarize(reconciliation, type, entries)}
        else
          {:ok, _} -> {:error, :missing_gl_account}
          {:error, _} = error -> error
        end
    end
  end

  defp statement_entries(reconciliation, actor) do
    account_id = reconciliation.gl_account_id

    query =
      JournalEntry
      |> Query.filter(
        status == :posted and is_nil(reverses_entry_id) and
          entry_date >= ^reconciliation.statement_start_date and
          entry_date <= ^reconciliation.statement_end_date and
          exists(lines, account_id == ^account_id)
      )
      |> Query.select([:entry_date, :memo])
      |> Query.calculate(
        :currency_resolved?,
        :boolean,
        expr(
          not is_nil(functional_currency) and
            currency_conversion_status in [:complete, :not_required]
        )
      )
      |> Query.sort([:entry_date, :inserted_at, :id])
      |> Query.load(lines: account_lines(account_id))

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

      CurrencyResolution.ensure_resolved_count!(
        reconciliation.tenant_id,
        reconciliation.statement_start_date,
        reconciliation.statement_end_date,
        unresolved_count
      )

      {:ok, entries}
    end
  end

  defp account_lines(account_id) do
    JournalEntryLine
    |> Query.filter(account_id == ^account_id)
    |> Query.select([:memo, :functional_debit_amount, :functional_credit_amount])
    |> Query.calculate(
      :currency_resolved?,
      :boolean,
      expr(
        not is_nil(functional_currency) and
          (is_nil(debit_amount) or not is_nil(functional_debit_amount)) and
          (is_nil(credit_amount) or not is_nil(functional_credit_amount))
      )
    )
    |> Query.sort([:line_number, :id])
  end

  defp unresolved_currency?(record), do: record.calculations.currency_resolved? != true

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

    cleared_ids = MapSet.new(reconciliation.reconciled_transaction_ids || [])

    {cleared, outstanding} =
      Enum.split_with(lines, fn line ->
        line.entry_id == reconciliation.adjustment_je_id or
          MapSet.member?(cleared_ids, line.entry_id)
      end)

    zero = Decimal.new(0)

    cleared_total = Enum.reduce(cleared, zero, &Decimal.add(&1.amount, &2))
    opening = reconciliation.beginning_balance || zero
    cleared_balance = Decimal.add(opening, cleared_total)
    statement_balance = reconciliation.statement_ending_balance

    %{
      cleared: cleared,
      outstanding: outstanding,
      cleared_total: cleared_total,
      opening: opening,
      cleared_balance: cleared_balance,
      statement_balance: statement_balance,
      difference: Decimal.sub(statement_balance, cleared_balance)
    }
  end
end

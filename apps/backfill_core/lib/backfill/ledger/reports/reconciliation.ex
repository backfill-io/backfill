# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Reconciliation do
  @moduledoc "Cleared and outstanding GL lines for a reconciliation's full statement period."

  alias Ash.Query
  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.{BankReconciliation, JournalEntry, JournalEntryLine}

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
        CurrencyResolution.ensure_resolved!(tenant_id, nil, reconciliation.statement_end_date)

        with {:ok, entries} <- statement_entries(reconciliation, actor) do
          {:ok, summarize(reconciliation, entries)}
        end
    end
  end

  defp statement_entries(reconciliation, actor) do
    account_id = reconciliation.gl_account_id

    lines =
      JournalEntryLine
      |> Query.filter(account_id == ^account_id)
      |> Query.select([:memo, :functional_debit_amount, :functional_credit_amount])
      |> Query.sort([:line_number, :id])

    query =
      JournalEntry
      |> Query.filter(
        status == :posted and is_nil(reverses_entry_id) and
          entry_date >= ^reconciliation.statement_start_date and
          entry_date <= ^reconciliation.statement_end_date and
          exists(lines, account_id == ^account_id)
      )
      |> Query.select([:entry_date, :memo])
      |> Query.sort([:entry_date, :inserted_at, :id])
      |> Query.load(lines: lines)

    Ledger.list_journal_entries(
      tenant: reconciliation.tenant_id,
      actor: actor,
      authorize?: true,
      query: query
    )
  end

  defp statement_line(entry, line) do
    %{
      entry_id: entry.id,
      entry_date: entry.entry_date,
      entry_memo: entry.memo,
      line_memo: line.memo,
      amount: Decimal.sub(line.functional_debit_amount || 0, line.functional_credit_amount || 0)
    }
  end

  defp summarize(reconciliation, entries) do
    lines = for entry <- entries, line <- entry.lines, do: statement_line(entry, line)
    cleared_ids = MapSet.new(reconciliation.reconciled_transaction_ids || [])
    {cleared, outstanding} = Enum.split_with(lines, &MapSet.member?(cleared_ids, &1.entry_id))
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

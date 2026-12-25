# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.CurrencyResolution do
  @moduledoc "Fail-closed guard for functional-currency ledger readers."

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{JournalEntry, JournalEntryLine}

  @gl_statuses [:posted, :pending_reversal, :reversed]

  @spec ensure_resolved!(Ecto.UUID.t(), Date.t() | nil, Date.t()) :: :ok
  def ensure_resolved!(tenant_id, start_date \\ nil, end_date) do
    Repo.with_tenant(tenant_id, fn ->
      ensure_resolved_in_context!(tenant_id, start_date, end_date, nil, nil)
    end)
  end

  def ensure_account_resolved!(tenant_id, account_id, start_date, end_date, currency \\ nil) do
    Repo.with_tenant(tenant_id, fn ->
      ensure_resolved_in_context!(tenant_id, start_date, end_date, account_id, currency)
    end)
  end

  @doc "Counts distinct unresolved entries in an Ecto aggregate over [entry, line] bindings."
  def unresolved_entry_count do
    dynamic([e, _l], filter(count(e.id, :distinct), ^unresolved_valuation(nil)))
  end

  @doc "Enforces the currency guard for a reader's count of unresolved journal entries."
  def ensure_resolved_count!(tenant_id, start_date, end_date, entry_count, account_id \\ nil)

  def ensure_resolved_count!(_tenant_id, _start_date, _end_date, 0, _account_id), do: :ok

  def ensure_resolved_count!(tenant_id, start_date, end_date, entry_count, account_id)
      when entry_count > 0 do
    details = [
      tenant_id: tenant_id,
      start_date: start_date,
      end_date: end_date,
      entry_count: entry_count
    ]

    Backfill.Telemetry.currency_event(:legacy_unresolved_journal_entry, Map.new(details))
    raise UnresolvedCurrencyError, [account_id: account_id] ++ details
  end

  @doc "Limits an Explorer query, bound as :entry, to the entries that this guard refuses."
  def filter_unresolved(query) do
    unresolved =
      from(e in JournalEntry,
        join: l in JournalEntryLine,
        on: l.journal_entry_id == e.id and l.tenant_id == e.tenant_id,
        where: e.id == parent_as(:entry).id and e.tenant_id == parent_as(:entry).tenant_id,
        where: e.status in ^@gl_statuses,
        where: ^unresolved_valuation(nil),
        select: 1
      )

    from(e in query, where: exists(unresolved))
  end

  @doc "Whether this guard refuses an entry whose lines are loaded."
  def unresolved?(%{lines: lines} = entry) when is_list(lines) do
    entry.status in @gl_statuses and lines != [] and
      (entry.currency_conversion_status not in [:complete, :not_required] or
         is_nil(entry.functional_currency) or Enum.any?(lines, &unvalued?/1))
  end

  defp unvalued?(line) do
    is_nil(line.functional_currency) or
      (line.debit_amount != nil and is_nil(line.functional_debit_amount)) or
      (line.credit_amount != nil and is_nil(line.functional_credit_amount))
  end

  defp unresolved_valuation(nil) do
    dynamic(
      [e, l],
      is_nil(e.currency_conversion_status) or
        e.currency_conversion_status not in [:complete, :not_required] or
        is_nil(e.functional_currency) or is_nil(l.functional_currency) or
        (not is_nil(l.debit_amount) and is_nil(l.functional_debit_amount)) or
        (not is_nil(l.credit_amount) and is_nil(l.functional_credit_amount))
    )
  end

  defp unresolved_valuation(currency) do
    missing = unresolved_valuation(nil)

    dynamic(
      [e, l],
      ^missing or e.functional_currency != ^currency or l.functional_currency != ^currency
    )
  end

  defp ensure_resolved_in_context!(tenant_id, start_date, end_date, account_id, currency) do
    query =
      from(e in JournalEntry,
        join: l in JournalEntryLine,
        on: l.journal_entry_id == e.id and l.tenant_id == ^tenant_id,
        where: e.tenant_id == ^tenant_id,
        where: e.status in ^@gl_statuses,
        where: e.entry_date <= ^end_date,
        where: ^unresolved_valuation(currency),
        select: e.id
      )

    query =
      if start_date do
        from(e in query, where: e.entry_date >= ^start_date)
      else
        query
      end

    query =
      if account_id, do: from([_, l] in query, where: l.account_id == ^account_id), else: query

    if Repo.exists?(query) do
      count_query = Ecto.Query.exclude(query, :select)
      entry_count = Repo.one(from(e in count_query, select: count(e.id, :distinct)))

      ensure_resolved_count!(tenant_id, start_date, end_date, entry_count, account_id)
    else
      :ok
    end
  end
end

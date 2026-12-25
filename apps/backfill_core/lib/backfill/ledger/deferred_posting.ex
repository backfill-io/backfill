# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.DeferredPosting do
  @moduledoc """
  Reposts an unchanged journal after its accounting period has closed.

  A settlement records a new invoice, bill or credit version. The engine then
  reverses the posted entry and posts its replacement, even when both carry the
  same journal. A reversal moves to the first open date, so an identical
  replacement moves with it and the pair nets to zero. An edit that changes the
  journal still belongs to the closed period and must be rejected.

  The replacement keeps its original dates in `metadata`. If the books reopen,
  its own reversal returns to the accounting date. Reversing it on the deferred
  date would count the document twice in the reopened period.
  """

  alias Backfill.Ledger.PostingPeriod
  alias Backfill.LedgerCI.SemanticHash

  @entry_date "deferred_from"
  @effective_date "deferred_effective_date"

  @doc "Returns the date a policy entry belongs to, before any deferral."
  def accounting_date(entry), do: accounting_dates(entry).entry_date

  @doc "Returns the entry and effective dates of a policy entry, before any deferral."
  def accounting_dates(%{
        lineage_kind: :policy_run,
        metadata: %{@entry_date => entry_date, @effective_date => effective_date}
      }),
      do: %{
        entry_date: Date.from_iso8601!(entry_date),
        effective_date: Date.from_iso8601!(effective_date)
      }

  def accounting_dates(%{entry_date: date} = entry),
    do: %{entry_date: date, effective_date: Map.get(entry, :effective_date) || date}

  @doc """
  Whether two entries post the same journal: the same original dates,
  currencies, accounts, amounts, exchange rates and dimensions.
  """
  def same_journal?(left, right),
    do: accounting_dates(left) == accounting_dates(right) and same_posting?(left, right)

  @doc "Whether two entries have the same accounting effect, whatever their dates."
  def same_posting?(left, right), do: SemanticHash.posting(left) == SemanticHash.posting(right)

  @doc "Moves entry attributes to `date` and retains the dates they replace."
  def defer(attrs, date) do
    original = accounting_dates(attrs)

    metadata =
      Map.merge(attrs[:metadata] || %{}, %{
        @entry_date => Date.to_iso8601(original.entry_date),
        @effective_date => Date.to_iso8601(original.effective_date)
      })

    attrs |> Map.put(:metadata, metadata) |> put_dates(date)
  end

  @doc "Dates replayed policy output like the deferred entry it is compared with."
  def replay_dates(attrs, %{metadata: %{@entry_date => _}} = entry) do
    if accounting_dates(attrs) == accounting_dates(entry),
      do: put_dates(attrs, entry.entry_date),
      else: attrs
  end

  def replay_dates(attrs, _entry), do: attrs

  defp put_dates(attrs, date) do
    Map.merge(attrs, %{
      entry_date: date,
      effective_date: date,
      posting_period: PostingPeriod.for_date(date)
    })
  end
end

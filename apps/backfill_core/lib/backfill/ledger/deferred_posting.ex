# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.DeferredPosting do
  @moduledoc """
  Reposts an unchanged journal after its accounting period has closed.

  A settlement records a new invoice, bill or credit version. The engine then
  reverses the posted entry and posts its replacement, even when both carry the
  same journal. A reversal moves to the first open date, so an identical
  replacement moves with it and the pair nets to zero. An edit that changes the
  journal still belongs to the closed period and must be rejected.

  The replacement keeps its accounting date in `metadata`. If the books reopen,
  its own reversal returns to that date. Reversing it on the deferred date would
  count the document twice in the reopened period.
  """

  alias Backfill.Ledger.PostingPeriod
  alias Backfill.LedgerCI.SemanticHash

  @metadata_key "deferred_from"

  @doc "Returns the date a policy entry belongs to, before any deferral."
  def accounting_date(%{lineage_kind: :policy_run, metadata: %{@metadata_key => date}}),
    do: Date.from_iso8601!(date)

  def accounting_date(entry), do: entry.entry_date

  @doc "Whether policy output repeats an entry's accounting date, accounts, amounts and dimensions."
  def same_journal?(entry, %{entry: %{entry_date: date}, lines: lines}) do
    accounting_date(entry) == date and same_lines?(entry.lines, lines)
  end

  @doc "Whether two sets of lines have the same accounting effect."
  def same_lines?(left, right),
    do: SemanticHash.posting_lines(left) == SemanticHash.posting_lines(right)

  @doc "Moves entry attributes to `date` and retains the accounting date they replace."
  def defer(attrs, date) do
    metadata =
      Map.put(attrs[:metadata] || %{}, @metadata_key, Date.to_iso8601(attrs.entry_date))

    attrs |> Map.put(:metadata, metadata) |> put_dates(date)
  end

  @doc "Dates replayed policy output like the entry it is compared with."
  def replay_dates(
        attrs,
        %{metadata: %{@metadata_key => from}, lineage_kind: :policy_run} = entry
      ) do
    if Date.to_iso8601(attrs.entry_date) == from,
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

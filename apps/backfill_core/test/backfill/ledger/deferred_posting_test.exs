# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.DeferredPostingTest do
  use ExUnit.Case, async: true

  alias Backfill.Ledger.DeferredPosting

  @cash "50000000-0000-0000-0000-000000000001"
  @revenue "50000000-0000-0000-0000-000000000002"

  test "source references and rate evidence do not change a journal" do
    line = %{
      source_version_id: Ecto.UUID.generate(),
      source_line_id: "line",
      exchange_rate_source: "import",
      exchange_rate_date: ~D[2026-01-04]
    }

    assert DeferredPosting.same_journal?(entry(), entry(%{memo: "Edited"}, line))
  end

  for {field, value} <- [
        entry_date: ~D[2026-01-06],
        effective_date: ~D[2026-01-06],
        functional_currency: "EUR",
        primary_transaction_currency: "USD",
        currency_conversion_status: :pending,
        entity_id: "80000000-0000-0000-0000-000000000001",
        dimensions: %{"region" => "west"}
      ] do
    test "a different entry #{field} changes the journal" do
      changed = entry(%{unquote(field) => unquote(Macro.escape(value))})
      refute DeferredPosting.same_journal?(entry(), changed)
    end
  end

  for {field, value} <- [
        account_id: "50000000-0000-0000-0000-000000000003",
        exchange_rate: Decimal.new("1.1004"),
        valuation_basis: :historical,
        class_id: "80000000-0000-0000-0000-000000000002",
        location_id: "80000000-0000-0000-0000-000000000003",
        dimensions: %{"region" => "west"}
      ] do
    test "a different line #{field} changes the journal even when amounts match" do
      changed = entry(%{}, %{unquote(field) => unquote(Macro.escape(value))})
      refute DeferredPosting.same_journal?(entry(), changed)
    end
  end

  test "a deferred entry keeps both of its original dates" do
    original = entry(%{effective_date: ~D[2026-01-20]})
    deferred = DeferredPosting.defer(original, ~D[2026-02-01])

    assert deferred.entry_date == ~D[2026-02-01]
    assert deferred.effective_date == ~D[2026-02-01]
    assert deferred.posting_period == "2026-02"
    assert DeferredPosting.accounting_date(deferred) == ~D[2026-01-05]
    assert DeferredPosting.same_journal?(deferred, original)
    refute DeferredPosting.same_journal?(deferred, entry())

    assert Map.take(
             DeferredPosting.replay_dates(original, deferred),
             [:entry_date, :effective_date, :posting_period]
           ) == Map.take(deferred, [:entry_date, :effective_date, :posting_period])

    assert DeferredPosting.replay_dates(entry(), deferred) == entry()
    assert DeferredPosting.replay_dates(original, original) == original
  end

  defp entry(attrs \\ %{}, line \\ %{}) do
    Map.merge(
      %{
        lineage_kind: :policy_run,
        metadata: %{},
        entry_date: ~D[2026-01-05],
        effective_date: ~D[2026-01-05],
        posting_period: "2026-01",
        functional_currency: "USD",
        primary_transaction_currency: "EUR",
        currency_conversion_status: :complete,
        dimensions: %{},
        lines: [
          Map.merge(line(@cash, Decimal.new("11.00"), nil), line),
          line(@revenue, nil, Decimal.new("11.00"))
        ]
      },
      attrs
    )
  end

  defp line(account_id, debit, credit) do
    %{
      account_id: account_id,
      debit_amount: debit,
      credit_amount: credit,
      functional_currency: "USD",
      functional_debit_amount: debit,
      functional_credit_amount: credit,
      transaction_currency: "EUR",
      exchange_rate: Decimal.new("1.1000"),
      valuation_basis: :current,
      dimensions: %{}
    }
  end
end

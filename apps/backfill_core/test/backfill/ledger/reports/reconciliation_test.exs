# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.ReconciliationTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Ledger.JournalEntryReversal
  alias Backfill.Ledger.ReconciliationOpening
  alias Backfill.Ledger.Reports.Reconciliation
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Repo
  alias Backfill.Resources.Finance.BankReconciliation
  alias Backfill.TenantsFixtures

  import Ecto.Query, only: [from: 2]

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    cash = account!(tenant, "Cash", "asset")
    offset_account = account!(tenant, "Revenue", "revenue")

    %{
      tenant: tenant,
      actor: Actor.for_api_client(tenant, scopes: ["finance:read"]),
      cash: cash,
      offset_account: offset_account
    }
  end

  test "includes every eligible line and its functional amount through the statement end", ctx do
    debits =
      for i <- 1..201, do: %{account_id: ctx.cash.id, debit_amount: 1, memo: "Cash line #{i}"}

    batch =
      entry!(
        ctx,
        ~D[2025-01-01],
        debits ++ [%{account_id: ctx.offset_account.id, credit_amount: 201}]
      )

    credit_lines = [
      %{account_id: ctx.cash.id, credit_amount: 4},
      %{account_id: ctx.offset_account.id, debit_amount: 4}
    ]

    credit = entry!(ctx, ~D[2025-01-31], credit_lines)
    outstanding = entry!(ctx, ~D[2025-01-31], credit_lines)

    for date <- [~D[2024-12-31], ~D[2025-02-01]], do: entry!(ctx, date, credit_lines)

    for status <- [:draft, :pending_reversal],
        do: entry!(ctx, ~D[2025-01-15], credit_lines, %{status: status})

    cancelled = entry!(ctx, ~D[2025-01-15], credit_lines)
    reverse!(ctx, cancelled, ~D[2025-01-15])

    reconciliation =
      Banking.update_bank_reconciliation!(
        reconciliation!(ctx),
        %{reconciled_transaction_ids: [batch.id, credit.id]},
        tenant: ctx.tenant.id
      )

    assert {:ok, report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, reconciliation)
    assert length(report.cleared) == 202

    assert Enum.map(Enum.take(report.cleared, 201), & &1.line_memo) ==
             Enum.map(1..201, &"Cash line #{&1}")

    assert List.last(report.cleared).entry_id == credit.id
    assert Decimal.equal?(List.last(report.cleared).amount, "-4")
    assert Enum.map(report.outstanding, & &1.entry_id) == [outstanding.id]
    assert Decimal.equal?(report.opening, "10")
    assert Decimal.equal?(report.cleared_total, "197")
    assert Decimal.equal?(report.cleared_balance, "207")
    assert Decimal.equal?(report.statement_balance, "220")
    assert Decimal.equal?(report.difference, "13")

    Backfill.Repo.clear_tenant()
    assert {:ok, progress} = Reconciliation.progress(reconciliation, ctx.cash, ctx.actor)
    assert progress.cleared_count == 2
    assert progress.total_count == 3
    assert Decimal.equal?(progress.cleared_balance, report.cleared_balance)
    assert Decimal.equal?(progress.difference, report.difference)

    updated =
      Banking.remove_reconciled_transaction!(reconciliation, batch.id, tenant: ctx.tenant.id)

    assert {:ok, progress} = Reconciliation.progress(updated, ctx.cash, ctx.actor)
    assert progress.cleared_count == 1
    assert progress.total_count == 3
    assert Decimal.equal?(progress.cleared_balance, 6)
    assert Decimal.equal?(progress.difference, 214)
  end

  test "the report and register use the effective side of a reversal in each month's statement",
       ctx do
    lines = [
      %{account_id: ctx.cash.id, debit_amount: 25},
      %{account_id: ctx.offset_account.id, credit_amount: 25}
    ]

    december = entry!(ctx, ~D[2024-12-31], lines)
    january_reversal = reverse!(ctx, december, ~D[2025-01-01])
    cancelled = entry!(ctx, ~D[2025-01-02], lines)
    same_month_reversal = reverse!(ctx, cancelled, ~D[2025-01-30])
    january_charge = entry!(ctx, ~D[2025-01-31], lines)
    opts = writer_opts(ctx)

    statement =
      ctx.tenant
      |> reconciliation!(ctx.cash, 10, 35)
      |> Banking.add_reconciled_transaction!(january_charge.id, opts)
      |> Banking.complete_bank_reconciliation!(opts)

    assert {:ok, original_report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)
    february_reversal = reverse!(ctx, january_charge, ~D[2025-02-01])
    assert {:ok, ^original_report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)

    assert [%{entry_id: charge_id, amount: charge_amount}] = original_report.cleared
    assert charge_id == january_charge.id
    assert Decimal.equal?(charge_amount, 25)
    assert [%{entry_id: reversal_id, amount: reversed_amount}] = original_report.outstanding
    assert reversal_id == january_reversal.id
    assert Decimal.equal?(reversed_amount, -25)

    assert {:ok, progress} = Reconciliation.progress(statement, ctx.cash, ctx.actor)
    assert progress.cleared_count == 1
    assert progress.total_count == 2
    assert Decimal.equal?(progress.cleared_balance, 35)
    assert Decimal.equal?(progress.difference, original_report.difference)

    page = [
      december,
      january_reversal,
      cancelled,
      same_month_reversal,
      january_charge,
      february_reversal
    ]

    assert {:ok, ids} =
             Reconciliation.eligible_ids_on_page(statement, Enum.map(page, & &1.id), ctx.actor)

    assert ids == MapSet.new([january_reversal.id, january_charge.id])
  end

  test "a backdated reversal of a cleared January deposit is available in February", ctx do
    opts = writer_opts(ctx)

    deposit =
      entry!(ctx, ~D[2025-01-15], [
        %{account_id: ctx.cash.id, debit_amount: 25},
        %{account_id: ctx.offset_account.id, credit_amount: 25}
      ])

    january =
      ctx.tenant
      |> reconciliation!(ctx.cash, 0, 25)
      |> Banking.add_reconciled_transaction!(deposit.id, opts)
      |> Banking.complete_bank_reconciliation!(opts)

    assert {:ok, january_report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, january)
    assert Enum.map(january_report.cleared, & &1.entry_id) == [deposit.id]
    assert Decimal.equal?(january_report.difference, 0)

    {:ok, attrs} =
      ReconciliationOpening.snapshot(
        ctx.tenant,
        ctx.cash,
        ctx.actor,
        ~D[2025-02-01],
        ~D[2025-02-28],
        Decimal.new(0)
      )

    february = Banking.create_gl_reconciliation!(attrs, opts)
    reversal = reverse!(ctx, deposit, ~D[2025-01-31])

    assert {:ok, ^january_report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, january)

    assert {:ok, ids} =
             Reconciliation.eligible_ids_on_page(february, [deposit.id, reversal.id], ctx.actor)

    assert ids == MapSet.new([reversal.id])

    february = Banking.add_reconciled_transaction!(february, reversal.id, opts)
    assert {:ok, report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, february)
    assert [%{entry_id: id, amount: amount}] = report.cleared
    assert id == reversal.id
    assert Decimal.equal?(amount, -25)
    assert Decimal.equal?(report.difference, 0)
  end

  test "pairs posted reversals from the start of the statement period", ctx do
    december =
      entry!(ctx, ~D[2024-12-31], [
        %{account_id: ctx.cash.id, debit_amount: 100},
        %{account_id: ctx.offset_account.id, credit_amount: 100}
      ])

    january = reconciliation!(ctx.tenant, ctx.cash, 100, 0)
    first = reverse!(ctx, december, ~D[2025-01-02])
    second = reverse!(ctx, first, ~D[2025-01-03])
    assert {:ok, %{outstanding: []}} = Reconciliation.generate(ctx.tenant.id, ctx.actor, january)

    third = reverse!(ctx, second, ~D[2025-01-04])

    assert {:ok, ids} =
             Reconciliation.eligible_ids_on_page(
               january,
               [first.id, second.id, third.id],
               ctx.actor
             )

    assert ids == MapSet.new([third.id])
    opts = writer_opts(ctx)

    completed =
      january
      |> Banking.add_reconciled_transaction!(third.id, opts)
      |> Banking.complete_bank_reconciliation!(opts)

    assert {:ok, report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, completed)
    assert [%{entry_id: id, amount: amount}] = report.cleared
    assert id == third.id
    assert Decimal.equal?(amount, -100)
    assert Decimal.equal?(report.difference, 0)

    # A backdated fourth reversal belongs to the next open statement.
    fourth = reverse!(ctx, third, ~D[2025-01-05])
    assert {:ok, ^report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, completed)

    assert {:ok, february} =
             ReconciliationOpening.start_statement(
               ctx.tenant,
               ctx.cash,
               opts[:actor],
               ~D[2025-02-01],
               ~D[2025-02-28],
               100
             )

    assert february.carried_forward_entry_ids == [fourth.id]
  end

  test "carries only the unmatched posting from a reversal chain between statements", ctx do
    opts = writer_opts(ctx)

    ctx.tenant
    |> reconciliation!(ctx.cash, 0, 0)
    |> Banking.complete_bank_reconciliation!(opts)

    deposit =
      entry!(ctx, ~D[2025-02-03], [
        %{account_id: ctx.cash.id, debit_amount: 100},
        %{account_id: ctx.offset_account.id, credit_amount: 100}
      ])

    last =
      Enum.reduce(1..4, deposit, fn day, entry ->
        reverse!(ctx, entry, Date.add(deposit.entry_date, day))
      end)

    assert {:ok, march} =
             ReconciliationOpening.start_statement(
               ctx.tenant,
               ctx.cash,
               opts[:actor],
               ~D[2025-03-01],
               ~D[2025-03-31],
               100
             )

    assert march.carried_forward_entry_ids == [last.id]
    assert {:ok, page} = Reconciliation.carried_entries(march, ctx.cash, ctx.actor, 1, 10)
    assert [%{entry_id: id, amount: amount}] = page.entries
    assert id == last.id
    assert Decimal.equal?(amount, 100)
  end

  test "a later draft reversal preserves a January outstanding entry when February opens", ctx do
    opts = writer_opts(ctx)

    original =
      entry!(ctx, ~D[2025-01-31], [
        %{account_id: ctx.cash.id, debit_amount: 25},
        %{account_id: ctx.offset_account.id, credit_amount: 25}
      ])

    january =
      ctx.tenant
      |> reconciliation!(ctx.cash, 0, 0)
      |> Banking.complete_bank_reconciliation!(opts)

    assert {:ok, january_report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, january)
    assert Enum.map(january_report.outstanding, & &1.entry_id) == [original.id]

    draft = reversal_entry!(ctx, original, ~D[2025-02-01], :draft)
    pending = Ledger.mark_pending_reversal_journal_entry!(original, opts)
    assert {:ok, ^january_report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, january)

    assert {:ok, attrs} =
             ReconciliationOpening.snapshot(
               ctx.tenant,
               ctx.cash,
               ctx.actor,
               ~D[2025-02-01],
               ~D[2025-02-28],
               Decimal.new(0)
             )

    february = Banking.create_gl_reconciliation!(attrs, opts)
    assert february.carried_forward_entry_ids == [original.id]
    assert {:ok, %{total_count: 1}} = Reconciliation.progress(february, ctx.cash, ctx.actor)

    Ledger.post_journal_entry!(draft, opts)
    Ledger.mark_reversed_journal_entry!(pending, opts)
    assert {:ok, ^january_report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, january)

    selected =
      february
      |> Banking.add_reconciled_transaction!(original.id, opts)
      |> Banking.add_reconciled_transaction!(draft.id, opts)

    assert {:ok, progress} = Reconciliation.progress(selected, ctx.cash, ctx.actor)
    assert progress.cleared_count == 2
    assert Decimal.equal?(progress.cleared_balance, 0)
    assert {:ok, report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, selected)
    assert Enum.map(report.cleared, & &1.entry_id) == [original.id, draft.id]
    assert Decimal.equal?(report.difference, 0)
  end

  test "a same-period draft reversal cancels its original only when posted", ctx do
    statement = reconciliation!(ctx)

    original =
      entry!(ctx, ~D[2025-01-03], [
        %{account_id: ctx.cash.id, debit_amount: 12},
        %{account_id: ctx.offset_account.id, credit_amount: 12}
      ])

    draft = reversal_entry!(ctx, original, ~D[2025-01-20], :draft)
    pending = Ledger.mark_pending_reversal_journal_entry!(original, tenant: ctx.tenant.id)
    assert {:ok, report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)
    assert Enum.map(report.outstanding, & &1.entry_id) == [original.id]

    Ledger.post_journal_entry!(draft, tenant: ctx.tenant.id)
    Ledger.mark_reversed_journal_entry!(pending, tenant: ctx.tenant.id)

    assert {:ok, %{outstanding: []}} =
             Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)
  end

  test "a credit card payment reduces the balance and its completion adjustment clears once",
       ctx do
    card = account!(ctx.tenant, "Card", "liability")

    charge =
      entry!(ctx, ~D[2025-01-02], [
        %{account_id: card.id, credit_amount: 25},
        %{account_id: ctx.cash.id, debit_amount: 25}
      ])

    payment =
      entry!(ctx, ~D[2025-01-08], [
        %{account_id: card.id, debit_amount: 5},
        %{account_id: ctx.cash.id, credit_amount: 5}
      ])

    adjustment =
      entry!(ctx, ~D[2025-01-31], [
        %{account_id: card.id, credit_amount: 10},
        %{account_id: ctx.offset_account.id, debit_amount: 10}
      ])

    completed =
      ctx.tenant
      |> reconciliation!(card, 100, 130)
      |> Banking.update_bank_reconciliation!(
        %{reconciled_transaction_ids: [charge.id, payment.id]},
        tenant: ctx.tenant.id
      )
      |> Banking.complete_bank_reconciliation!(
        %{adjustment_je_id: adjustment.id},
        writer_opts(ctx)
      )

    # Older statements may contain their adjustment in both persisted fields.
    also_selected = %{
      completed
      | reconciled_transaction_ids: [adjustment.id | completed.reconciled_transaction_ids]
    }

    for reconciliation <- [completed, also_selected] do
      assert {:ok, report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, reconciliation)
      assert report.outstanding == []
      assert Enum.map(report.cleared, & &1.entry_id) == [charge.id, payment.id, adjustment.id]
      assert Enum.map(report.cleared, &Decimal.to_integer(&1.amount)) == [25, -5, 10]
      assert Decimal.equal?(report.cleared_total, 30)
      assert Decimal.equal?(report.cleared_balance, 130)
      assert Decimal.equal?(report.difference, 0)

      assert {:ok, progress} = Reconciliation.progress(reconciliation, card, ctx.actor)
      assert Decimal.equal?(progress.cleared_balance, 130)
      assert progress.cleared_count == 3
    end
  end

  test "confirming a stale adjustment leaves the statement open and the ledger unchanged", ctx do
    %{tenant: tenant, cash: cash} = ctx
    statement = reconciliation!(ctx)

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    read_opts = [tenant: tenant.id, actor: actor]

    entry =
      entry!(ctx, ~D[2025-01-20], [
        %{account_id: cash.id, debit_amount: 20},
        %{account_id: ctx.offset_account.id, credit_amount: 20}
      ])

    assert {:ok, reviewed} = Reconciliation.progress(statement, cash, actor)
    assert Decimal.equal?(reviewed.difference, 210)
    Banking.add_reconciled_transaction!(statement, entry.id, read_opts)

    assert {:ok, {:balance_changed, current}} =
             BalanceAdjustment.complete_reconciliation(
               tenant,
               cash,
               statement,
               reviewed.difference,
               actor: actor
             )

    assert current.id == statement.id
    assert current.reconciled_transaction_ids == [entry.id]
    assert {:ok, refreshed} = Reconciliation.progress(current, cash, actor)
    assert Decimal.equal?(refreshed.difference, 190)

    persisted = Banking.get_bank_reconciliation!(statement.id, read_opts)
    assert persisted.status == "in_progress"
    assert is_nil(persisted.adjustment_je_id)
    assert Enum.map(Ledger.list_journal_entries!(read_opts), & &1.id) == [entry.id]
  end

  test "register badges use historical eligibility for legacy saved IDs on the current page",
       ctx do
    opts = writer_opts(ctx)

    lines = [
      %{account_id: ctx.cash.id, debit_amount: 10},
      %{account_id: ctx.offset_account.id, credit_amount: 10}
    ]

    reversed_before = entry!(ctx, ~D[2025-01-15], lines)
    reversed_after = entry!(ctx, ~D[2025-01-16], lines)
    outside_page = entry!(ctx, ~D[2025-01-17], lines)
    reverse!(ctx, reversed_before, ~D[2025-01-18])

    completed =
      ctx.tenant
      |> reconciliation!(ctx.cash, 0, 20)
      |> Banking.add_reconciled_transaction!(reversed_after.id, opts)
      |> Banking.add_reconciled_transaction!(outside_page.id, opts)
      |> Banking.complete_bank_reconciliation!(opts)

    # Older versions saved selected journals that had already been reversed.
    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.update_all(from(s in BankReconciliation, where: s.id == ^completed.id),
        set: [
          reconciled_transaction_ids: [reversed_before.id | completed.reconciled_transaction_ids]
        ]
      )
    end)

    reverse!(ctx, reversed_after, ~D[2025-01-19])
    assert {:ok, report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, completed.id)

    assert Enum.map(report.cleared_transactions, & &1.entry_id) == [
             reversed_after.id,
             outside_page.id
           ]

    assert {:ok, ids} =
             Reconciliation.previously_cleared_ids_on_page(
               ctx.cash,
               [reversed_before.id, reversed_after.id],
               ctx.actor
             )

    assert ids == MapSet.new([reversed_after.id])
  end

  test "completion without an adjustment rechecks the cleared balance and posts no journal",
       ctx do
    %{tenant: tenant, cash: cash} = ctx
    statement = reconciliation!(ctx)
    actor = Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write"])
    opts = [tenant: tenant.id, actor: actor]

    entry =
      entry!(ctx, ~D[2025-01-20], [
        %{account_id: cash.id, debit_amount: 210},
        %{account_id: ctx.offset_account.id, credit_amount: 210}
      ])

    selected = Banking.add_reconciled_transaction!(statement, entry.id, opts)
    assert {:ok, progress} = Reconciliation.progress(selected, cash, actor)
    assert BalanceAdjustment.statement_balanced?(selected, progress)
    Banking.remove_reconciled_transaction!(selected, entry.id, opts)

    complete = fn reviewed ->
      BalanceAdjustment.complete_reconciliation(
        tenant,
        cash,
        reviewed,
        :without_adjustment,
        opts
      )
    end

    assert {:ok, {:balance_changed, current}} = complete.(selected)
    assert current.status == "in_progress"
    reviewed = Banking.add_reconciled_transaction!(current, entry.id, opts)
    assert {:ok, %{status: "completed", adjustment_je_id: nil}} = complete.(reviewed)
    assert Enum.map(Ledger.list_journal_entries!(opts), & &1.id) == [entry.id]
  end

  test "refuses a foreign reconciliation, an unauthorized actor, or a bank-feed reconciliation",
       ctx do
    %{tenant: tenant} = ctx
    reconciliation = reconciliation!(ctx)
    other = TenantsFixtures.tenant_fixture()

    for actor <- [
          nil,
          Actor.for_api_client(tenant, scopes: ["banking:read"]),
          Actor.for_api_client(other, scopes: ["finance:read"])
        ] do
      assert {:error, :forbidden} = Reconciliation.generate(tenant.id, actor, reconciliation)
      assert {:error, :forbidden} = Reconciliation.progress(reconciliation, ctx.cash, actor)
    end

    assert {:error, :forbidden} =
             Reconciliation.generate(
               other.id,
               Actor.for_api_client(other, scopes: ["finance:read"]),
               reconciliation
             )

    assert {:error, :not_gl_reconciliation} =
             Reconciliation.generate(tenant.id, ctx.actor, %{
               reconciliation
               | bank_account_id: Ash.UUID.generate()
             })

    assert {:error, :missing_gl_account} =
             Reconciliation.generate(tenant.id, ctx.actor, %{reconciliation | gl_account_id: nil})
  end

  test "an unresolved eligible entry prevents a report for the requested dates", ctx do
    statement = reconciliation!(ctx)

    entry!(
      ctx,
      ~D[2025-01-05],
      [
        %{account_id: ctx.cash.id, debit_amount: 10},
        %{account_id: ctx.offset_account.id, credit_amount: 10}
      ],
      %{currency: "EUR"}
    )

    error =
      assert_raise UnresolvedCurrencyError, fn ->
        Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)
      end

    assert error.entry_count == 1

    assert {:error, :unresolved_currency} =
             Reconciliation.progress(statement, ctx.cash, ctx.actor)

    assert error.start_date == statement.statement_start_date
    assert error.end_date == statement.statement_end_date
  end

  test "the USD report totals the functional amount of a converted EUR deposit", ctx do
    statement = reconciliation!(ctx.tenant, ctx.cash, 10, 22)
    entry = converted_deposit!(ctx, ~D[2025-01-05], "USD", "USD")

    selected = Banking.add_reconciled_transaction!(statement, entry.id, tenant: ctx.tenant.id)
    assert {:ok, report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, selected.id)
    assert report.statement_currency == "USD"
    assert Decimal.equal?(report.cleared_total, 12)
    assert Decimal.equal?(report.statement_balance, 22)
    assert Decimal.equal?(report.difference, 0)

    assert {:ok, progress} = Reconciliation.progress(selected, ctx.cash, ctx.actor)
    assert Decimal.equal?(progress.cleared_balance, 22)
  end

  for {journal, line} <- [{"GBP", "GBP"}, {"GBP", "USD"}, {"USD", "GBP"}] do
    test "the first USD statement rejects an opening from a #{journal} journal and #{line} line",
         ctx do
      converted_deposit!(ctx, ~D[2024-12-31], unquote(journal), unquote(line))
      opts = writer_opts(ctx)

      assert {:error, :unresolved_currency} =
               ReconciliationOpening.start_statement(
                 ctx.tenant,
                 ctx.cash,
                 opts[:actor],
                 ~D[2025-01-01],
                 ~D[2025-01-31],
                 12
               )

      assert [] == Banking.list_gl_reconciliations_for_account!(ctx.cash.id, opts)
    end
  end

  for {header_currency, line_currency} <- [{"EUR", "USD"}, {"USD", "EUR"}] do
    test "a USD statement refuses totals for a #{header_currency} journal with a #{line_currency} account line",
         ctx do
      statement = reconciliation!(ctx.tenant, ctx.cash, 10, 22)

      # Posted after the statement opens, so this earlier deposit is also shown on the carried page.
      entry =
        converted_deposit!(ctx, ~D[2024-12-31], unquote(header_currency), unquote(line_currency))

      selected = Banking.add_reconciled_transaction!(statement, entry.id, tenant: ctx.tenant.id)

      assert {:error, :unresolved_currency} =
               ReconciliationReport.read(ctx.tenant.id, ctx.actor, selected.id)

      assert {:error, :unresolved_currency} =
               Reconciliation.progress(selected, ctx.cash, ctx.actor)

      assert {:error, :unresolved_currency} =
               Reconciliation.carried_entries(selected, ctx.cash, ctx.actor, 1, 10)
    end
  end

  test "GL balances require the statement and functional currency to agree even without entries",
       ctx do
    statement = %{reconciliation!(ctx) | functional_currency: "EUR"}

    assert {:error, :unresolved_currency} =
             Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)

    assert {:error, :unresolved_currency} =
             Reconciliation.progress(statement, ctx.cash, ctx.actor)
  end

  test "only the selected account's eligible lines affect the currency guard", ctx do
    selected_lines = [
      %{account_id: ctx.cash.id, debit_amount: 10},
      %{account_id: ctx.offset_account.id, credit_amount: 10}
    ]

    for date <- [~D[2024-12-31], ~D[2025-02-01]] do
      entry!(ctx, date, selected_lines, %{currency: "EUR"})
    end

    statement = reconciliation!(ctx)

    for status <- [:draft, :pending_reversal, :reversed] do
      entry!(ctx, ~D[2025-01-15], selected_lines, %{status: status, currency: "EUR"})
    end

    other_account = account!(ctx.tenant, "Other bank", "asset")

    entry!(
      ctx,
      ~D[2025-01-15],
      [
        %{account_id: other_account.id, debit_amount: 10},
        %{account_id: ctx.offset_account.id, credit_amount: 10}
      ],
      %{currency: "EUR"}
    )

    # The other side of this eligible entry has no functional valuation.
    selected =
      entry!(
        ctx,
        ~D[2025-01-31],
        [
          %{
            account_id: ctx.cash.id,
            debit_amount: 10,
            functional_debit_amount: 10,
            functional_currency: "USD"
          },
          %{account_id: ctx.offset_account.id, credit_amount: 10}
        ],
        %{
          functional_currency: "USD",
          currency_schema_version: 1,
          currency_conversion_status: :complete
        }
      )

    cancelled = entry!(ctx, ~D[2025-01-30], selected_lines, %{currency: "EUR", status: :reversed})

    entry!(
      ctx,
      ~D[2025-01-31],
      [
        %{account_id: ctx.cash.id, credit_amount: 10},
        %{account_id: ctx.offset_account.id, debit_amount: 10}
      ],
      %{currency: "EUR", reverses_entry_id: cancelled.id}
    )

    assert {:ok, report} = Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)
    assert [%{entry_id: id, amount: amount}] = report.outstanding
    assert id == selected.id
    assert Decimal.equal?(amount, "10")

    assert {:ok, %{cleared_count: 0, total_count: 1}} =
             Reconciliation.progress(statement, ctx.cash, ctx.actor)
  end

  test "a resolved entry header cannot hide an incomplete selected line", ctx do
    statement = reconciliation!(ctx)

    header = %{
      functional_currency: "USD",
      currency_schema_version: 1,
      currency_conversion_status: :complete
    }

    for line <- [
          %{debit_amount: 2, functional_currency: "USD"},
          %{credit_amount: 2, functional_currency: "USD"},
          %{debit_amount: 2, functional_debit_amount: 2}
        ] do
      entry!(ctx, ~D[2025-01-01], [Map.put(line, :account_id, ctx.cash.id)], header)
    end

    error =
      assert_raise UnresolvedCurrencyError, fn ->
        Reconciliation.generate(ctx.tenant.id, ctx.actor, statement)
      end

    assert error.entry_count == 3

    assert {:error, :unresolved_currency} =
             Reconciliation.progress(statement, ctx.cash, ctx.actor)
  end

  defp writer_opts(ctx) do
    [
      tenant: ctx.tenant.id,
      actor:
        Actor.for_api_client(ctx.tenant,
          scopes: ["finance:read", "finance:write", "ledger:write"]
        )
    ]
  end

  defp reverse!(ctx, entry, date) do
    opts = [tenant: ctx.tenant.id]

    reversal = reversal_entry!(ctx, entry, date, :posted)
    Ledger.mark_reversed_journal_entry!(entry, opts)
    reversal
  end

  defp converted_deposit!(ctx, date, header_currency, cash_currency) do
    entry!(
      ctx,
      date,
      [
        %{
          account_id: ctx.cash.id,
          debit_amount: 10,
          transaction_currency: "EUR",
          transaction_debit_amount: 10,
          functional_currency: cash_currency,
          functional_debit_amount: 12
        },
        %{
          account_id: ctx.offset_account.id,
          credit_amount: 10,
          transaction_currency: "EUR",
          transaction_credit_amount: 10,
          functional_currency: header_currency,
          functional_credit_amount: 12
        }
      ],
      %{
        primary_transaction_currency: "EUR",
        functional_currency: header_currency,
        currency_schema_version: 1,
        currency_conversion_status: :complete
      }
    )
  end

  defp reversal_entry!(ctx, entry, date, status) do
    entry
    |> Ash.load!(:lines, tenant: ctx.tenant.id)
    |> JournalEntryReversal.build_reversal_attrs(ctx.tenant.id,
      entry_date: date,
      status: status,
      steer_to_open_period?: false
    )
    |> Ledger.create_journal_entry!(tenant: ctx.tenant.id)
  end

  defp reconciliation!(ctx), do: reconciliation!(ctx.tenant, ctx.cash, 10, 220)

  defp reconciliation!(tenant, account, opening, ending) do
    Banking.create_gl_reconciliation!(
      %{
        tenant_id: tenant.id,
        gl_account_id: account.id,
        statement_start_date: ~D[2025-01-01],
        statement_end_date: ~D[2025-01-31],
        statement_currency: "USD",
        functional_currency: "USD",
        fx_rate: 1,
        beginning_balance: opening,
        statement_ending_balance: ending,
        functional_statement_ending_balance: ending,
        functional_ending_book_balance: ending
      },
      tenant: tenant.id
    )
  end

  defp account!(tenant, name, type) do
    Ledger.create_canonical_account!(
      %{tenant_id: tenant.id, source_system: "test", source_id: name, name: name, type: type},
      tenant: tenant.id
    )
  end

  defp entry!(ctx, date, lines, attrs \\ %{}) do
    lines =
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, i} ->
        Map.merge(line, %{line_number: i, tenant_id: ctx.tenant.id})
      end)

    Ledger.create_journal_entry!(
      Map.merge(
        %{tenant_id: ctx.tenant.id, status: :posted, entry_date: date, lines: lines},
        attrs
      ),
      tenant: ctx.tenant.id
    )
  end
end

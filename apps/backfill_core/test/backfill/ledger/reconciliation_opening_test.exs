# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.ReconciliationOpeningTest do
  use Backfill.DataCase, async: true

  alias Backfill.{AccountsFixtures, Actor}
  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Domains.{Banking, Ledger, Platform}
  alias Backfill.Ledger.{BalanceAdjustment, ReconciliationOpening}
  alias Backfill.Ledger.Reports.Reconciliation
  alias Backfill.Resources.Finance.BankReconciliation
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()

    %{
      tenant: tenant,
      actor: Actor.for_api_client(tenant, scopes: ["finance:read"]),
      account: account!(tenant, "Cash", "asset"),
      offset: account!(tenant, "Sales", "revenue")
    }
  end

  test "the first statement uses fresh book balances on the day before opening and at closing",
       ctx do
    post!(ctx, ~D[2024-12-31], 100)
    post!(ctx, ~D[2025-01-01], 20)
    post!(ctx, ~D[2025-01-31], 3)
    post!(ctx, ~D[2025-02-01], 50)

    assert {:ok, attrs} = snapshot(ctx, ~D[2025-01-01], ~D[2025-01-31], 120)
    statement = Banking.create_gl_reconciliation!(attrs, tenant: ctx.tenant.id)

    assert statement.gl_account_id == ctx.account.id
    assert statement.carried_forward_entry_ids == []
    assert Decimal.equal?(statement.beginning_balance, 100)
    assert Decimal.equal?(statement.functional_ending_book_balance, 123)
    assert Decimal.equal?(statement.functional_statement_ending_balance, 120)
    assert Decimal.equal?(statement.difference, -3)
  end

  test "a valid USD ending cannot post a fractional-cent adjustment from a cleared entry", ctx do
    actor = Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write"])
    opts = [tenant: ctx.tenant.id, actor: actor]
    deposit = post!(ctx, ~D[2025-01-03], Decimal.new("0.996"))
    statement = start_month!(%{ctx | actor: actor}, ~D[2025-01-01], 1)
    statement = Banking.add_reconciled_transaction!(statement, deposit.id, opts)

    assert {:ok, progress} = Reconciliation.progress(statement, ctx.account, actor)
    assert Decimal.equal?(progress.difference, "0.004")

    assert {:error, error} =
             BalanceAdjustment.complete_reconciliation(
               ctx.tenant,
               ctx.account,
               statement.id,
               progress.difference,
               actor: actor
             )

    assert Exception.message(error) =~ "USD"

    assert %{status: "in_progress", adjustment_je_id: nil} =
             Banking.get_bank_reconciliation!(statement.id, opts)

    assert [%{id: entry_id}] = Ledger.list_journal_entries!(opts)
    assert entry_id == deposit.id
  end

  test "each new statement carries outstanding and gap entries until they clear", ctx do
    opts = [
      tenant: ctx.tenant.id,
      actor: Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write"])
    ]

    cleared = post!(ctx, ~D[2025-01-03], 40)
    outstanding = post!(ctx, ~D[2025-01-20], 20)
    adjustment = post!(ctx, ~D[2025-01-31], 5)
    gap = post!(ctx, ~D[2025-02-02], 7)
    february_entry = post!(ctx, ~D[2025-02-28], 11)

    assert {:ok, january} = snapshot(ctx, ~D[2025-01-01], ~D[2025-01-31], 45)

    january
    |> Banking.create_gl_reconciliation!(opts)
    |> Banking.add_reconciled_transaction!(cleared.id, opts)
    |> Banking.complete_bank_reconciliation!(%{adjustment_je_id: adjustment.id}, opts)

    assert {:ok, february} = snapshot(ctx, ~D[2025-02-05], ~D[2025-02-28], 65)
    assert Decimal.equal?(february.beginning_balance, 45)
    assert Decimal.equal?(february.functional_ending_book_balance, 83)
    assert Enum.sort(february.carried_forward_entry_ids) == Enum.sort([outstanding.id, gap.id])

    february
    |> Banking.create_gl_reconciliation!(opts)
    |> Banking.add_reconciled_transaction!(outstanding.id, opts)
    |> Banking.complete_bank_reconciliation!(opts)

    assert {:ok, march} = snapshot(ctx, ~D[2025-03-01], ~D[2025-03-31], 65)
    assert Decimal.equal?(march.beginning_balance, 65)
    assert Enum.sort(march.carried_forward_entry_ids) == Enum.sort([gap.id, february_entry.id])
  end

  test "a deposit posted between the opening read and saving the first draft is counted once",
       ctx do
    {:ok, attrs} = snapshot(ctx, ~D[2025-02-01], ~D[2025-02-28], 25)
    post!(ctx, ~D[2025-01-27], 25)
    assert {:error, error} = Banking.create_gl_reconciliation(attrs, tenant: ctx.tenant.id)
    assert Exception.message(error) =~ "earlier posting changed"
    assert [] = Banking.list_bank_reconciliations!(tenant: ctx.tenant.id)

    {:ok, refreshed} = snapshot(ctx, ~D[2025-02-01], ~D[2025-02-28], 25)
    statement = Banking.create_gl_reconciliation!(refreshed, tenant: ctx.tenant.id)
    assert Decimal.equal?(statement.beginning_balance, 25)
    assert {:ok, %{total_count: 0}} = Reconciliation.progress(statement, ctx.account, ctx.actor)
  end

  test "a USD opening prepared before a currency switch must be reopened in EUR", ctx do
    {user, membership} = AccountsFixtures.add_user_to_tenant(ctx.tenant, role: :admin)
    actor = Actor.new(user, ctx.tenant, membership)
    opts = [actor: actor, tenant: ctx.tenant.id]
    {:ok, usd} = snapshot(ctx, ~D[2025-01-01], ~D[2025-01-31], 10)
    assert usd.statement_currency == "USD"

    assert {:ok, updated_tenant} =
             Platform.update_tenant_functional_currency(
               ctx.tenant,
               %{functional_currency: "EUR"},
               opts
             )

    assert {:error, reason} = Banking.create_gl_reconciliation(usd, opts)
    assert Exception.message(reason) =~ "EUR"
    assert [] = Banking.list_gl_reconciliations_for_account!(ctx.account.id, opts)

    assert {:ok, %{statement_currency: "EUR", functional_currency: "EUR"} = statement} =
             ReconciliationOpening.start_statement(
               updated_tenant,
               ctx.account,
               actor,
               ~D[2025-01-01],
               ~D[2025-01-31],
               Decimal.new(10)
             )

    assert {:ok, %{status: "completed"}} =
             BalanceAdjustment.complete_reconciliation(
               updated_tenant,
               ctx.account,
               statement.id,
               Decimal.new(10),
               actor: actor
             )

    assert {:ok, %{statement_currency: "EUR", balanced?: true} = report} =
             ReconciliationReport.read(updated_tenant.id, actor, statement.id)

    assert Decimal.equal?(report.cleared_total, 10)
    assert Decimal.equal?(report.difference, 0)
  end

  test "opening ignores legacy inverted periods, unfinished statements and overlapping endings",
       ctx do
    opts = [
      tenant: ctx.tenant.id,
      actor: Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write"])
    ]

    post!(ctx, ~D[2024-12-31], 45)
    {:ok, attrs} = snapshot(ctx, ~D[2025-01-01], ~D[2025-01-31], 45)
    Banking.create_gl_reconciliation!(attrs, opts) |> Banking.complete_bank_reconciliation!(opts)

    deposit = post!(ctx, ~D[2025-02-01], 155)
    {:ok, attrs} = snapshot(ctx, ~D[2025-02-01], ~D[2025-02-04], 200)

    invalid =
      Banking.create_gl_reconciliation!(attrs, opts)
      |> Banking.add_reconciled_transaction!(deposit.id, opts)
      |> Banking.complete_bank_reconciliation!(opts)

    update_legacy_snapshot(invalid, statement_start_date: ~D[2025-02-10])

    draft = Banking.create_gl_reconciliation!(attrs, opts)
    assert {:ok, february} = snapshot(ctx, ~D[2025-02-05], ~D[2025-02-28], 65)
    assert Decimal.equal?(february.beginning_balance, 45)

    draft
    |> Banking.add_reconciled_transaction!(deposit.id, opts)
    |> Banking.complete_bank_reconciliation!(opts)

    assert {:ok, overlapping} = snapshot(ctx, ~D[2025-02-04], ~D[2025-02-28], 65)
    assert Decimal.equal?(overlapping.beginning_balance, 45)
  end

  test "a January deposit posted after February opens can clear in February exactly once", ctx do
    {ctx, february, deposit} =
      late_january_deposit(ctx, 125, fn -> post!(ctx, ~D[2025-01-27], 25) end)

    assert {:ok, %{entries: [carried], more?: false}} =
             Reconciliation.carried_entries(february, ctx.account, ctx.actor, 1, 10)

    assert carried.entry_id == deposit.id
    assert Decimal.equal?(carried.amount, 25)

    february = Banking.add_reconciled_transaction!(february, deposit.id, ctx.opts)
    assert {:ok, progress} = Reconciliation.progress(february, ctx.account, ctx.actor)
    assert progress.cleared_count == 1
    assert progress.total_count == 1
    assert Decimal.equal?(progress.cleared_balance, 125)
    assert Decimal.equal?(progress.difference, 0)

    february = finish!(ctx, february)
    assert {:ok, report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, february.id)
    assert Enum.map(report.cleared_transactions, & &1.entry_id) == [deposit.id]
    assert report.outstanding_transactions == []
    assert Decimal.equal?(report.cleared_total, 25)

    march = start_month!(ctx, ~D[2025-03-01], 125)
    assert Decimal.equal?(march.beginning_balance, 125)
    assert {:ok, %{total_count: 0}} = Reconciliation.progress(march, ctx.account, ctx.actor)
  end

  test "a January deposit left outstanding in February can clear in March", ctx do
    draft = entry!(ctx, ~D[2025-01-27], 25, :draft)

    {ctx, february, deposit} =
      late_january_deposit(ctx, 100, fn ->
        Ledger.post_journal_entry!(draft, tenant: ctx.tenant.id)
      end)

    february = finish!(ctx, february)
    assert {:ok, report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, february.id)
    assert report.cleared_transactions == []
    assert Enum.map(report.outstanding_transactions, & &1.entry_id) == [deposit.id]

    march = start_month!(ctx, ~D[2025-03-01], 125)
    assert Decimal.equal?(march.beginning_balance, 100)

    assert {:ok, %{entries: [carried]}} =
             Reconciliation.carried_entries(march, ctx.account, ctx.actor, 1, 10)

    assert carried.entry_id == deposit.id
    march = Banking.add_reconciled_transaction!(march, deposit.id, ctx.opts)
    march = finish!(ctx, march)
    assert {:ok, march_report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, march.id)
    assert Enum.map(march_report.cleared_transactions, & &1.entry_id) == [deposit.id]
    assert Decimal.equal?(march_report.difference, 0)
    assert {:ok, ^report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, february.id)
  end

  test "opening reads require finance permission for the account's tenant", ctx do
    other = TenantsFixtures.tenant_fixture()
    other_actor = Actor.for_api_client(other, scopes: ["finance:read"])
    banking_actor = Actor.for_api_client(ctx.tenant, scopes: ["banking:read"])

    for actor <- [nil, other_actor, banking_actor] do
      assert {:error, :forbidden} =
               snapshot(%{ctx | actor: actor}, ~D[2025-01-01], ~D[2025-01-31], 0)
    end

    assert {:error, :forbidden} =
             snapshot(
               %{ctx | tenant: other, actor: other_actor},
               ~D[2025-01-01],
               ~D[2025-01-31],
               0
             )
  end

  test "a completed report keeps its original debit direction after reclassification", ctx do
    actor =
      Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    ctx = %{ctx | actor: actor}
    opts = [actor: actor, tenant: ctx.tenant.id]
    journal = post!(ctx, ~D[2025-01-15], 100)

    january =
      start_month!(ctx, ~D[2025-01-01], 100)
      |> Banking.add_reconciled_transaction!(journal.id, opts)

    completed = finish!(ctx, january)
    assert completed.gl_account_type == "asset"
    assert {:ok, before_edit} = ReconciliationReport.read(ctx.tenant.id, actor, completed.id)
    account = Ledger.update_canonical_account!(ctx.account, %{type: "liability"}, opts)

    assert {:ok, ^before_edit} = ReconciliationReport.read(ctx.tenant.id, actor, completed.id)
    assert before_edit.balanced?
    assert Decimal.equal?(before_edit.cleared_total, 100)
    february = start_month!(%{ctx | account: account}, ~D[2025-02-01], -100)
    assert Decimal.equal?(february.beginning_balance, -100)
    assert Decimal.equal?(february.ending_book_balance, -100)
    assert finish!(%{ctx | account: account}, february).gl_account_type == "liability"
  end

  test "a reclassification during an open statement requires a fresh opening", ctx do
    actor =
      Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    ctx = %{ctx | actor: actor}
    opts = [actor: actor, tenant: ctx.tenant.id]
    january = start_month!(ctx, ~D[2025-01-01], 0)
    Ledger.update_canonical_account!(ctx.account, %{type: "liability"}, opts)
    assert {:error, error} = Banking.complete_bank_reconciliation(january, %{}, opts)
    assert Exception.message(error) =~ "normal balance changed"
    assert Banking.get_bank_reconciliation!(january.id, opts).status == "in_progress"
  end

  test "an edited USD ending agrees with the completed report and the next opening", ctx do
    actor =
      Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    ctx = %{ctx | actor: actor}
    opts = [actor: actor, tenant: ctx.tenant.id]
    deposit = post!(ctx, ~D[2025-01-15], 15)
    january = start_month!(ctx, ~D[2025-01-01], 25)
    january = Banking.add_reconciled_transaction!(january, deposit.id, opts)

    assert {:error, _mismatch} =
             Banking.update_bank_reconciliation(
               january,
               %{functional_statement_ending_balance: 99},
               opts
             )

    january = Banking.update_bank_reconciliation!(january, %{statement_ending_balance: 15}, opts)
    assert Decimal.equal?(january.functional_statement_ending_balance, 15)
    completed = finish!(ctx, january)
    assert {:ok, report} = ReconciliationReport.read(ctx.tenant.id, actor, completed.id)
    assert Decimal.equal?(report.statement_balance, 15)

    # An older release could persist a different same-currency functional ending.
    update_legacy_snapshot(completed, functional_statement_ending_balance: Decimal.new(25))
    february = start_month!(ctx, ~D[2025-02-01], 15)
    assert Decimal.equal?(february.beginning_balance, report.statement_balance)
  end

  test "legacy rollovers use a recorded ending in the current functional currency", ctx do
    opts = [
      tenant: ctx.tenant.id,
      actor: Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write"])
    ]

    post!(ctx, ~D[2024-12-31], 100)
    {:ok, attrs} = snapshot(ctx, ~D[2025-01-01], ~D[2025-01-31], 100)

    previous =
      Banking.create_gl_reconciliation!(attrs, opts)
      |> Banking.complete_bank_reconciliation!(opts)

    update_legacy_snapshot(previous,
      statement_currency: "EUR",
      functional_statement_ending_balance: Decimal.new(120)
    )

    assert {:ok, next} = snapshot(ctx, ~D[2025-02-01], ~D[2025-02-28], 100)
    assert Decimal.equal?(next.beginning_balance, 120)

    # Older rows can lack the functional snapshot or record a former functional currency.
    for {functional_currency, functional_balance} <- [{"USD", nil}, {"GBP", Decimal.new(110)}] do
      update_legacy_snapshot(previous,
        statement_currency: "USD",
        functional_currency: functional_currency,
        functional_statement_ending_balance: functional_balance
      )

      assert {:ok, next} = snapshot(ctx, ~D[2025-02-01], ~D[2025-02-28], 100)
      assert Decimal.equal?(next.beginning_balance, 100)
    end

    for {statement_currency, functional_currency, balance} <- [
          {nil, nil, nil},
          {"EUR", "USD", nil},
          {"EUR", "GBP", Decimal.new(110)}
        ] do
      update_legacy_snapshot(previous,
        statement_currency: statement_currency,
        functional_currency: functional_currency,
        functional_statement_ending_balance: balance
      )

      assert {:error, :unresolved_currency} = snapshot(ctx, ~D[2025-02-01], ~D[2025-02-28], 100)
    end
  end

  defp update_legacy_snapshot(statement, attrs) do
    Repo.with_tenant(statement.tenant_id, fn ->
      from(r in BankReconciliation,
        where: r.tenant_id == ^statement.tenant_id and r.id == ^statement.id
      )
      |> Repo.update_all(set: attrs)
    end)
  end

  defp snapshot(ctx, start_date, end_date, balance) do
    ReconciliationOpening.snapshot(
      ctx.tenant,
      ctx.account,
      ctx.actor,
      start_date,
      end_date,
      Decimal.new(balance)
    )
  end

  defp late_january_deposit(ctx, february_ending, post_deposit) do
    actor = Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "finance:write"])
    ctx = Map.merge(ctx, %{actor: actor, opts: [actor: actor, tenant: ctx.tenant.id]})
    post!(ctx, ~D[2024-12-31], 60)
    cleared = post!(ctx, ~D[2025-01-08], 40)
    january = start_month!(ctx, ~D[2025-01-01], 100)
    january = Banking.add_reconciled_transaction!(january, cleared.id, ctx.opts)
    january = finish!(ctx, january)
    assert {:ok, january_report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, january.id)

    february = start_month!(ctx, ~D[2025-02-01], february_ending)
    deposit = post_deposit.()

    assert {:ok, ^january_report} =
             ReconciliationReport.read(ctx.tenant.id, ctx.actor, january.id)

    {ctx, february, deposit}
  end

  defp start_month!(ctx, start_date, ending) do
    assert {:ok, statement} =
             ReconciliationOpening.start_statement(
               ctx.tenant,
               ctx.account,
               ctx.actor,
               start_date,
               Date.end_of_month(start_date),
               Decimal.new(ending)
             )

    statement
  end

  defp finish!(ctx, statement) do
    assert {:ok, %{status: "completed", adjustment_je_id: nil} = completed} =
             BalanceAdjustment.complete_reconciliation(
               ctx.tenant,
               ctx.account,
               statement.id,
               :without_adjustment,
               actor: ctx.actor
             )

    completed
  end

  defp account!(tenant, name, type) do
    Ledger.create_canonical_account!(
      %{tenant_id: tenant.id, source_system: "test", source_id: name, name: name, type: type},
      tenant: tenant.id
    )
  end

  defp post!(ctx, date, amount), do: entry!(ctx, date, amount, :posted)

  defp entry!(%{tenant: %{id: tenant_id}, account: account, offset: offset}, date, amount, status) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        status: status,
        entry_date: date,
        lines: [
          %{tenant_id: tenant_id, line_number: 1, account_id: account.id, debit_amount: amount},
          %{tenant_id: tenant_id, line_number: 2, account_id: offset.id, credit_amount: amount}
        ]
      },
      tenant: tenant_id
    )
  end
end

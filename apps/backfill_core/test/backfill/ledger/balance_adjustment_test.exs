# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.BalanceAdjustmentTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.{BalanceAdjustment, PeriodLock, ReconciliationOpening}
  alias Backfill.Tenants
  alias Backfill.TenantsFixtures

  @date ~D[2026-01-31]
  @slot "opening_balance_equity"

  setup do
    tenant = TenantsFixtures.tenant_fixture()

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    ctx = %{tenant: tenant, actor: actor, opts: [tenant: tenant.id, actor: actor]}
    Map.put(ctx, :cash, account!(ctx, "Cash", "asset"))
  end

  test "uses the active configured equity even when a retired account still has the slot", ctx do
    account!(ctx, "Retired equity", "equity", %{slot: @slot, active: false})
    replacement = account!(ctx, "Current equity", "equity", %{slot: @slot})
    assert_offset(ctx, replacement)
  end

  test "uses an existing active legacy opening equity account", ctx do
    account!(ctx, "Opening Balance Equity", "equity", %{active: false})
    legacy = account!(ctx, "Opening Bal Equity", "equity")
    assert_offset(ctx, legacy)
    assert length(Ledger.list_canonical_accounts!(ctx.opts)) == 3
  end

  test "creates an active equity offset when the chart has none", ctx do
    assert {:ok, entry} = adjust(ctx, ctx.cash)
    id = offset_line(entry, ctx).account_id

    assert %{active: true, type: "equity", slot: @slot} =
             Ledger.get_canonical_account!(id, ctx.opts)

    assert id != ctx.cash.id
  end

  test "ambiguous legacy matches require an explicit slot", ctx do
    account!(ctx, "Opening Balance Equity", "equity")
    account!(ctx, "Opening Bal Equity", "equity")
    assert {:error, reason} = adjust(ctx, ctx.cash)
    assert Exception.message(reason) =~ "Assign the Opening Balance Equity slot"
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "a journal writer must also have chart permissions to create a missing offset", ctx do
    actor = Actor.for_api_client(ctx.tenant, scopes: ["finance:read", "ledger:write"])
    assert {:error, %Ash.Error.Forbidden{}} = adjust(%{ctx | actor: actor}, ctx.cash)
    assert [cash] = Ledger.list_canonical_accounts!(ctx.opts)
    assert cash.id == ctx.cash.id
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "a closed posting period rolls back creation of a missing offset", ctx do
    assert {:ok, _tenant} =
             Tenants.set_closing_date(ctx.tenant, %{
               books_closed_through: @date,
               closing_date_enforcement: :hard_block
             })

    assert {:error, reason} = adjust(ctx, ctx.cash)
    assert PeriodLock.period_closed?(reason)
    assert [cash] = Ledger.list_canonical_accounts!(ctx.opts)
    assert cash.id == ctx.cash.id
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "rejects a non-equity account assigned the slot even with a valid legacy account", ctx do
    account!(ctx, "Wrong offset", "liability", %{slot: @slot})
    account!(ctx, "Opening Balance Equity", "equity")
    assert {:error, reason} = adjust(ctx, ctx.cash)
    assert Exception.message(reason) =~ "must be an active equity account"
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "rejects an inactive configured offset", ctx do
    account!(ctx, "Retired equity", "equity", %{slot: @slot, active: false})
    assert {:error, reason} = adjust(ctx, ctx.cash)
    assert Exception.message(reason) =~ "must be an active equity account"
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "an occupied fallback code returns an error and leaves the ledger untouched", ctx do
    account!(ctx, "Other account", "asset", %{code: "3900"})
    assert {:error, _reason} = adjust(ctx, ctx.cash)
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "a legacy offset cannot adjust itself", ctx do
    equity = account!(ctx, "Opening Bal Equity", "equity")
    assert {:error, reason} = adjust(ctx, equity)
    assert Exception.message(reason) =~ "cannot offset itself"
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "a self-offset cannot post a journal or complete a reconciliation", ctx do
    equity = account!(ctx, "Opening equity", "equity", %{slot: @slot})
    amount = Decimal.new(25)

    assert {:ok, statement} =
             ReconciliationOpening.start_statement(
               ctx.tenant,
               equity,
               ctx.actor,
               @date,
               @date,
               amount
             )

    assert {:error, reason} =
             BalanceAdjustment.complete_reconciliation(ctx.tenant, equity, statement.id, amount,
               actor: ctx.actor
             )

    assert Exception.message(reason) =~ "cannot offset itself"

    assert %{status: "in_progress", adjustment_je_id: nil} =
             Banking.get_bank_reconciliation!(statement.id, ctx.opts)

    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  defp account!(ctx, name, type, attrs \\ %{}) do
    defaults = %{
      tenant_id: ctx.tenant.id,
      name: name,
      source_id: name,
      source_system: "manual",
      type: type
    }

    Ledger.create_canonical_account!(Map.merge(defaults, attrs), ctx.opts)
  end

  defp adjust(ctx, account) do
    BalanceAdjustment.create_balance_adjustment(ctx.tenant, account, Decimal.new(25), @date,
      actor: ctx.actor
    )
  end

  defp assert_offset(ctx, expected) do
    assert {:ok, entry} = adjust(ctx, ctx.cash)
    line = offset_line(entry, ctx)
    assert line.account_id == expected.id
    assert Decimal.equal?(line.credit_amount, 25)
  end

  defp offset_line(entry, ctx) do
    entry = Ash.load!(entry, :lines, ctx.opts)
    assert length(entry.lines) == 2
    Enum.find(entry.lines, &(&1.account_id != ctx.cash.id))
  end
end

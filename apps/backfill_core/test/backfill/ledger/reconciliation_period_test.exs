# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.ReconciliationPeriodTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Resources.Finance.BankReconciliation
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    opts = [tenant: tenant.id, actor: actor]

    account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "cash",
          name: "Cash",
          type: "asset"
        },
        opts
      )

    attrs = %{
      tenant_id: tenant.id,
      gl_account_id: account.id,
      statement_start_date: ~D[2026-02-01],
      statement_end_date: ~D[2026-02-01],
      statement_ending_balance: 10,
      beginning_balance: 0,
      ending_book_balance: 0,
      statement_currency: "USD",
      functional_currency: "USD",
      fx_rate: 1,
      functional_statement_ending_balance: 10,
      functional_ending_book_balance: 0
    }

    %{tenant: tenant, opts: opts, actor: actor, account: account, attrs: attrs}
  end

  test "GL statements may end on their start date and reject an earlier date", ctx do
    assert {:error, error} =
             Banking.create_gl_reconciliation(
               %{ctx.attrs | statement_end_date: ~D[2026-01-31]},
               ctx.opts
             )

    assert Enum.any?(error.errors, &(&1.field == :statement_end_date))
    assert Exception.message(error) =~ "Statement end date must be on or after the start date"
    assert [] == Banking.list_bank_reconciliations!(ctx.opts)

    assert {:ok, statement} = Banking.create_gl_reconciliation(ctx.attrs, ctx.opts)
    assert statement.statement_start_date == statement.statement_end_date
  end

  test "legacy inverted GL statements stay open and never post an adjustment", ctx do
    statement = Banking.create_gl_reconciliation!(ctx.attrs, ctx.opts)

    # Simulate a record saved before period validation was introduced.
    Repo.with_tenant(ctx.tenant.id, fn ->
      from(r in BankReconciliation,
        where: r.tenant_id == ^ctx.tenant.id and r.id == ^statement.id
      )
      |> Repo.update_all(set: [statement_end_date: ~D[2026-01-31]])
    end)

    legacy = Banking.get_bank_reconciliation!(statement.id, ctx.opts)

    for choice <- [:without_adjustment, Decimal.new(10)] do
      assert {:error, error} =
               BalanceAdjustment.complete_reconciliation(
                 ctx.tenant,
                 ctx.account,
                 legacy.id,
                 choice,
                 actor: ctx.actor
               )

      assert Exception.message(error) =~ "Statement end date must be on or after the start date"
    end

    assert {:error, error} = Banking.complete_bank_reconciliation(legacy, %{}, ctx.opts)
    assert Exception.message(error) =~ "Statement end date must be on or after the start date"

    unchanged = Banking.get_bank_reconciliation!(legacy.id, ctx.opts)
    assert unchanged.status == "in_progress"
    assert is_nil(unchanged.adjustment_je_id)
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end
end

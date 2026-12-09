# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.ReconciliationPeriodTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Resources.Finance.BankReconciliation
  alias Backfill.TenantsFixtures

  setup tags do
    currency = Map.get(tags, :currency, "USD")
    tenant = TenantsFixtures.tenant_fixture(%{functional_currency: currency})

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
      statement_currency: currency,
      functional_currency: currency,
      fx_rate: 1,
      functional_statement_ending_balance: 10,
      functional_ending_book_balance: 0
    }

    %{tenant: tenant, opts: opts, actor: actor, account: account, attrs: attrs}
  end

  test "GL creates and updates reject malformed, nonfinite and subcent USD statement amounts",
       ctx do
    for invalid <- ["100O.00", "NaN", "-Infinity", "1.004", "-10000000000000000"] do
      assert {:error, error} =
               Banking.create_gl_reconciliation(
                 %{ctx.attrs | statement_ending_balance: invalid},
                 ctx.opts
               )

      assert Enum.any?(error.errors, &(&1.field == :statement_ending_balance))
    end

    for field <- [
          :functional_statement_ending_balance,
          :functional_ending_book_balance,
          :functional_difference
        ] do
      assert {:error, error} =
               Banking.create_gl_reconciliation(Map.put(ctx.attrs, field, "1.004"), ctx.opts)

      assert Enum.any?(error.errors, &(&1.field == field))
    end

    assert [] = Banking.list_bank_reconciliations!(ctx.opts)

    attrs = %{
      ctx.attrs
      | statement_ending_balance: "-10.2300",
        functional_statement_ending_balance: "-10.23"
    }

    assert {:ok, draft} = Banking.create_gl_reconciliation(attrs, ctx.opts)

    for invalid <- ["100O.00", "1.004"] do
      assert {:error, error} =
               Banking.update_bank_reconciliation(
                 draft,
                 %{statement_ending_balance: invalid},
                 ctx.opts
               )

      assert Enum.any?(error.errors, &(&1.field == :statement_ending_balance))
    end

    assert Decimal.equal?(
             Banking.get_bank_reconciliation!(draft.id, ctx.opts).statement_ending_balance,
             "-10.23"
           )
  end

  for {currency, valid, invalid} <- [{"JPY", "123", "123.1"}, {"KWD", "1.004", "1.0045"}] do
    @tag currency: currency
    test "GL actions enforce #{currency} minor units", ctx do
      assert {:error, error} =
               Banking.create_gl_reconciliation(
                 %{ctx.attrs | statement_ending_balance: unquote(invalid)},
                 ctx.opts
               )

      assert Enum.any?(error.errors, &(&1.field == :statement_ending_balance))

      attrs = %{
        ctx.attrs
        | statement_ending_balance: unquote(valid),
          functional_statement_ending_balance: unquote(valid)
      }

      assert {:ok, statement} = Banking.create_gl_reconciliation(attrs, ctx.opts)
      assert Decimal.equal?(statement.statement_ending_balance, unquote(valid))
    end
  end

  test "a legacy USD draft with a subcent ending cannot complete or post an adjustment", ctx do
    statement = Banking.create_gl_reconciliation!(ctx.attrs, ctx.opts)

    Repo.with_tenant(ctx.tenant.id, fn ->
      from(r in BankReconciliation, where: r.id == ^statement.id)
      |> Repo.update_all(
        set: [statement_ending_balance: Decimal.new("1.004"), updated_at: DateTime.utc_now()]
      )
    end)

    assert {:error, _stale} = Banking.complete_bank_reconciliation(statement, %{}, ctx.opts)
    draft = Banking.get_bank_reconciliation!(statement.id, ctx.opts)
    assert {:error, error} = Banking.complete_bank_reconciliation(draft, %{}, ctx.opts)
    assert Enum.any?(error.errors, &(&1.field == :statement_ending_balance))

    assert {:error, _reason} =
             BalanceAdjustment.complete_reconciliation(
               ctx.tenant,
               ctx.account,
               draft.id,
               Decimal.new("1.004"),
               actor: ctx.actor
             )

    assert %{status: "in_progress", adjustment_je_id: nil} =
             Banking.get_bank_reconciliation!(draft.id, ctx.opts)

    assert [] = Ledger.list_journal_entries!(ctx.opts)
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

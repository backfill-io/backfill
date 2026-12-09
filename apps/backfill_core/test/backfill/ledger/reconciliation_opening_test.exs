# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.ReconciliationOpeningTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.ReconciliationOpening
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

  test "each new statement carries outstanding and gap entries until they clear", ctx do
    opts = [tenant: ctx.tenant.id]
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

  test "opening ignores legacy inverted periods, unfinished statements and overlapping endings",
       ctx do
    opts = [tenant: ctx.tenant.id]
    {:ok, attrs} = snapshot(ctx, ~D[2025-01-01], ~D[2025-01-31], 45)
    Banking.create_gl_reconciliation!(attrs, opts) |> Banking.complete_bank_reconciliation!(opts)

    {:ok, attrs} = snapshot(ctx, ~D[2025-02-01], ~D[2025-02-04], 200)

    invalid =
      Banking.create_gl_reconciliation!(attrs, opts)
      |> Banking.complete_bank_reconciliation!(opts)

    update_legacy_snapshot(invalid, statement_start_date: ~D[2025-02-10])

    draft = Banking.create_gl_reconciliation!(attrs, opts)
    assert {:ok, february} = snapshot(ctx, ~D[2025-02-05], ~D[2025-02-28], 65)
    assert Decimal.equal?(february.beginning_balance, 45)

    Banking.complete_bank_reconciliation!(draft, opts)
    assert {:ok, overlapping} = snapshot(ctx, ~D[2025-02-04], ~D[2025-02-28], 65)
    assert Decimal.equal?(overlapping.beginning_balance, 45)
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

  test "legacy rollovers use a recorded ending in the current functional currency", ctx do
    opts = [tenant: ctx.tenant.id]
    {:ok, attrs} = snapshot(ctx, ~D[2025-01-01], ~D[2025-01-31], 100)

    previous =
      attrs
      |> Map.merge(%{statement_currency: "EUR", functional_statement_ending_balance: 120})
      |> Banking.create_gl_reconciliation!(opts)
      |> Banking.complete_bank_reconciliation!(opts)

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

  defp account!(tenant, name, type) do
    Ledger.create_canonical_account!(
      %{tenant_id: tenant.id, source_system: "test", source_id: name, name: name, type: type},
      tenant: tenant.id
    )
  end

  defp post!(%{tenant: %{id: tenant_id}, account: account, offset: offset}, date, amount) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        status: :posted,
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

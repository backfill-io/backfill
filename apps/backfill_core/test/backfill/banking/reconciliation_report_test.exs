# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Banking.ReconciliationReportTest do
  use Backfill.DataCase, async: true

  alias Backfill.Actor
  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    account = account!(tenant.id)
    actor = Actor.for_api_client(tenant, scopes: ["finance:read", "banking:read"])
    %{tenant: tenant, account: account, actor: actor, reconciliation: reconciliation!(account)}
  end

  test "uses saved membership and statement balances on an account without a GL link", ctx do
    deposit =
      transaction!(ctx.account, "provider-credit", "20", "Deposit", ~U[2026-01-02 01:00:00Z])

    expense =
      transaction!(ctx.account, "provider-debit", "-3.50", nil, ~U[2026-01-31 23:59:59.999999Z])

    transaction!(ctx.account, "not-selected", "120", nil, ~U[2026-01-03 01:00:00Z])

    draft =
      ctx.reconciliation
      |> Banking.add_reconciled_transaction!(expense.id, tenant: ctx.tenant.id)
      |> Banking.add_reconciled_transaction!(deposit.id, tenant: ctx.tenant.id)

    # Historical statements could complete with a difference before feed completion enforced it.
    completed =
      Repo.with_tenant(ctx.tenant.id, fn ->
        draft
        |> Ecto.Changeset.change(status: "completed", completed_at: DateTime.utc_now())
        |> Repo.update!()
      end)

    # Older statements can have a saved selection whose feed row has since returned to posted.
    Banking.update_bank_transaction!(deposit, %{status: :posted}, tenant: ctx.tenant.id)

    assert {:ok, report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, completed.id)
    assert ctx.account.gl_account_id == nil
    assert report.account_name == ctx.account.name
    assert [first, last] = report.cleared_transactions
    assert first.entry_id == deposit.id
    assert first.entry_memo == "Deposit"
    assert last.entry_date == ~D[2026-01-31]
    assert last.entry_memo == "provider-debit"
    assert last.source_id == "provider-debit"
    assert last.currency == "USD"
    assert Decimal.equal?(last.amount, "-3.50")
    assert Decimal.equal?(report.cleared_total, "16.50")
    assert report.outstanding_transactions == nil
    assert {"Book Balance", book, "USD"} = List.keyfind(report.summary, "Book Balance", 0)
    assert Decimal.equal?(book, "100")
    assert Decimal.equal?(report.statement_balance, "109")
    assert Decimal.equal?(report.difference, "8")
  end

  test "never totals incomplete membership or mixed currencies", ctx do
    other_account = account!(ctx.tenant.id)
    outside = transaction!(other_account, "outside", "5", nil, ~U[2026-01-10 12:00:00Z])
    foreign_currency = transaction!(ctx.account, "eur", "5", nil, ~U[2026-01-10 12:00:00Z], "EUR")

    reconciliation =
      Banking.add_reconciled_transaction!(ctx.reconciliation, outside.id, tenant: ctx.tenant.id)

    assert {:ok, %{cleared_transactions: [], missing_count: 1, cleared_total: nil}} =
             ReconciliationReport.read(ctx.tenant.id, ctx.actor, reconciliation.id)

    reconciliation =
      reconciliation
      |> Banking.update_bank_reconciliation!(%{reconciled_transaction_ids: [foreign_currency.id]},
        tenant: ctx.tenant.id
      )

    assert {:ok,
            %{cleared_transactions: [%{currency: "EUR"}], missing_count: 0, cleared_total: nil}} =
             ReconciliationReport.read(ctx.tenant.id, ctx.actor, reconciliation.id)
  end

  test "returns every saved bank transaction after the first two hundred", ctx do
    now = DateTime.utc_now()

    rows =
      for i <- 1..205 do
        %{
          id: Ash.UUID.generate(),
          tenant_id: ctx.tenant.id,
          bank_account_id: ctx.account.id,
          source_system: "test",
          source_id: "feed-#{i}",
          status: :reconciled,
          amount: Decimal.new("1"),
          currency: "USD",
          posted_at: ~U[2026-01-15 12:00:00.000000Z],
          inserted_at: now,
          updated_at: now
        }
      end

    TenantRecords.insert_all(ctx.tenant.id, BankTransaction, rows)
    ids = Enum.map(rows, & &1.id)

    reconciliation =
      Banking.update_bank_reconciliation!(
        ctx.reconciliation,
        %{reconciled_transaction_ids: ids, transaction_count: length(ids)},
        tenant: ctx.tenant.id
      )

    assert {:ok, report} = ReconciliationReport.read(ctx.tenant.id, ctx.actor, reconciliation.id)
    assert Enum.map(report.cleared_transactions, & &1.entry_id) == Enum.sort(ids)
    assert Decimal.equal?(report.cleared_total, "205")
    assert report.missing_count == 0
  end

  test "requires both source permissions and an actor in the reconciliation tenant", ctx do
    for scopes <- [["finance:read"], ["banking:read"], []] do
      actor = Actor.for_api_client(ctx.tenant, scopes: scopes)

      assert {:error, _reason} =
               ReconciliationReport.read(ctx.tenant.id, actor, ctx.reconciliation.id)
    end

    other_tenant = TenantsFixtures.tenant_fixture()
    other_actor = Actor.for_api_client(other_tenant, scopes: ["finance:read", "banking:read"])

    assert {:error, _reason} =
             ReconciliationReport.read(ctx.tenant.id, other_actor, ctx.reconciliation.id)

    assert {:error, _reason} =
             ReconciliationReport.read(other_tenant.id, other_actor, ctx.reconciliation.id)
  end

  defp account!(tenant_id) do
    Banking.create_bank_account!(
      %{
        tenant_id: tenant_id,
        name: "Checking",
        source_system: "test",
        source_id: Ash.UUID.generate(),
        institution_name: "Bank",
        account_type: "checking",
        currency: "USD"
      },
      tenant: tenant_id
    )
  end

  defp reconciliation!(account) do
    Banking.create_bank_reconciliation!(
      %{
        tenant_id: account.tenant_id,
        bank_account_id: account.id,
        statement_start_date: ~D[2026-01-01],
        statement_end_date: ~D[2026-01-31],
        statement_currency: "USD",
        functional_currency: "USD",
        fx_rate: "1",
        statement_ending_balance: "109",
        ending_book_balance: "100",
        functional_statement_ending_balance: "109",
        functional_ending_book_balance: "100",
        fee_amount: "1",
        difference: "8",
        functional_difference: "8"
      },
      tenant: account.tenant_id
    )
  end

  defp transaction!(account, source_id, amount, description, posted_at, currency \\ "USD") do
    Banking.ingest_bank_transaction!(
      %{
        tenant_id: account.tenant_id,
        bank_account_id: account.id,
        canonical: %{
          "source_system" => "test",
          "source_id" => source_id,
          "posted_at" => posted_at,
          "amount" => amount,
          "status" => "reconciled",
          "currency" => currency,
          "description" => description
        }
      },
      tenant: account.tenant_id
    )
  end
end

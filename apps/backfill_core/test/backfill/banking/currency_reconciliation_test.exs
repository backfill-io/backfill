# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Banking.CurrencyReconciliationTest do
  use Backfill.DataCase

  alias Backfill.Actor
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.{Banking, Finance}

  import Backfill.TenantsFixtures

  setup do
    tenant = tenant_fixture()
    Repo.put_tenant(tenant.id)
    {:ok, tenant: tenant}
  end

  test "compares native fees and functional values independently", %{tenant: tenant} do
    rate!(tenant.id, "EUR", "USD", "1.10")

    assert {:ok, snapshot} =
             CurrencyReconciliation.snapshot(
               tenant.id,
               "EUR",
               "USD",
               ~D[2026-07-14],
               Decimal.new("100.00"),
               Decimal.new("99.00"),
               fee_amount: Decimal.new("0.50")
             )

    assert snapshot.difference == Decimal.new("0.50")
    assert snapshot.functional_statement_ending_balance == Decimal.new("110.00")
    assert snapshot.functional_ending_book_balance == Decimal.new("108.90")
    assert snapshot.functional_fee_amount == Decimal.new("0.55")
    assert snapshot.functional_difference == Decimal.new("0.55")
    assert snapshot.fx_residual == Decimal.new("0.00")
    refute snapshot.native_balanced?
    refute snapshot.functional_balanced?
  end

  test "reports an FX residual when functional snapshots do not equal native conversion", %{
    tenant: tenant
  } do
    rate!(tenant.id, "EUR", "USD", "1.10")

    assert {:ok, snapshot} =
             CurrencyReconciliation.snapshot(
               tenant.id,
               "EUR",
               "USD",
               ~D[2026-07-14],
               Decimal.new("100"),
               Decimal.new("100"),
               functional_statement_balance: Decimal.new("110.01"),
               functional_book_balance: Decimal.new("110.00"),
               functional_tolerance: Decimal.new("0.01")
             )

    assert snapshot.difference == Decimal.new("0.00")
    assert snapshot.functional_difference == Decimal.new("0.01")
    assert snapshot.fx_residual == Decimal.new("0.01")
    assert snapshot.native_balanced?
    assert snapshot.functional_balanced?
    assert snapshot.fx_balanced?
    assert CurrencyReconciliation.balanced?(snapshot)
  end

  test "uses currency exponents for zero- and three-decimal accounts", %{tenant: tenant} do
    assert {:ok, jpy} =
             CurrencyReconciliation.snapshot(
               tenant.id,
               "JPY",
               "JPY",
               ~D[2026-07-14],
               Decimal.new("100.4"),
               Decimal.new("99.6")
             )

    assert jpy.difference == Decimal.new("1")

    assert {:ok, kwd} =
             CurrencyReconciliation.snapshot(
               tenant.id,
               "KWD",
               "KWD",
               ~D[2026-07-14],
               Decimal.new("10.0004"),
               Decimal.new("9.9996")
             )

    assert kwd.difference == Decimal.new("0.001")
  end

  test "Begin rejects the earliest mismatched posted currency included in the book balance", %{
    tenant: tenant
  } do
    account = account!(tenant)
    ingest!(account, :reconciled, ~U[2026-02-28 23:59:59.999999Z], "GBP")
    first = ingest!(account, :posted, ~U[2026-01-31 23:59:59.999999Z], "EUR")
    ingest!(account, :pending, ~U[2026-01-01 00:00:00Z], "GBP")

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "banking:read"])

    assert {:error, {:currency_mismatch, %{transaction_id: id, expected: "USD", got: "EUR"}}} =
             start_february(account, tenant, actor)

    assert id == first.id
    assert [] = Banking.list_bank_reconciliations!(tenant: tenant.id, actor: actor)
  end

  test "beginning and completing an empty statement each require account and transaction reads",
       %{tenant: tenant} do
    account = account!(tenant)
    # Neither transaction contributes to the native book balance or currency check.
    ingest!(account, :pending, ~U[2026-02-01 00:00:00Z], "EUR")
    ingest!(account, :posted, ~U[2026-03-01 00:00:00Z], "GBP")

    restricted =
      for read_scope <- ["finance:read", "banking:read"] do
        Actor.for_api_client(tenant, scopes: [read_scope, "finance:write"])
      end

    for actor <- restricted do
      assert {:error, %Ash.Error.Forbidden{}} = start_february(account, tenant, actor)
    end

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "banking:read"])

    assert {:ok, statement} = start_february(account, tenant, actor)
    assert Decimal.equal?(statement.beginning_balance, 0)
    assert Decimal.equal?(statement.ending_book_balance, 0)

    for caller <- restricted do
      assert {:error, %Ash.Error.Forbidden{}} =
               CurrencyReconciliation.complete_statement(statement, account.id, caller)
    end

    assert {:ok, {:completed, %{status: "completed"}}} =
             CurrencyReconciliation.complete_statement(statement, account.id, actor)
  end

  test "feed Ash actions reject excess precision on creation, edits and legacy draft completion",
       %{tenant: tenant} do
    account = account!(tenant)

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "banking:read"])

    opts = [tenant: tenant.id, actor: actor]

    attrs = %{
      tenant_id: tenant.id,
      bank_account_id: account.id,
      statement_start_date: ~D[2026-01-01],
      statement_end_date: ~D[2026-01-31],
      statement_currency: "USD",
      functional_currency: "USD",
      statement_ending_balance: "100.004",
      fx_rate: 1,
      functional_statement_ending_balance: 100,
      functional_ending_book_balance: 100
    }

    assert {:error, create_error} = Banking.create_bank_reconciliation(attrs, opts)
    assert Exception.message(create_error) =~ "USD amounts can have at most 2 decimal places"

    draft = Banking.create_bank_reconciliation!(%{attrs | statement_ending_balance: 100}, opts)

    assert {:error, update_error} =
             Banking.update_bank_reconciliation(
               draft,
               %{statement_ending_balance: "100.004"},
               opts
             )

    assert Exception.message(update_error) =~ "USD amounts can have at most 2 decimal places"

    legacy =
      draft
      |> Ecto.Changeset.change(statement_ending_balance: Decimal.new("100.004"))
      |> Repo.update!()

    assert {:error, close_error} = Banking.complete_bank_reconciliation(legacy, %{}, opts)
    assert Exception.message(close_error) =~ "USD amounts can have at most 2 decimal places"
  end

  test "interactive foreign-currency snapshots honor finance read authority", %{tenant: tenant} do
    rate!(tenant.id, "EUR", "USD", "1.10")

    snapshot = fn actor ->
      CurrencyReconciliation.snapshot(
        tenant.id,
        "EUR",
        "USD",
        ~D[2026-07-14],
        Decimal.new(1),
        Decimal.new(1),
        actor: actor
      )
    end

    assert {:ok, _} = snapshot.(Actor.for_api_client(tenant, scopes: ["finance:read"]))

    assert {:error, %Ash.Error.Forbidden{}} =
             snapshot.(Actor.for_api_client(tenant, scopes: ["banking:read"]))

    assert {:error, %Ash.Error.Forbidden{}} = snapshot.(nil)
  end

  test "blocks foreign reconciliation when no usable rate exists", %{tenant: tenant} do
    assert {:error, :rate_unavailable} =
             CurrencyReconciliation.snapshot(
               tenant.id,
               "EUR",
               "USD",
               ~D[2026-07-14],
               Decimal.new("100"),
               Decimal.new("100")
             )
  end

  defp account!(tenant) do
    Banking.create_bank_account!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: Ash.UUID.generate(),
        name: "Checking",
        institution_name: "Bank",
        account_type: "checking",
        currency: "USD"
      },
      tenant: tenant.id
    )
  end

  defp start_february(account, tenant, actor) do
    CurrencyReconciliation.start_statement(
      account.id,
      tenant,
      ~D[2026-02-01],
      ~D[2026-02-28],
      Decimal.new(0),
      actor
    )
  end

  defp ingest!(account, status, posted_at, currency) do
    Banking.ingest_bank_transaction!(
      %{
        tenant_id: account.tenant_id,
        bank_account_id: account.id,
        canonical: %{
          "source_system" => "test",
          "source_id" => Ash.UUID.generate(),
          "status" => status,
          "amount" => "25",
          "currency" => currency,
          "posted_at" => posted_at
        }
      },
      tenant: account.tenant_id
    )
  end

  defp rate!(tenant_id, from_currency, to_currency, rate) do
    Finance.create_exchange_rate!(
      %{
        tenant_id: tenant_id,
        rate_date: ~D[2026-07-14],
        from_currency: from_currency,
        to_currency: to_currency,
        rate: Decimal.new(rate),
        source: "provider",
        source_reference: "reconciliation-#{from_currency}-#{to_currency}",
        observed_at: DateTime.utc_now()
      },
      authorize?: false,
      tenant: tenant_id
    )
  end
end

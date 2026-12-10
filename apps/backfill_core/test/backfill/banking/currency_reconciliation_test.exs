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

  describe "book_balance/5" do
    setup %{tenant: tenant} do
      account =
        Banking.create_bank_account!(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "checking",
            institution_name: "Test Bank",
            name: "Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      actor = Actor.for_api_client(tenant, scopes: ["finance:read"])
      %{account: account, actor: actor}
    end

    test "includes posted and reconciled amounts through the final microsecond of the end date",
         %{
           account: account,
           tenant: tenant,
           actor: actor
         } do
      ingest!(account, :posted, "12.50", ~U[2026-06-01 00:00:00Z])
      ingest!(account, :reconciled, "-2.75", ~U[2026-06-30 23:59:59.999999Z])
      ingest!(account, :pending, "20.00", ~U[2026-06-15 12:00:00Z], "EUR")
      ingest!(account, :posted, "30.00", ~U[2026-07-01 00:00:00Z])

      assert {:ok, amount} =
               CurrencyReconciliation.book_balance(
                 account,
                 ~D[2026-06-01],
                 ~D[2026-06-30],
                 tenant.id,
                 actor
               )

      assert Decimal.equal?(amount, Decimal.new("9.75"))
    end

    test "identifies the earliest transaction with a different currency", %{
      account: account,
      tenant: tenant,
      actor: actor
    } do
      ingest!(account, :reconciled, "16.00", ~U[2026-06-30 18:00:00Z], "GBP")
      %{id: id} = ingest!(account, :posted, "4.00", ~U[2026-06-30 10:00:00Z], "EUR")

      assert {:error, {:currency_mismatch, %{transaction_id: ^id, expected: "USD", got: "EUR"}}} =
               CurrencyReconciliation.book_balance(
                 account,
                 ~D[2026-06-30],
                 ~D[2026-06-30],
                 tenant.id,
                 actor
               )
    end

    test "requires transaction read permission even for the account's tenant", %{
      account: account,
      tenant: tenant
    } do
      ingest!(account, :posted, "8.00", ~U[2026-06-30 12:00:00Z])
      actor = Actor.for_api_client(tenant, scopes: ["banking:read"])

      assert {:error, %Ash.Error.Forbidden{}} =
               CurrencyReconciliation.book_balance(
                 account,
                 ~D[2026-06-30],
                 ~D[2026-06-30],
                 tenant.id,
                 actor
               )
    end

    test "returns a decimal zero for an empty period", %{
      account: account,
      tenant: tenant,
      actor: actor
    } do
      assert {:ok, %Decimal{} = balance} =
               CurrencyReconciliation.book_balance(
                 account,
                 ~D[2026-06-01],
                 ~D[2026-06-30],
                 tenant.id,
                 actor
               )

      assert Decimal.equal?(balance, Decimal.new(0))
    end
  end

  defp ingest!(account, status, amount, posted_at, currency \\ "USD") do
    Banking.ingest_bank_transaction!(
      %{
        tenant_id: account.tenant_id,
        bank_account_id: account.id,
        canonical: %{
          "source_system" => "test",
          "source_id" => Ash.UUID.generate(),
          "status" => status,
          "amount" => amount,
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

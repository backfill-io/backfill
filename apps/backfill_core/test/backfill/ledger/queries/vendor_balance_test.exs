# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.VendorBalanceTest do
  use Backfill.DataCase, async: true

  import Backfill.FinanceFixtures

  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.Queries.VendorBalance
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "vendor-#{Ecto.UUID.generate()}",
          name: "Balance test vendor",
          currency: "USD"
        },
        tenant: tenant.id,
        authorize?: false
      )

    %{tenant: tenant, vendor: vendor}
  end

  test "returns zero with no bills", %{tenant: tenant, vendor: vendor} do
    result = VendorBalance.balance(tenant.id, vendor.id)
    assert result.totals_by_currency == %{}
    assert Decimal.equal?(result.net_balance, Decimal.new(0))
    assert VendorBalance.open_bill_count(tenant.id, vendor.id) == 0
  end

  test "keeps payments and credits in their own currency", %{tenant: tenant, vendor: vendor} do
    bill!(tenant, vendor.id, "USD", %{
      amount_paid: Decimal.new(40),
      amount_remaining: Decimal.new(60),
      payment_status: :partially_paid
    })

    bill!(tenant, vendor.id, "EUR")

    ingest_vendor_credit!(
      %{
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        approval_status: "approved",
        tenant_id: tenant.id,
        vendor_id: vendor.id,
        currency: "EUR",
        total_amount: Decimal.new(20)
      },
      tenant: tenant.id,
      authorize?: false
    )

    result = VendorBalance.balance(tenant.id, vendor.id)

    assert is_nil(result.balance_due)
    assert is_nil(result.net_balance)
    assert Decimal.equal?(result.totals_by_currency["USD"].net_balance, Decimal.new(60))
    assert Decimal.equal?(result.totals_by_currency["EUR"].net_balance, Decimal.new(80))
    assert VendorBalance.open_bill_count(tenant.id, vendor.id) == 2
  end

  test "only approved vendor credits reduce payables", %{tenant: tenant, vendor: vendor} do
    bill!(tenant, vendor.id, "USD")

    for status <- ~w(draft pending_approval rejected void) do
      ingest_vendor_credit!(
        %{
          tenant_id: tenant.id,
          vendor_id: vendor.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          approval_status: status,
          total_amount: Decimal.new(30),
          currency: "USD"
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    assert Decimal.eq?(VendorBalance.balance(tenant.id, vendor.id).net_balance, 100)
  end

  test "unused payments offset only the matching vendor and currency", %{
    tenant: tenant,
    vendor: vendor
  } do
    bill!(tenant, vendor.id, "USD")

    payment = %{
      tenant_id: tenant.id,
      vendor_id: vendor.source_id,
      source_system: "test",
      amount: Decimal.new(20),
      currency: "USD",
      status: :completed,
      approval_status: :approved
    }

    for attrs <- [
          %{metadata: %{"allocations" => %{"first" => "10", "second" => "5"}}},
          %{vendor_id: vendor.id, currency: "EUR"},
          %{source_system: "another"},
          %{status: :pending},
          %{status: :void},
          %{approval_status: :draft},
          %{bill_id: "fully-paid"}
        ] do
      create_canonical_bill_payment!(
        payment |> Map.merge(attrs) |> Map.put(:source_id, Ecto.UUID.generate()),
        tenant: tenant.id,
        authorize?: false
      )
    end

    result = VendorBalance.balance(tenant.id, vendor.id)
    assert is_nil(result.net_balance)
    assert Decimal.eq?(result.totals_by_currency["USD"].balance_due, 100)
    assert Decimal.eq?(result.totals_by_currency["USD"].unapplied_payments, 5)
    assert Decimal.eq?(result.totals_by_currency["USD"].net_balance, 95)
    assert Decimal.eq?(result.totals_by_currency["EUR"].net_balance, -20)
  end

  test "resolves imported references without leaking another provider's bills", %{
    tenant: tenant,
    vendor: vendor
  } do
    bill!(tenant, vendor.source_id, "USD")
    bill!(tenant, vendor.source_id, "USD", %{source_system: "other-provider"})

    result = VendorBalance.balance(tenant.id, vendor.id)

    assert result.currency == "USD"
    assert Decimal.equal?(result.balance_due, Decimal.new(100))
    assert VendorBalance.open_bill_count(tenant.id, vendor.id) == 1
  end

  defp bill!(tenant, reference, currency, attrs \\ %{}) do
    create_canonical_vendor_bill!(
      Map.merge(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "bill-#{Ecto.UUID.generate()}",
          vendor_id: reference,
          currency: currency,
          total_amount: Decimal.new(100),
          amount_paid: Decimal.new(0),
          amount_remaining: Decimal.new(100),
          approval_status: :approved,
          payment_status: :unpaid,
          bill_date: ~D[2026-01-01]
        },
        attrs
      ),
      tenant: tenant.id,
      authorize?: false
    )
  end
end

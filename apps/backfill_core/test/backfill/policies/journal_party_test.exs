# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.JournalPartyTest do
  use Backfill.DataCase, async: false

  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.LedgerCI.ExecutionManifests
  alias Backfill.Policies
  alias Backfill.Policies.ExecutionInputs
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture(with_default_chart: true)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "C1",
            "name" => "Sample Customer"
          }
        },
        tenant: tenant.id
      )

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "vendor-123456789",
          name: "Sample Vendor"
        },
        tenant: tenant.id
      )

    %{tenant: tenant, customer: customer, vendor: vendor}
  end

  test "ID-only documents use the same memo from live and captured inputs without changing lines",
       ctx do
    customer = %{"customer_id" => ctx.customer.id}
    vendor = %{"vendor_id" => ctx.vendor.id}

    for {pack, payload, memo} <- [
          {Policies.InvoicePack, customer, "Invoice for Sample Customer"},
          {Policies.PaymentPack, customer, "Payment from Sample Customer"},
          {Policies.CreditMemoPack, customer, "Credit Memo for Sample Customer"},
          {Policies.SalesReceiptPack, customer, "Sales Receipt - Sample Customer"},
          {Policies.RefundReceiptPack, customer, "Refund to Sample Customer"},
          {Policies.IncomePack, customer, "Income - Sample Customer"},
          {Policies.VendorBillPack, vendor, "Bill from Sample Vendor"},
          {Policies.BillPaymentPack, vendor, "Payment to Sample Vendor"},
          {Policies.VendorCreditPack, vendor, "Vendor Credit from Sample Vendor"},
          {Policies.ExpensePack, vendor, "Expense - Sample Vendor"}
        ] do
      {version, config} = resolve(ctx.tenant, pack, payload)
      manifest = config.manifest_components |> Jason.encode!() |> Jason.decode!()
      assert {:ok, replay} = ExecutionInputs.from_manifest(manifest, version)

      assert {:ok, original} = pack.execute(version, Map.delete(config, :journal_party_name))
      assert {:ok, result} = pack.execute(version, config)
      assert result.entry.memo == memo
      assert result.lines == original.lines
      assert {:ok, ^result} = pack.execute(version, replay.execution_config)
    end
  end

  test "document names take precedence and blank names allow a linked name", ctx do
    payload = %{
      "customer" => %{"id" => ctx.customer.id, "name" => "At sale"},
      "customer_name" => "Flat"
    }

    assert memo(ctx.tenant, Policies.InvoicePack, payload) == "Invoice for At sale"
    blank = put_in(payload, ["customer", "name"], "  ")
    assert memo(ctx.tenant, Policies.InvoicePack, blank) == "Invoice for Flat"

    assert memo(ctx.tenant, Policies.InvoicePack, Map.delete(blank, "customer_name")) ==
             "Invoice for Sample Customer"
  end

  test "payments retain the recorded customer when only legacy metadata is available", ctx do
    payment = %{"metadata" => %{"customer_name" => "Recorded customer"}}
    assert memo(ctx.tenant, Policies.PaymentPack, payment) == "Payment from Recorded customer"

    named = Map.put(payment, "customer_name", "On document")
    assert memo(ctx.tenant, Policies.PaymentPack, named) == "Payment from On document"
  end

  test "foreign and missing links keep each pack's fallback", ctx do
    other = TenantsFixtures.tenant_fixture(with_default_chart: true)

    assert memo(other, Policies.PaymentPack, %{"customer_id" => ctx.customer.id}) ==
             "Payment from Unknown Customer"

    assert memo(other, Policies.BillPaymentPack, %{"vendor_id" => ctx.vendor.id}) ==
             "Payment to Unknown Vendor"

    assert memo(ctx.tenant, Policies.SalesReceiptPack, %{"customer_id" => Ecto.UUID.generate()}) ==
             "Sales Receipt - Cash Customer"
  end

  test "external IDs require the document's source and connection", ctx do
    payload = %{"vendor_id" => ctx.vendor.source_id, "source_system" => "test"}
    assert memo(ctx.tenant, Policies.VendorBillPack, payload) == "Bill from Sample Vendor"

    for wrong <- [
          %{"source_system" => "other"},
          %{"connection_id" => Ecto.UUID.generate()},
          %{"connection_id" => "bad"}
        ] do
      assert memo(ctx.tenant, Policies.VendorBillPack, Map.merge(payload, wrong)) ==
               "Bill from Unknown Vendor"
    end
  end

  test "a resolved name cannot trigger a vendor rule", ctx do
    {version, config} = resolve(ctx.tenant, Policies.ExpensePack, %{"vendor_id" => ctx.vendor.id})
    target = Ecto.UUID.generate()

    rule = %{
      status: "active",
      policy_type: "custom",
      policy_config: %{
        "rule_type" => "vendor_match",
        "conditions" => %{"vendor_pattern" => "Sample Vendor"},
        "target_account_id" => target
      }
    }

    config = %{config | posting_rules: [rule]}

    assert {:ok, result} = Policies.ExpensePack.execute(version, config)
    assert result.entry.memo == "Expense - Sample Vendor"
    refute Enum.any?(result.lines, &(&1.account_id == target))

    named = put_in(version.payload["vendor_name"], ctx.vendor.name)
    assert {:ok, explicit} = Policies.ExpensePack.execute(named, config)
    assert Enum.any?(explicit.lines, &(&1.account_id == target))
  end

  defp memo(tenant, pack, payload) do
    {version, config} = resolve(tenant, pack, payload)
    {:ok, result} = pack.execute(version, config)
    result.entry.memo
  end

  defp resolve(tenant, pack, payload) do
    version = %CanonicalVersion{
      id: Ecto.UUID.generate(),
      tenant_id: tenant.id,
      currency: "USD",
      total_amount: Decimal.new("25"),
      document_date: ~D[2026-01-31],
      payload: payload
    }

    policy = %{id: Ecto.UUID.generate(), module: pack}
    %{execution_config: config} = ExecutionManifests.resolve(version, policy, tenant, :auto_post)
    {version, config}
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.VendorTest do
  use Backfill.DataCase, async: true

  alias Backfill.Domains.Finance
  alias Backfill.Domains.Ledger
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    Backfill.Repo.put_tenant(tenant.id)
    {:ok, tenant: tenant}
  end

  describe "create_canonical_vendor/2" do
    test "creates a vendor with valid attributes", %{tenant: tenant} do
      default_expense_account_id = Ecto.UUID.generate()
      accounts_payable_account_id = Ecto.UUID.generate()

      attrs = %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "vendor-001",
        name: "Test Vendor",
        company_name: "Test Vendor LLC",
        email: "vendor@example.com",
        phone: "555-1234",
        currency: "USD",
        default_expense_account_id: default_expense_account_id,
        accounts_payable_account_id: accounts_payable_account_id,
        category_ids: ["services"]
      }

      {:ok, vendor} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      assert vendor.name == "Test Vendor"
      assert vendor.company_name == "Test Vendor LLC"
      assert vendor.email == "vendor@example.com"
      assert vendor.default_expense_account_id == default_expense_account_id
      assert vendor.accounts_payable_account_id == accounts_payable_account_id
      assert vendor.category_ids == ["services"]
      assert vendor.source_system == "manual"
      assert vendor.source_id == "vendor-001"
    end

    test "creates vendor from canonical ingest shape", %{tenant: tenant} do
      default_expense_account_id = Ecto.UUID.generate()
      accounts_payable_account_id = Ecto.UUID.generate()

      attrs = %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "api",
          "source_id" => "canonical-vendor-001",
          "name" => "Canonical Vendor",
          "company_name" => "Canonical Vendor LLC",
          "currency" => "USD",
          "default_expense_account_id" => default_expense_account_id,
          "accounts_payable_account_id" => accounts_payable_account_id,
          "category_ids" => ["preferred"]
        }
      }

      {:ok, vendor} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      assert vendor.name == "Canonical Vendor"
      assert vendor.company_name == "Canonical Vendor LLC"
      assert vendor.default_expense_account_id == default_expense_account_id
      assert vendor.accounts_payable_account_id == accounts_payable_account_id
      assert vendor.category_ids == ["preferred"]
    end

    test "requires name", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "vendor-no-name"
      }

      assert {:error, _} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)
    end

    test "requires source_system", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_id: "vendor-002",
        name: "Missing Source System"
      }

      assert {:error, _} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)
    end

    test "requires source_id", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "manual",
        name: "Missing Source ID"
      }

      assert {:error, _} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)
    end

    test "creates vendor with address", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "quickbooks",
        source_id: "qb-vendor-001",
        name: "Address Vendor",
        address: %{
          "line1" => "123 Main St",
          "city" => "Boston",
          "state" => "MA",
          "postal_code" => "02101",
          "country" => "US"
        }
      }

      {:ok, vendor} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      {:ok, [billing]} =
        Finance.get_default_billing_address("vendor", vendor.id, tenant: tenant.id)

      assert billing.city == "Boston"
      assert billing.postal_code == "02101"
      assert billing.line1 == "123 Main St"
      assert billing.country == "US"
      assert billing.is_default_billing == true
    end

    test "creates vendor with tax IDs", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "tax-vendor-001",
        name: "Tax ID Vendor",
        tax_ids: [
          %{"type" => "EIN", "value" => "12-3456789"}
        ]
      }

      {:ok, vendor} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      assert length(vendor.tax_ids) == 1
      assert hd(vendor.tax_ids)["type"] == "EIN"
    end

    test "creates vendor with structured 1099 TIN fields from canonical ingest", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "api",
          "source_id" => "structured-tin-vendor-001",
          "name" => "Structured TIN Vendor",
          "tax_id_number" => "12-3456789",
          "tax_id_type" => "EIN"
        }
      }

      {:ok, vendor} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      assert vendor.tax_id_number == "123456789"
      assert vendor.tax_id_type == :ein
    end

    test "upserts only supplied tax fields and still normalizes replacements", %{tenant: tenant} do
      opts = [tenant: tenant.id]

      identity = %{
        tenant_id: tenant.id,
        connection_id: ConnectionDefaults.ensure_api_connection_id!(tenant),
        source_system: "api",
        source_id: Ecto.UUID.generate(),
        name: "Tax ID vendor"
      }

      original =
        Ledger.create_canonical_vendor!(
          Map.merge(identity, %{tax_id_number: "000000001", tax_id_type: :ein}),
          opts
        )

      direct = Ledger.create_canonical_vendor!(Map.put(identity, :name, "Renamed"), opts)
      assert direct.id == original.id
      assert direct.tax_id_number == "000000001"
      assert direct.tax_id_type == :ein

      canonical = Map.new(identity, fn {key, value} -> {to_string(key), value} end)

      replaced =
        Ledger.create_canonical_vendor!(
          %{tenant_id: tenant.id, canonical: Map.put(canonical, "tax_id_number", "00-0000002")},
          opts
        )

      assert replaced.id == original.id
      assert replaced.tax_id_number == "000000002"
      assert replaced.tax_id_type == :ein

      retyped =
        Ledger.create_canonical_vendor!(
          %{tenant_id: tenant.id, canonical: Map.put(canonical, "tax_id_type", "SSN")},
          opts
        )

      assert retyped.id == original.id
      assert retyped.tax_id_number == "000000002"
      assert retyped.tax_id_type == :ssn
    end

    test "creates vendor with metadata", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "meta-vendor-001",
        name: "Metadata Vendor",
        metadata: %{
          "payment_terms" => "Net 30",
          "1099_eligible" => true
        }
      }

      {:ok, vendor} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      assert vendor.metadata["payment_terms"] == "Net 30"
    end
  end

  describe "list_canonical_vendors/1" do
    test "returns all vendors for tenant", %{tenant: tenant} do
      {:ok, _} =
        Ledger.create_canonical_vendor(
          %{tenant_id: tenant.id, source_system: "manual", source_id: "v1", name: "Vendor 1"},
          tenant: tenant.id
        )

      {:ok, _} =
        Ledger.create_canonical_vendor(
          %{tenant_id: tenant.id, source_system: "manual", source_id: "v2", name: "Vendor 2"},
          tenant: tenant.id
        )

      {:ok, vendors} = Ledger.list_canonical_vendors(tenant: tenant.id)

      assert length(vendors) >= 2
      names = Enum.map(vendors, & &1.name)
      assert "Vendor 1" in names
      assert "Vendor 2" in names
    end
  end

  describe "get_canonical_vendor/2" do
    test "retrieves vendor by ID", %{tenant: tenant} do
      {:ok, vendor} =
        Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "get-v1",
            name: "Get Vendor"
          },
          tenant: tenant.id
        )

      {:ok, found} = Ledger.get_canonical_vendor(vendor.id, tenant: tenant.id)

      assert found.id == vendor.id
      assert found.name == "Get Vendor"
    end

    test "returns error for non-existent ID", %{tenant: tenant} do
      assert {:error, _} = Ledger.get_canonical_vendor(Ecto.UUID.generate(), tenant: tenant.id)
    end
  end

  describe "source identity" do
    test "creates separate vendors with different source_ids", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "manual-vendor-001",
        name: "First Manual Vendor"
      }

      {:ok, vendor1} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      attrs2 = %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "manual-vendor-002",
        name: "Second Manual Vendor"
      }

      {:ok, vendor2} = Ledger.create_canonical_vendor(attrs2, tenant: tenant.id)

      assert vendor1.id != vendor2.id
    end

    test "creates separate vendors with different source_systems", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "quickbooks",
        source_id: "vendor-001",
        name: "QuickBooks Vendor"
      }

      {:ok, vendor1} = Ledger.create_canonical_vendor(attrs, tenant: tenant.id)

      attrs2 = %{
        tenant_id: tenant.id,
        source_system: "stripe",
        source_id: "vendor-001",
        name: "Stripe Vendor"
      }

      {:ok, vendor2} = Ledger.create_canonical_vendor(attrs2, tenant: tenant.id)

      assert vendor1.id != vendor2.id
      assert vendor1.source_system == "quickbooks"
      assert vendor2.source_system == "stripe"
    end
  end

  describe "tenant isolation" do
    test "vendors from one tenant are not visible to another" do
      tenant1 = TenantsFixtures.tenant_fixture()
      tenant2 = TenantsFixtures.tenant_fixture()

      {:ok, _} =
        Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant1.id,
            source_system: "manual",
            source_id: "iso-v1",
            name: "Tenant1 Vendor"
          },
          tenant: tenant1.id
        )

      {:ok, tenant2_vendors} = Ledger.list_canonical_vendors(tenant: tenant2.id)

      refute Enum.any?(tenant2_vendors, &(&1.name == "Tenant1 Vendor"))
    end
  end
end

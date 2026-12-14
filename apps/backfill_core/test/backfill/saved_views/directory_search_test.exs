# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DirectorySearchTest do
  use Backfill.DataCase

  import Backfill.TenantsFixtures

  alias Backfill.Csv.ExportFile
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.SavedViewsFixtures

  test "customer datasets and CSV match email substrings and retain source ID search" do
    tenant = tenant_fixture()

    for {id, name, email} <- [
          {"customer-1", "Alpine", "billing@example.test"},
          {"customer-2", "Birch", "accounts@example.test"}
        ] do
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "api",
            "source_id" => id,
            "name" => name,
            "email" => email
          }
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    assert %{"name" => "Alpine", "email" => "billing@example.test", "phone" => nil} =
             matching_row(tenant, :customers, %{"q" => "ILLING"})

    assert %{"name" => "Birch"} = matching_row(tenant, :customers, %{"search" => "customer-2"})
  end

  test "vendor datasets and CSV match email substrings and retain source ID search" do
    tenant = tenant_fixture()

    for {id, name, email} <- [
          {"vendor-1", "Cedar", "orders@example.test"},
          {"vendor-2", "Dogwood", "remittance@example.test"}
        ] do
      Ledger.create_canonical_vendor!(
        %{tenant_id: tenant.id, source_system: "api", source_id: id, name: name, email: email},
        tenant: tenant.id,
        authorize?: false
      )
    end

    assert %{"name" => "Dogwood", "email" => "remittance@example.test", "phone" => nil} =
             matching_row(tenant, :vendors, %{"search" => "MITTANCE"})

    assert %{"name" => "Cedar"} = matching_row(tenant, :vendors, %{"q" => "vendor-1"})
  end

  test "item datasets and CSV match description substrings and retain SKU search" do
    tenant = tenant_fixture()

    for {sku, name, description} <- [
          {"SVC-01", "Installation", "Customer onboarding"},
          {"SVC-02", "Maintenance", "Quarterly inspection"}
        ] do
      Finance.create_canonical_item!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "api",
            "source_id" => name,
            "name" => name,
            "sku" => sku,
            "description" => description,
            "type" => "service"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    assert %{"name" => "Installation", "sku" => "SVC-01", "preferred_vendor_id" => nil} =
             matching_row(tenant, :items, %{"q" => "ONBOARD"})

    assert %{"name" => "Maintenance"} = matching_row(tenant, :items, %{"search" => "svc-02"})
  end

  defp matching_row(tenant, scope, filters) do
    view =
      SavedViewsFixtures.saved_view_fixture(%{
        tenant_id: tenant.id,
        scope: scope,
        filters: filters
      })

    assert {:ok, %{rows: [row], total_count: 1}} = DatasetExecutor.execute(view, tenant.id)

    actor = Backfill.Actor.for_api_client(tenant, scopes: ["reports:read"])
    assert {:ok, _id, file, 1} = DatasetExecutor.export(view, actor, "dataset")
    path = Path.join([hd(ExportFile.base_dirs([])), tenant.id, file])
    on_exit(fn -> File.rm(path) end)

    csv = File.read!(path)
    assert csv =~ row["name"]
    assert csv == DatasetExecutor.to_csv(scope, [row])
    row
  end
end

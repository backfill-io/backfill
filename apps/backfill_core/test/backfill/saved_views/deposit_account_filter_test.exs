# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DepositAccountFilterTest do
  use Backfill.DataCase

  import Backfill.TenantsFixtures

  alias Backfill.Csv.ExportFile
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.SavedViewsFixtures

  setup do
    tenant = tenant_fixture()
    bank = account(tenant, "Bank")
    cash = account(tenant, "Cash")
    deposit(tenant, bank, "DEP-BANK", ~D[2026-04-08])
    deposit(tenant, cash, "DEP-CASH", ~D[2026-04-08])
    deposit(tenant, bank, "DEP-EARLIER", ~D[2026-04-07])

    view =
      SavedViewsFixtures.saved_view_fixture(%{
        tenant_id: tenant.id,
        scope: :deposits,
        filters: %{"account" => bank.id, "from" => "2026-04-08"}
      })

    %{tenant: tenant, view: view}
  end

  test "the destination account and date restrict both paginated rows and streamed CSV", %{
    tenant: tenant,
    view: view
  } do
    assert {:ok, %{rows: [row], total_count: 1}} =
             DatasetExecutor.execute(view, tenant.id, limit: 1)

    assert row["document_number"] == "DEP-BANK"
    assert row["deposit_to_account_id"] == view.filters["account"]
    assert row["line_count"] == "0"
    assert row["total_amount"] == "410.00"

    actor = Backfill.Actor.for_api_client(tenant, scopes: ["reports:read"])
    assert {:ok, _id, file, 1} = DatasetExecutor.export(view, actor, "dataset")
    path = Path.join([hd(ExportFile.base_dirs([])), tenant.id, file])
    on_exit(fn -> File.rm(path) end)

    csv = File.read!(path)
    assert csv == DatasetExecutor.to_csv(:deposits, [row])
    assert csv =~ "DEP-BANK"
    refute csv =~ "DEP-CASH"
    refute csv =~ "DEP-EARLIER"
  end

  test "only a blank account clears the restriction", %{tenant: tenant, view: view} do
    blank = %{view | filters: %{"account" => ""}}
    assert {:ok, %{total_count: 3}} = DatasetExecutor.execute(blank, tenant.id)

    for id <- ["invalid", false] do
      invalid = %{view | filters: %{"account" => id}}
      assert {:ok, %{total_count: 0, rows: []}} = DatasetExecutor.execute(invalid, tenant.id)
    end
  end

  defp account(tenant, name) do
    Ledger.create_canonical_account!(
      %{tenant_id: tenant.id, source_system: "api", source_id: name, name: name, type: "asset"},
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp deposit(tenant, account, number, date) do
    Banking.create_canonical_deposit!(
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: number,
        document_number: number,
        currency: "USD",
        total_amount: Decimal.new("410.00"),
        deposit_date: date,
        status: :deposited,
        deposit_to_account_id: account.id,
        line_count: 0
      },
      tenant: tenant.id,
      authorize?: false
    )
  end
end

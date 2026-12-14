# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.SalesOrderApprovalStatusTest do
  use Backfill.DataCase

  import Backfill.TenantsFixtures

  alias Backfill.Connectors.Csv.Parser
  alias Backfill.Domains.Procurement
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.SavedViewsFixtures

  test "exports the stored sales order approval status in datasets and CSV" do
    tenant = tenant_fixture()

    attrs = %{
      tenant_id: tenant.id,
      source_system: "api",
      source_id: "so-approval",
      document_number: "SO-001",
      status: :open,
      approval_status: :pending_approval,
      currency: "USD",
      total_amount: Decimal.new("615.00"),
      issued_at: ~U[2026-04-15 16:00:00Z]
    }

    {:ok, order} =
      Procurement.create_canonical_sales_order(attrs, tenant: tenant.id, authorize?: false)

    view =
      SavedViewsFixtures.saved_view_fixture(%{
        tenant_id: tenant.id,
        scope: :sales_orders,
        filters: %{"status" => "open"}
      })

    assert {:ok, %{rows: [row], total_count: 1}} =
             DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

    assert row["id"] == order.id
    assert row["status"] == "open"
    assert row["approval_status"] == "pending_approval"

    csv = DatasetExecutor.to_csv(:sales_orders, [row])
    {headers, [values]} = Parser.preview(csv)
    csv_row = Map.new(Enum.zip(headers, values))

    assert csv_row["status"] == "open"
    assert csv_row["approval_status"] == "pending_approval"
  end
end

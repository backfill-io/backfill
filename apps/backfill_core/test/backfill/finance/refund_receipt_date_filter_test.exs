# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.RefundReceiptDateFilterTest do
  use Backfill.DataCase

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.Finance.SalesList
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.SavedViewsFixtures

  setup do
    tenant = tenant_fixture()
    actor = Actor.for_api_client(tenant, scopes: ["finance:read"])

    for {number, timestamp, document_date} <- [
          {"RR-1", ~U[2026-07-11 23:59:59.999999Z], ~D[2026-07-12]},
          {"RR-2", ~U[2026-07-12 00:00:00.000000Z], ~D[2026-07-02]},
          {"RR-3", ~U[2026-07-12 12:00:00.000000Z], ~D[2026-07-02]},
          {"RR-4", ~U[2026-07-12 23:59:59.999999Z], ~D[2026-07-02]},
          {"RR-5", ~U[2026-07-13 00:00:00.000000Z], ~D[2026-07-12]}
        ] do
      create_refund_receipt!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: number,
          document_number: number,
          total_amount: Decimal.new("10.00"),
          currency: "USD",
          document_date: document_date,
          effective_date: ~D[2026-07-07],
          refund_date: timestamp
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    %{tenant: tenant, actor: actor}
  end

  test "the list filters the displayed refund timestamp through the last microsecond", ctx do
    day = ~D[2026-07-12]
    assert numbers(ctx, date_from: day, date_to: day) == ~w(RR-2 RR-3 RR-4)
    assert numbers(ctx, date_from: "2026-07-12") == ~w(RR-2 RR-3 RR-4 RR-5)
    assert numbers(ctx, date_to: "2026-07-12") == ~w(RR-1 RR-2 RR-3 RR-4)
    assert numbers(ctx, []) == ~w(RR-1 RR-2 RR-3 RR-4 RR-5)
  end

  test "saved datasets include the entire refund day and exclude the next midnight", ctx do
    view =
      SavedViewsFixtures.saved_view_fixture(%{
        tenant_id: ctx.tenant.id,
        scope: :refund_receipts,
        filters: %{"from" => "2026-07-12", "to" => "2026-07-12"}
      })

    assert {:ok, %{rows: rows}} =
             DatasetExecutor.execute(view, ctx.tenant.id, limit: 10, offset: 0)

    assert Enum.map(rows, & &1["document_number"]) == ~w(RR-4 RR-3 RR-2)
  end

  defp numbers(ctx, filters) do
    ctx.tenant.id
    |> SalesList.refund_receipts(ctx.actor, filters, {"refund_date", :asc})
    |> Ash.read!()
    |> Enum.map(& &1.document_number)
  end
end

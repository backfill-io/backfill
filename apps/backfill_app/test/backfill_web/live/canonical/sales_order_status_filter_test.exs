# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesOrderStatusFilterTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Procurement

  setup [:register_and_log_in_user]

  test "filters sales orders by every supported status", %{conn: conn, tenant: tenant} do
    statuses = [
      :partially_fulfilled,
      :draft,
      :open,
      :fulfilled,
      :partially_invoiced,
      :invoiced,
      :closed,
      :canceled,
      :void
    ]

    orders =
      Enum.map(statuses, fn status ->
        attrs = %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "so-#{status}",
          document_number: "SO-#{status}",
          status: status,
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          issued_at: ~U[2026-04-15 16:00:00Z]
        }

        {:ok, order} =
          Procurement.create_canonical_sales_order(attrs, tenant: tenant.id, authorize?: false)

        {status, order.id}
      end)

    Enum.each(orders, fn {status, id} ->
      {:ok, _view, html} = live(conn, ~p"/sales-orders?status=#{status}")

      visible_ids =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(tr[phx-click="select_record"][phx-value-id]))
        |> LazyHTML.attribute("phx-value-id")

      assert length(visible_ids) == 1
      assert visible_ids == [id]
    end)
  end
end

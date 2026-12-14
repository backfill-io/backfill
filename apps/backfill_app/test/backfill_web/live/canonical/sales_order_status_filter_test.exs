# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesOrderStatusFilterTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Ash.Resource.Info
  alias Backfill.Contracts.Surface.SalesOrderProjectionMetadata
  alias Backfill.Domains.Procurement
  alias Backfill.Resources.Finance.SalesOrder
  alias Backfill.SavedViews.DatasetExecutor

  setup [:register_and_log_in_user]

  test "lists and datasets agree on every sales order status", %{conn: conn, tenant: tenant} do
    statuses = Info.attribute(SalesOrder, :status).constraints[:one_of]
    options = SalesOrderProjectionMetadata.status_filter_options()
    assert MapSet.new(options, &elem(&1, 1)) == MapSet.new(statuses, &Atom.to_string/1)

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

    {:ok, view, _} = live(conn, ~p"/sales-orders")
    render_change(view, "filter_change", %{"status" => "open"})
    assert has_element?(view, "tr[phx-value-id='#{orders[:open]}']")
    refute has_element?(view, "tr[phx-value-id='#{orders[:draft]}']")
    render_click(view, "clear_filters", %{})
    assert has_element?(view, "tr[phx-value-id='#{orders[:draft]}']")

    send(view.pid, {"filter_change", %{"search" => "SO-draft"}})
    assert has_element?(view, "tr[phx-value-id='#{orders[:draft]}']")
    refute has_element?(view, "tr[phx-value-id='#{orders[:open]}']")

    Enum.each(orders, fn {status, id} ->
      {:ok, _view, html} = live(conn, ~p"/sales-orders?status=#{status}")

      visible_ids =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(tr[phx-click="select_record"][phx-value-id]))
        |> LazyHTML.attribute("phx-value-id")

      assert visible_ids == [id]

      for key <- ["status", "status_filter"] do
        saved = %{scope: :sales_orders, filters: %{key => Atom.to_string(status)}}

        assert {:ok, %{rows: [%{"id" => ^id}], total_count: 1}} =
                 DatasetExecutor.execute(saved, tenant.id)
      end
    end)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesOrderCustomerSearchTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Finance, Platform, Procurement}
  alias Backfill.SavedViews.DatasetExecutor

  setup [:register_and_log_in_user]

  test "customer name searches keep the same orders on the list and in a reopened view", %{
    conn: conn,
    tenant: tenant
  } do
    customer = customer(tenant, "Northwind Controls")
    first = order(tenant, "101", customer.id)
    second = order(tenant, "102", customer.id)
    order(tenant, "103", customer.id, :draft)
    order(tenant, "104", customer(tenant, "Northwind Supply").id)

    other = Backfill.TenantsFixtures.tenant_fixture()
    order(other, "105", customer(other, "Northwind Controls").id)

    filters = %{"q" => "WiNd CoN", "status" => "open"}
    expected = Enum.sort([first.id, second.id])
    {:ok, view, _} = live(conn, ~p"/sales-orders?#{filters}")
    assert visible_ids(view) == expected

    view |> element("button[phx-click=open_save_view_modal]") |> render_click()

    view
    |> form("form[phx-submit=save_current_view]", %{"name" => "Open orders"})
    |> render_submit()

    [saved] =
      Platform.list_saved_views_for_scope!(:sales_orders,
        tenant: tenant.id,
        actor: conn.assigns.actor
      )

    assert saved.filters == filters
    {:ok, reopened, _} = live(conn, ~p"/sales-orders")
    render_click(reopened, "load_saved_view", %{"id" => saved.id})
    assert URI.decode_query(URI.parse(assert_patch(reopened)).query) == filters
    assert visible_ids(reopened) == expected

    assert {:ok, %{rows: rows}} = DatasetExecutor.execute(saved, tenant.id)
    assert Enum.sort(Enum.map(rows, & &1["id"])) == expected
  end

  test "document and source searches still find orders without a customer", %{
    conn: conn,
    tenant: tenant
  } do
    match = order(tenant, "201", nil)
    order(tenant, "202", nil)

    for search <- ["so-201", "external-201"] do
      {:ok, view, _} = live(conn, ~p"/sales-orders?q=#{search}")
      assert visible_ids(view) == [match.id]
    end
  end

  defp visible_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#sales-orders-table tr[phx-value-id]")
    |> LazyHTML.attribute("phx-value-id")
    |> Enum.sort()
  end

  defp customer(tenant, name) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: tenant.id,
        canonical: %{
          "source_system" => "api",
          "source_id" => Ecto.UUID.generate(),
          "name" => name
        }
      },
      tenant: tenant.id
    )
  end

  defp order(tenant, number, customer_id, status \\ :open) do
    Procurement.create_canonical_sales_order!(
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: "external-" <> number,
        document_number: "SO-" <> number,
        customer_id: customer_id,
        status: status,
        currency: "USD",
        total_amount: Decimal.new("25.00"),
        issued_at: ~U[2026-04-15 16:00:00Z]
      },
      tenant: tenant.id
    )
  end
end

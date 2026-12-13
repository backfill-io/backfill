# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.SalesOrders.TotalUpdateTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias BackfillWeb.Canonical.SalesOrderLive.Form

  setup %{conn: conn} do
    client = api_client_fixture()

    actor =
      Backfill.Actor.for_api_client(client.tenant,
        scopes: client.scopes,
        api_client_id: client.id,
        api_client_name: client.name
      )

    params = %{
      "document_number" => "SO-1",
      "status" => "draft",
      "currency" => "USD",
      "issued_at" => "2026-04-24"
    }

    line = %{"description" => "Service", "quantity" => "2", "rate" => "50.00"}
    {:ok, order} = Form.create_sales_order(client.tenant, params, [line], actor)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{client.token}")
      |> put_req_header("content-type", "application/json")

    {:ok, conn: conn, order: order}
  end

  test "rejects a conflicting total on a draft with saved lines", %{conn: conn, order: order} do
    response = put(conn, "/v1/sales_orders/#{order.id}", %{"total_amount" => "125.00"})

    assert response.status == 422
    assert json_response(response, 422)["code"] == "validation_error"

    fetched = get(conn, "/v1/sales_orders/#{order.id}")
    data = json_response(fetched, 200)["data"]

    assert data["total_amount"] == "100.00"
    assert [line] = data["lines"]
    assert Decimal.eq?(Decimal.new(line["amount"]), Decimal.new("100"))
  end

  test "allows a rename with an equivalent total", %{conn: conn, order: order} do
    response =
      put(conn, "/v1/sales_orders/#{order.id}", %{
        "document_number" => "SO-2",
        "total_amount" => "100.0"
      })

    assert json_response(response, 200)["data"]["document_number"] == "SO-2"
  end
end

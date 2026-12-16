# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Items.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.Item

  describe "GET /v1/items" do
    test "returns empty list when no items", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/items")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns items list", %{conn: conn} do
      client = api_client_fixture()
      _item = item_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/items")

      assert %{
               "object" => "list",
               "data" => [item],
               "pagination" => _
             } = json_response(conn, 200)

      assert item["object"] == "item"
      assert item["data"]["name"] == "Test Item"
      assert item["data"]["product_id"] =~ "test-item-"
      assert item["data"]["type"] == "service"
    end

    test "filters by name", %{conn: conn} do
      client = api_client_fixture()
      _widget = item_fixture(client.tenant, %{name: "Widget Pro"})
      _gadget = item_fixture(client.tenant, %{name: "Gadget Plus"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/items?name=Widget")

      assert %{"data" => items} = json_response(conn, 200)
      assert length(items) == 1
      assert hd(items)["data"]["name"] == "Widget Pro"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for i <- 1..3 do
        item_fixture(client.tenant, %{name: "Item #{i}"})
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/items?limit=2&page=1")

      assert %{
               "data" => items,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(items) == 2
    end

    test "rejects invalid filters", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/items?type=unknown")

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{"type" => _}
             } = json_response(conn, 422)
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/items")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/items/:id" do
    test "returns a single item", %{conn: conn} do
      client = api_client_fixture()
      item = item_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/items/#{item.id}")

      response = json_response(conn, 200)
      assert response["object"] == "item"
      assert response["id"] == item.id
      assert response["data"]["name"] == "Test Item"
      assert response["data"]["product_id"] == item.source_id
    end

    test "returns 404 for non-existent item", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/items/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  test "existing item access requires read scope before the lookup", %{conn: conn} do
    writer = api_client_fixture(%{scopes: ["finance:write"]})
    item = item_fixture(writer.tenant)
    path = "/v1/items/#{item.id}"
    conn = bearer_auth(conn, writer)

    for response <- [
          get(conn, "/v1/items"),
          get(conn, path),
          put(conn, path, %{"name" => "Changed"}),
          delete(conn, path)
        ] do
      assert %{
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:read' scope"
             } = json_response(response, 403)
    end
  end

  describe "POST /v1/items" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/items", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "finance:write alone can reference accounts in the authenticated tenant", %{conn: conn} do
      writer = api_client_fixture(%{scopes: ["finance:write"]})
      reader = api_client_fixture(%{tenant: writer.tenant, scopes: ["finance:read"]})

      accounts = account_refs_fixture(writer.tenant)

      item =
        conn
        |> bearer_auth(writer)
        |> post("/v1/items", Map.put(accounts, "name", "Stock item"))
        |> json_response(201)

      assert Map.take(item["data"], Map.keys(accounts)) == accounts

      account = get(bearer_auth(conn, writer), "/v1/accounts/#{accounts["revenue_account_id"]}")
      assert account.status in [403, 404]

      assert conn |> bearer_auth(reader) |> get("/v1/items/#{item["id"]}") |> json_response(200) ==
               item
    end

    test "finance:write alone cannot link unknown or cross-tenant accounts", %{conn: conn} do
      writer = api_client_fixture(%{scopes: ["finance:write"]})
      local = account_fixture(writer.tenant, "revenue")
      foreign = account_fixture(api_client_fixture().tenant, "expense")

      for id <- [foreign.id, Ecto.UUID.generate(), "not-an-id"] do
        response =
          conn
          |> bearer_auth(writer)
          |> post("/v1/items", %{
            "name" => "Stock item",
            "revenue_account_id" => local.id,
            "expense_account_id" => id
          })

        assert %{
                 "code" => "validation_error",
                 "details" => %{"accounts" => "Invalid item account reference"}
               } =
                 json_response(response, 422)
      end
    end

    test "creates an item via contract-backed ingest params", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/items", %{
          "product_id" => "prod-api-#{System.unique_integer([:positive])}",
          "name" => "API Created Item",
          "type" => "service",
          "unit_price" => "42.50",
          "is_sold" => true,
          "preferred_vendor_id" => "vendor-preferred",
          "class_id" => "class-services",
          "locations" => [
            %{
              "location_id" => "loc-main",
              "quantity_on_hand" => "12",
              "reorder_point" => "3"
            }
          ]
        })

      response = json_response(conn, 201)
      assert response["object"] == "item"
      assert response["data"]["name"] == "API Created Item"
      assert response["data"]["product_id"]
      assert response["data"]["type"] == "service"
      assert response["data"]["preferred_vendor_id"] == "vendor-preferred"
      assert response["data"]["class_id"] == "class-services"

      assert response["data"]["locations"] == [
               %{
                 "location_id" => "loc-main",
                 "quantity_on_hand" => "12",
                 "reorder_point" => "3"
               }
             ]
    end
  end

  describe "PUT /v1/items/:id" do
    test "repairs account assignments and preserves location inventory on quantity edits", %{
      conn: conn
    } do
      client = api_client_fixture()
      locations = [%{"location_id" => "warehouse", "quantity_on_hand" => "4"}]

      item =
        conn
        |> bearer_auth(client)
        |> post("/v1/items", %{
          "name" => "Stock item",
          "type" => "good",
          "is_sold" => true,
          "track_inventory" => true,
          "quantity_on_hand" => "12.5",
          "reorder_point" => "3",
          "locations" => locations
        })
        |> json_response(201)

      assert item["data"]["quantity_on_hand"] == "12.5"
      assert item["data"]["reorder_point"] == "3"

      accounts = account_refs_fixture(client.tenant)
      edits = Map.merge(accounts, %{"quantity_on_hand" => "0", "reorder_point" => "2.5"})

      updated =
        conn
        |> bearer_auth(client)
        |> put("/v1/items/#{item["id"]}", edits)
        |> json_response(200)

      assert Map.take(updated["data"], Map.keys(edits)) == edits
      assert updated["data"]["locations"] == locations

      assert conn |> bearer_auth(client) |> get("/v1/items/#{item["id"]}") |> json_response(200) ==
               updated
    end

    test "rejects malformed and cross-tenant account references on create and update", %{
      conn: conn
    } do
      client = api_client_fixture()
      other = api_client_fixture()
      item = item_fixture(client.tenant)
      account = account_fixture(other.tenant, "revenue")

      for id <- ["not-an-id", account.id, %{"id" => account.id}, [account.id]] do
        params = %{"name" => "Stock item", "revenue_account_id" => id}

        for response <- [
              post(bearer_auth(conn, client), "/v1/items", params),
              put(bearer_auth(conn, client), "/v1/items/#{item.id}", params)
            ] do
          assert %{"code" => "validation_error"} = json_response(response, 422)
        end
      end
    end

    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/items/#{Ecto.UUID.generate()}", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "updates item foundation fields", %{conn: conn} do
      client = api_client_fixture()
      item = item_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/items/#{item.id}", %{
          "preferred_vendor_id" => "vendor-updated",
          "class_id" => "class-updated",
          "locations" => [
            %{
              "location_id" => "loc-secondary",
              "quantity_on_hand" => "4",
              "reorder_point" => "1"
            }
          ]
        })

      response = json_response(conn, 200)
      assert response["object"] == "item"
      assert response["data"]["preferred_vendor_id"] == "vendor-updated"
      assert response["data"]["class_id"] == "class-updated"

      assert response["data"]["locations"] == [
               %{
                 "location_id" => "loc-secondary",
                 "quantity_on_hand" => "4",
                 "reorder_point" => "1"
               }
             ]
    end

    test "returns 422 for an invalid type", %{conn: conn} do
      client = api_client_fixture()
      item = item_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/items/#{item.id}", %{"type" => "bundle"})

      assert %{
               "status" => "error",
               "details" => %{"type" => "must be good or service"}
             } = json_response(conn, 422)
    end
  end

  describe "DELETE /v1/items/:id" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/items/#{Ecto.UUID.generate()}")

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "deletes an item", %{conn: conn} do
      client = api_client_fixture()
      item = item_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/items/#{item.id}")

      response = json_response(conn, 200)
      assert response["deleted"] == true
    end

    test "returns 404 for non-existent item", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/items/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  defp item_fixture(tenant, attrs \\ %{}) do
    revenue_account = account_fixture(tenant, "revenue")

    canonical =
      Map.merge(
        %{
          "source_system" => "test",
          "source_id" => "test-item-#{System.unique_integer([:positive])}",
          "name" => "Test Item",
          "revenue_account_id" => revenue_account.id
        },
        attrs |> Enum.map(fn {k, v} -> {to_string(k), v} end) |> Map.new()
      )

    {:ok, item} =
      Ash.create(
        Item,
        %{tenant_id: tenant.id, canonical: canonical},
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    item
  end

  defp account_refs_fixture(tenant) do
    %{
      "revenue_account_id" => account_fixture(tenant, "revenue").id,
      "expense_account_id" => account_fixture(tenant, "expense").id,
      "asset_account_id" => account_fixture(tenant, "asset").id,
      "cogs_account_id" => account_fixture(tenant, "expense").id
    }
  end

  defp account_fixture(tenant, type) do
    {:ok, account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "item-#{type}-#{System.unique_integer([:positive])}",
          name: "Item #{type}",
          type: type,
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    account
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

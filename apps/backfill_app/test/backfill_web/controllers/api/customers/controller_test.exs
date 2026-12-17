# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Customers.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.Finance

  describe "GET /v1/customers" do
    test "returns empty list when no customers", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/customers")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns customers list", %{conn: conn} do
      client = api_client_fixture()
      _customer = customer_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/customers")

      assert %{
               "object" => "list",
               "data" => [customer],
               "pagination" => _
             } = json_response(conn, 200)

      assert customer["object"] == "customer"
      assert customer["data"]["name"] == "Test Customer"
    end

    test "filters by name", %{conn: conn} do
      client = api_client_fixture()
      _alice = customer_fixture(client.tenant, %{"name" => "Alice Smith"})
      _bob = customer_fixture(client.tenant, %{"name" => "Bob Jones"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/customers?name=Alice")

      assert %{"data" => customers} = json_response(conn, 200)
      assert length(customers) == 1
      assert hd(customers)["data"]["name"] == "Alice Smith"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for i <- 1..3 do
        customer_fixture(client.tenant, %{"name" => "Customer #{i}"})
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/customers?limit=2&page=1")

      assert %{
               "data" => customers,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(customers) == 2
    end

    test "rejects malformed pagination params", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/customers?limit=abc&page=0")

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{
                 "limit" => "must be an integer",
                 "page" => "must be greater than or equal to 1"
               }
             } = json_response(conn, 422)
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/customers")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/customers/:id" do
    test "returns a single customer", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/customers/#{customer.id}")

      response = json_response(conn, 200)
      assert response["object"] == "customer"
      assert response["id"] == customer.id
      assert response["data"]["name"] == "Test Customer"
    end

    test "returns 404 for non-existent customer", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/customers/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/customers" do
    test "accepts object metadata and returns the serialized customer", %{conn: conn} do
      client = api_client_fixture()
      metadata = %{"region" => "west"}

      customer =
        conn
        |> bearer_auth(client)
        |> post("/v1/customers", %{"name" => "Example Customer", "metadata" => metadata})
        |> json_response(201)

      assert customer["object"] == "customer"
      assert customer["data"]["name"] == "Example Customer"
      assert Jason.decode!(customer["data"]["metadata"]) == metadata
      assert {:ok, _} = Ecto.UUID.cast(customer["data"]["customer_id"])
    end

    test "retries return the original generated customer identity", %{conn: conn} do
      client = api_client_fixture()

      create = fn ->
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "customer-create-retry")
        |> post("/v1/customers", Jason.encode!(%{"name" => "Example Customer"}))
      end

      first = create.() |> json_response(201)
      replay = create.()
      assert get_resp_header(replay, "idempotency-replayed") == ["true"]
      assert json_response(replay, 201) == first
    end

    test "create cannot target a previous customer's source identity", %{conn: conn} do
      client = api_client_fixture()

      create = fn attrs ->
        conn |> bearer_auth(client) |> post("/v1/customers", attrs) |> json_response(201)
      end

      first = create.(%{"name" => "First Customer"})
      source_id = first["data"]["customer_id"]

      second =
        create.(%{
          "name" => "Second Customer",
          "customer_id" => source_id,
          "source_id" => source_id
        })

      refute first["id"] == second["id"]
      refute second["data"]["customer_id"] == source_id

      assert Finance.get_canonical_customer!(first["id"], tenant: client.tenant.id).name ==
               "First Customer"
    end

    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/customers", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end
  end

  describe "PUT /v1/customers/:id" do
    test "updates the legacy exemption and status together only when supplied", %{conn: conn} do
      client = api_client_fixture()

      customer =
        customer_fixture(client.tenant, %{
          "tax_exempt_status" => "pending",
          "category_ids" => ["retail"]
        })

      path = "/v1/customers/#{customer.id}"
      conn = bearer_auth(conn, client)

      update = fn body ->
        updated = conn |> put(path, body) |> json_response(200)
        assert conn |> get(path) |> json_response(200) == updated
        updated["data"]
      end

      assert %{"tax_exempt_status" => "pending", "category_ids" => "[]"} =
               update.(%{"category_ids" => []})

      assert %{"tax_exempt" => "true", "tax_exempt_status" => "exempt"} =
               update.(%{"tax_exempt" => true})

      assert %{"tax_exempt" => "false", "tax_exempt_status" => "none"} =
               update.(%{"tax_exempt" => false})
    end

    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/customers/#{Ecto.UUID.generate()}", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "updates customer billing and shipping addresses in the update action", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/customers/#{customer.id}", %{
          "billing_address" => %{
            "line1" => "100 Billing Way",
            "city" => "Austin",
            "state" => "TX"
          },
          "shipping_address" => %{
            "line1" => "200 Shipping St",
            "city" => "Dallas",
            "state" => "TX"
          }
        })

      assert %{"object" => "customer"} = json_response(conn, 200)

      assert {:ok, [billing]} =
               Finance.get_default_billing_address("customer", customer.id,
                 tenant: client.tenant.id
               )

      assert {:ok, [shipping]} =
               Finance.get_default_shipping_address("customer", customer.id,
                 tenant: client.tenant.id
               )

      assert billing.line1 == "100 Billing Way"
      assert billing.city == "Austin"
      assert shipping.line1 == "200 Shipping St"
      assert shipping.city == "Dallas"
    end
  end

  describe "DELETE /v1/customers/:id" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/customers/#{Ecto.UUID.generate()}")

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "deletes a customer", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/customers/#{customer.id}")

      response = json_response(conn, 200)
      assert response["object"] == "customer"
      assert response["deleted"] == true
    end

    test "returns 404 for non-existent customer", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/customers/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  test "individual reads and mutations return not found for another tenant's customer", %{
    conn: conn
  } do
    caller = api_client_fixture()
    owner = api_client_fixture()
    customer = customer_fixture(owner.tenant)
    path = "/v1/customers/#{customer.id}"

    for response <- [
          get(bearer_auth(conn, caller), path),
          put(bearer_auth(conn, caller), path, %{"name" => "Changed"}),
          delete(bearer_auth(conn, caller), path)
        ] do
      assert %{"code" => "not_found", "message" => "Customer not found"} =
               json_response(response, 404)
    end

    assert Finance.get_canonical_customer!(customer.id, tenant: owner.tenant.id).name ==
             customer.name
  end

  test "a client without finance read cannot fetch or mutate its tenant's customer", %{conn: conn} do
    writer = api_client_fixture(%{scopes: ["finance:write"]})
    customer = customer_fixture(writer.tenant)
    path = "/v1/customers/#{customer.id}"

    for response <- [
          get(bearer_auth(conn, writer), path),
          put(bearer_auth(conn, writer), path, %{"name" => "Changed"}),
          delete(bearer_auth(conn, writer), path)
        ] do
      assert %{"code" => "server_error", "message" => "Failed to fetch customer"} =
               json_response(response, 500)
    end

    assert Finance.get_canonical_customer!(customer.id, tenant: writer.tenant.id).name ==
             customer.name
  end

  defp customer_fixture(tenant, attrs \\ %{}) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical:
            Map.merge(
              %{
                "source_id" => "test-cust-#{System.unique_integer([:positive])}",
                "source_system" => "test",
                "name" => "Test Customer",
                "currency" => "USD"
              },
              attrs
            )
        },
        tenant: tenant.id,
        authorize?: false
      )

    customer
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

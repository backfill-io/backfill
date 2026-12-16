# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Deposits.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.Ledger
  alias Backfill.Inbound.Finance.DepositWorkflow
  alias Backfill.Resources.Finance.Deposit
  alias Backfill.Test.TenantRecords

  describe "GET /v1/deposits" do
    test "returns empty list when no deposits", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/deposits")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns deposit list", %{conn: conn} do
      client = api_client_fixture()
      _deposit = deposit_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/deposits")

      assert %{
               "object" => "list",
               "data" => [deposit],
               "pagination" => _
             } = json_response(conn, 200)

      assert deposit["object"] == "deposit"
      assert deposit["data"]["source_id"] =~ "test-dep-"
      assert deposit["data"]["currency"] == "USD"
      assert deposit["data"]["status"] == "deposited"
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()
      _pending = deposit_fixture(client.tenant, %{status: "pending"})
      _deposited = deposit_fixture(client.tenant, %{status: "deposited"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/deposits?status=pending")

      assert %{"data" => deposits} = json_response(conn, 200)
      assert length(deposits) == 1
      assert hd(deposits)["data"]["status"] == "pending"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for _i <- 1..3 do
        deposit_fixture(client.tenant)
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/deposits?limit=2&page=1")

      assert %{
               "data" => deposits,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(deposits) == 2
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/deposits")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/deposits/:id" do
    test "returns a single deposit with canonical line items", %{conn: conn} do
      client = api_client_fixture()
      cash = account_fixture(client.tenant, "asset", "cash")

      assert {:ok, %{document_id: deposit_id}} =
               DepositWorkflow.process(client.tenant, %{
                 "deposit_id" => "dep-show-1",
                 "source_system" => "api",
                 "document_number" => "DEP-SHOW-1",
                 "currency" => "USD",
                 "total_amount" => "250.00",
                 "deposit_date" => "2026-04-08",
                 "status" => "deposited",
                 "deposit_to_account_id" => cash.id,
                 "line_items" => [
                   %{
                     "line_number" => 1,
                     "line_key" => "pay-show-line-1",
                     "line_ref" => "pay-show-line-1",
                     "source_document_type" => "payment",
                     "source_document_id" => "pay-show-1",
                     "description" => "Customer payment",
                     "amount" => "250.00",
                     "account_id" => Ecto.UUID.generate()
                   }
                 ]
               })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/deposits/#{deposit_id}")

      response = json_response(conn, 200)
      assert response["object"] == "deposit"
      assert response["id"] == deposit_id
      assert response["data"]["source_id"] == "dep-show-1"
      assert response["data"]["document_number"] == "DEP-SHOW-1"
      assert response["data"]["status"] == "deposited"

      assert [line_item] = response["data"]["line_items"]
      assert line_item["line_number"] == 1
      assert line_item["source_document_type"] == "payment"
      assert line_item["source_document_id"] == "pay-show-1"
      assert line_item["amount"] == "250.00"
    end

    test "returns 404 for non-existent deposit", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/deposits/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/deposits" do
    test "creates a deposit through the workflow and returns projected data", %{conn: conn} do
      client = api_client_fixture()
      cash = account_fixture(client.tenant, "asset", "cash")
      revenue = account_fixture(client.tenant, "revenue", "sales")

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/deposits", %{
          "document_number" => "DEP-POST-1",
          "currency" => "USD",
          "total_amount" => "325.00",
          "deposit_date" => "2026-04-09",
          "memo" => "API-created deposit",
          "deposit_to_account_id" => cash.id,
          "line_items" => [
            %{
              "line_key" => "deposit-other-line-1",
              "line_ref" => "deposit-other-line-1",
              "source_document_type" => "other",
              "description" => "Other funds",
              "amount" => "325.00",
              "account_id" => revenue.id
            }
          ]
        })

      response = json_response(conn, 201)
      assert response["object"] == "deposit"
      assert response["data"]["document_number"] == "DEP-POST-1"
      assert response["data"]["source_system"] == "api"
      assert response["data"]["memo"] == "API-created deposit"
      assert response["data"]["status"] == "deposited"
      assert Decimal.equal?(Decimal.new(response["data"]["total_amount"]), Decimal.new("325.00"))
      assert length(response["data"]["line_items"]) == 1
    end
  end

  describe "PUT /v1/deposits/:id" do
    test "keeps omitted lines and persists an explicitly empty lines list", %{conn: conn} do
      client = api_client_fixture()
      revenue = account_fixture(client.tenant, "revenue", "sales")

      line = %{
        "line_key" => "deposit-line-1",
        "line_ref" => "deposit-line-1",
        "source_document_type" => "other",
        "amount" => "450.00",
        "account_id" => revenue.id
      }

      deposit = deposit_fixture(client.tenant, %{lines: [line]})
      path = "/v1/deposits/#{deposit.id}"
      conn = bearer_auth(conn, client)

      assert %{"data" => %{"line_items" => [_]}} =
               conn |> put(path, %{"memo" => "Keep lines"}) |> json_response(200)

      assert %{"data" => %{"line_items" => []}} =
               conn |> put(path, %{"lines" => []}) |> json_response(200)

      assert %{"data" => %{"line_items" => []}} = conn |> get(path) |> json_response(200)
    end

    test "requires a separate request to void a deposit", %{conn: conn} do
      client = api_client_fixture()
      deposit = deposit_fixture(client.tenant)
      path = "/v1/deposits/#{deposit.id}"

      mixed =
        conn
        |> bearer_auth(client)
        |> put(path, %{"status" => "void", "memo" => "Edit first"})

      assert %{"code" => "validation_error", "details" => %{"status" => _}} =
               json_response(mixed, 422)

      assert TenantRecords.get!(client.tenant.id, Deposit, deposit.id).status == deposit.status

      voided = conn |> bearer_auth(client) |> put(path, %{"status" => "void"})
      assert %{"data" => %{"status" => "void"}} = json_response(voided, 200)
    end

    test "updates a deposit through the workflow", %{conn: conn} do
      client = api_client_fixture()
      deposit = deposit_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/deposits/#{deposit.id}", %{
          "document_number" => "DEP-UPDATED",
          "memo" => "Updated deposit"
        })

      response = json_response(conn, 200)
      assert response["object"] == "deposit"
      assert response["data"]["document_number"] == "DEP-UPDATED"
      assert response["data"]["memo"] == "Updated deposit"
    end
  end

  describe "DELETE /v1/deposits/:id" do
    test "deletes a deposit through the workflow", %{conn: conn} do
      client = api_client_fixture()
      deposit = deposit_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/deposits/#{deposit.id}")

      assert %{"id" => id, "object" => "deposit", "deleted" => true} =
               json_response(conn, 200)

      assert id == deposit.id
    end
  end

  defp deposit_fixture(tenant, attrs \\ %{}) do
    source_id = "test-dep-#{System.unique_integer([:positive])}"
    cash = account_fixture(tenant, "asset", "cash")

    payload =
      %{
        "deposit_id" => source_id,
        "source_id" => source_id,
        "source_system" => "test",
        "document_number" => "DEP-#{System.unique_integer([:positive])}",
        "currency" => "USD",
        "total_amount" => "450.00",
        "deposit_date" => "2026-04-07",
        "status" => "deposited",
        "deposit_to_account_id" => cash.id,
        "lines" => []
      }
      |> Map.merge(Map.new(attrs, fn {key, value} -> {to_string(key), value} end))

    assert {:ok, result} = DepositWorkflow.process(tenant, payload)
    TenantRecords.get!(tenant.id, Deposit, result.document_id)
  end

  defp account_fixture(tenant, type, sub_type) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "deposit-#{type}-#{System.unique_integer([:positive])}",
        name: "Deposit #{type} account",
        type: type,
        sub_type: sub_type,
        active: true
      },
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

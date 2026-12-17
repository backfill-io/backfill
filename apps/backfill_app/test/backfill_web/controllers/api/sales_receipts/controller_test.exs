# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.SalesReceipts.ControllerTest do
  use BackfillWeb.ConnCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query
  import Backfill.ApiClientsFixtures

  alias Backfill.Actor
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.SalesReceiptWorkflow
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion}
  alias Backfill.Resources.Finance.SalesReceipt
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.RunPoliciesWorker

  describe "GET /v1/sales_receipts" do
    test "returns empty list when no sales receipts", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/sales_receipts")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns sales receipts list with projected canonical fields", %{conn: conn} do
      client = api_client_fixture()
      receipt = sales_receipt_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/sales_receipts")

      assert %{
               "object" => "list",
               "data" => [record],
               "pagination" => _
             } = json_response(conn, 200)

      assert record["object"] == "sales_receipt"
      assert record["data"]["currency"] == "USD"
      assert record["data"]["source_id"] == receipt.source_id
      assert record["data"]["status"] == "draft"
      assert Map.has_key?(record["data"], "subtotal")
      assert Map.has_key?(record["data"], "tax_amount")
      assert Map.has_key?(record["data"], "discount_amount")
      refute Map.has_key?(record["data"], "totals")
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()
      _draft = sales_receipt_fixture(client.tenant, %{approval_status: "draft"})
      _approved = sales_receipt_fixture(client.tenant, %{approval_status: "approved"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/sales_receipts?status=draft")

      assert %{"data" => receipts} = json_response(conn, 200)
      assert length(receipts) == 1
      assert hd(receipts)["data"]["status"] == "draft"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for _i <- 1..3 do
        sales_receipt_fixture(client.tenant)
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/sales_receipts?limit=2&page=1")

      assert %{
               "data" => receipts,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(receipts) == 2
    end

    test "rejects invalid filters", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/sales_receipts?status=missing")

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{"status" => _}
             } = json_response(conn, 422)
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/sales_receipts")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/sales_receipts/:id" do
    test "returns a single sales receipt with canonical lines", %{conn: conn} do
      client = api_client_fixture()

      assert {:ok, %{document_id: receipt_id}} =
               SalesReceiptWorkflow.process(client.tenant, %{
                 "receipt_id" => "sr-show-1",
                 "source_system" => "api",
                 "document_number" => "SR-SHOW-1",
                 "customer_id" => "cust-show-1",
                 "status" => "closed",
                 "currency" => "USD",
                 "total_amount" => "250.00",
                 "receipt_date" => "2026-04-01",
                 "memo" => "Projected receipt",
                 "sales_rep_id" => "rep_show",
                 "ship_method" => "ground",
                 "line_items" => [
                   %{
                     "line_type" => "service",
                     "description" => "Consulting",
                     "amount" => "250.00",
                     "quantity" => "1",
                     "unit_amount" => "250.00"
                   }
                 ]
               })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/sales_receipts/#{receipt_id}")

      response = json_response(conn, 200)
      assert response["object"] == "sales_receipt"
      assert response["id"] == receipt_id
      assert response["data"]["currency"] == "USD"
      assert response["data"]["source_id"] == "sr-show-1"
      assert response["data"]["memo"] == "Projected receipt"
      assert response["data"]["sales_rep_id"] == "rep_show"
      assert response["data"]["ship_method"] == "ground"

      assert [line] = response["data"]["lines"]
      assert line["amount"] == "250.00"
      assert line["currency"] == "USD"
      assert line["description"] == "Consulting"
      assert line["line_number"] == 1
      assert line["line_type"] == "service"
      assert line["quantity"] == "1"
      assert line["unit_amount"] == "250.00"
      assert response["data"]["subtotal"] == "250.00"
      assert Decimal.equal?(Decimal.new(response["data"]["tax_amount"]), Decimal.new("0"))
      assert Decimal.equal?(Decimal.new(response["data"]["discount_amount"]), Decimal.new("0"))
      refute Map.has_key?(response["data"], "totals")
    end

    test "returns 404 for non-existent sales receipt", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/sales_receipts/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end

    test "does not expose another tenant's sales receipt", %{conn: conn} do
      owner = api_client_fixture()
      other = api_client_fixture()
      receipt = versioned_sales_receipt_fixture(owner)

      hidden =
        conn
        |> bearer_auth(other)
        |> get("/v1/sales_receipts/#{receipt.id}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(hidden, 404)

      update =
        build_conn()
        |> bearer_auth(other)
        |> put("/v1/sales_receipts/#{receipt.id}", %{"memo" => "cross-tenant"})

      assert %{"status" => "error", "code" => "not_found"} = json_response(update, 404)

      delete =
        build_conn()
        |> bearer_auth(other)
        |> delete("/v1/sales_receipts/#{receipt.id}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(delete, 404)
    end
  end

  describe "POST /v1/sales_receipts" do
    test "sanitizes invalid provenance details", %{conn: conn} do
      client = api_client_fixture()
      revenue_account = account_fixture(client.tenant, "revenue", "sales")

      invalid =
        conn
        |> bearer_auth(client)
        |> post("/v1/sales_receipts", %{
          "currency" => "USD",
          "total_amount" => "20.00",
          "receipt_date" => "2026-04-01",
          "revenue_account_id" => revenue_account.id,
          "line_items" => [
            %{
              "line_key" => "duplicate-line",
              "line_ref" => "line-1",
              "amount" => "10.00",
              "account_id" => revenue_account.id
            },
            %{
              "line_key" => "duplicate-line",
              "line_ref" => "line-2",
              "amount" => "10.00",
              "account_id" => revenue_account.id
            }
          ]
        })

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{
                 "base" =>
                   "Sales receipt references and line details must resolve exactly within the authenticated tenant"
               }
             } = json_response(invalid, 422)

      refute invalid.resp_body =~ "sales_receipt_line_key_duplicate"
      refute invalid.resp_body =~ "invalid_provenance"
    end

    test "creates one draft with canonical, policy, audit, and retry evidence", %{conn: conn} do
      client = api_client_fixture()
      revenue_account = account_fixture(client.tenant, "revenue", "sales")
      key = "sales-receipt-create-#{System.unique_integer([:positive])}"

      payload = %{
        "document_number" => "SR-POST-1",
        "approval_status" => "approved",
        "status" => "approved",
        "currency" => "USD",
        "total_amount" => "180.00",
        "receipt_date" => "2026-04-01",
        "revenue_account_id" => revenue_account.id,
        "memo" => "API-created receipt",
        "sales_rep_id" => "rep_post",
        "ship_method" => "local_delivery",
        "line_items" => [
          %{
            "line_ref" => "api-line-1",
            "line_type" => "product",
            "description" => "Widget",
            "amount" => "180.00",
            "quantity" => "1",
            "unit_amount" => "180.00",
            "account_id" => revenue_account.id
          }
        ]
      }

      created =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/sales_receipts", payload)

      response = json_response(created, 201)
      assert response["object"] == "sales_receipt"
      assert response["data"]["status"] == "draft"
      assert response["data"]["document_number"] == "SR-POST-1"
      assert response["data"]["source_system"] == "api"
      assert response["data"]["revenue_account_id"] == revenue_account.id
      assert response["data"]["memo"] == "API-created receipt"
      assert response["data"]["sales_rep_id"] == "rep_post"
      assert response["data"]["ship_method"] == "local_delivery"
      assert Decimal.equal?(Decimal.new(response["data"]["total_amount"]), Decimal.new("180.00"))
      assert Decimal.equal?(Decimal.new(response["data"]["subtotal"]), Decimal.new("180.00"))
      assert Decimal.equal?(Decimal.new(response["data"]["tax_amount"]), Decimal.new("0"))
      assert Decimal.equal?(Decimal.new(response["data"]["discount_amount"]), Decimal.new("0"))
      refute Map.has_key?(response["data"], "totals")

      version =
        TenantRecords.one!(
          client.tenant.id,
          from(stored in CanonicalVersion,
            where: stored.document_id == ^response["id"] and stored.latest
          )
        )

      mutation = TenantRecords.get!(client.tenant.id, CanonicalMutation, version.mutation_id)
      assert version.provenance_coverage_state == :covered
      assert version.payload["approval_status"] == "draft"
      assert mutation.operation == :create
      assert mutation.result_version_id == version.id

      assert_enqueued(
        worker: RunPoliciesWorker,
        args: %{version_id: version.id, tenant_id: client.tenant.id}
      )

      assert Enum.count(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
               job.args["resource_id"] == response["id"] and
                 job.args["actor_type"] == "api_client" and
                 job.args["actor_id"] == client.id
             end) == 1

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/sales_receipts", payload)

      assert json_response(retry, 201) == response
      assert get_resp_header(retry, "idempotency-replayed") == ["true"]

      changed =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/sales_receipts", Map.put(payload, "total_amount", "181.00"))

      assert %{"code" => "idempotency_key_conflict"} = json_response(changed, 409)
      assert TenantRecords.count(client.tenant.id, SalesReceipt) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1
    end
  end

  describe "PUT /v1/sales_receipts/:id" do
    test "keeps omitted lines and persists an explicitly empty line_items list", %{conn: conn} do
      client = api_client_fixture()
      receipt = versioned_sales_receipt_fixture(client)
      path = "/v1/sales_receipts/#{receipt.id}"
      conn = bearer_auth(conn, client)

      assert %{"data" => %{"lines" => [_]}} =
               conn |> put(path, %{"memo" => "Keep lines"}) |> json_response(200)

      assert %{"data" => %{"lines" => []}} =
               conn |> put(path, %{"line_items" => []}) |> json_response(200)

      assert %{"data" => %{"lines" => []}} = conn |> get(path) |> json_response(200)
    end

    test "updates projected resource-backed fields", %{conn: conn} do
      client = api_client_fixture()
      receipt = versioned_sales_receipt_fixture(client)
      new_deposit_account = account_fixture(client.tenant, "asset", "cash")

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/sales_receipts/#{receipt.id}", %{
          "total_amount" => "300.00",
          "subtotal" => "275.00",
          "tax_amount" => "30.00",
          "discount_amount" => "5.00",
          "memo" => "Updated via API",
          "deposit_to_account_id" => new_deposit_account.id,
          "sales_rep_id" => "rep_update",
          "ship_method" => "pickup"
        })

      response = json_response(conn, 200)
      assert response["object"] == "sales_receipt"
      assert response["id"] == receipt.id
      assert response["data"]["memo"] == "Updated via API"
      assert response["data"]["deposit_to_account_id"] == new_deposit_account.id
      assert response["data"]["sales_rep_id"] == "rep_update"
      assert response["data"]["ship_method"] == "pickup"
      assert Decimal.equal?(Decimal.new(response["data"]["total_amount"]), Decimal.new("300.00"))
      assert Decimal.equal?(Decimal.new(response["data"]["subtotal"]), Decimal.new("275.00"))
      assert Decimal.equal?(Decimal.new(response["data"]["tax_amount"]), Decimal.new("30.00"))
      assert Decimal.equal?(Decimal.new(response["data"]["discount_amount"]), Decimal.new("5.00"))

      stored = TenantRecords.get!(client.tenant.id, SalesReceipt, receipt.id)
      assert stored.deposit_account_id == new_deposit_account.id
      assert Decimal.equal?(stored.subtotal, Decimal.new("275.00"))
      assert Decimal.equal?(stored.tax_amount, Decimal.new("30.00"))
      assert Decimal.equal?(stored.discount_amount, Decimal.new("5.00"))
    end
  end

  describe "sales receipt lifecycle endpoints" do
    test "submits a draft sales receipt for approval", %{conn: conn} do
      client = api_client_fixture()
      receipt = versioned_sales_receipt_fixture(client, %{approval_status: "draft"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/sales_receipts/#{receipt.id}/submit")

      response = json_response(conn, 200)
      assert response["object"] == "sales_receipt"
      assert response["data"]["status"] == "pending_approval"
    end

    test "approves a pending sales receipt", %{conn: conn} do
      tenant = Backfill.TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      client = api_client_fixture(%{tenant: tenant})
      receipt = versioned_sales_receipt_fixture(client, %{approval_status: "pending_approval"})

      response =
        conn
        |> bearer_auth(client)
        |> post("/v1/sales_receipts/#{receipt.id}/approve")
        |> json_response(200)

      assert response["id"] == receipt.id
      assert response["data"]["status"] == "closed"
      assert response["data"]["approval_status"] == "approved"
    end

    test "rejects a pending sales receipt", %{conn: conn} do
      client = api_client_fixture()

      receipt =
        versioned_sales_receipt_fixture(client, %{approval_status: "pending_approval"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/sales_receipts/#{receipt.id}/reject")

      response = json_response(conn, 200)
      assert response["data"]["status"] == "rejected"
    end

    test "voids a sales receipt", %{conn: conn} do
      client = api_client_fixture()
      receipt = versioned_sales_receipt_fixture(client, %{approval_status: "draft"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/sales_receipts/#{receipt.id}/void")

      response = json_response(conn, 200)
      assert response["data"]["status"] == "void"
    end

    test "returns 409 for an invalid lifecycle state", %{conn: conn} do
      tenant = Backfill.TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      client = api_client_fixture(%{tenant: tenant})
      receipt = versioned_sales_receipt_fixture(client, %{approval_status: "approved"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/sales_receipts/#{receipt.id}/submit")

      assert %{
               "status" => "error",
               "code" => "conflict",
               "message" => message
             } = json_response(conn, 409)

      assert message ==
               "Sales receipt command conflicts with its accepted identity or current head"
    end
  end

  describe "DELETE /v1/sales_receipts/:id" do
    test "deletes a sales receipt", %{conn: conn} do
      client = api_client_fixture()
      receipt = versioned_sales_receipt_fixture(client)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/sales_receipts/#{receipt.id}")

      response = json_response(conn, 200)
      assert response["deleted"] == true
    end

    test "returns 404 for non-existent sales receipt", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/sales_receipts/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  defp sales_receipt_fixture(tenant, attrs \\ %{}) do
    {:ok, receipt} =
      Ash.create(
        SalesReceipt,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "test-sr-#{System.unique_integer([:positive])}",
            currency: "USD",
            total_amount: Decimal.new("250.00"),
            receipt_date: ~D[2026-04-01],
            approval_status: "draft"
          },
          attrs
        ),
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    receipt
  end

  defp versioned_sales_receipt_fixture(client, attrs \\ %{}) do
    tenant = client.tenant
    revenue_account = account_fixture(tenant, "revenue", "sales")
    deposit_account = account_fixture(tenant, "asset", "cash")
    source_id = "test-versioned-sr-#{System.unique_integer([:positive])}"
    approval_status = Map.get(attrs, :approval_status, "draft")
    command_key = Ecto.UUID.generate()

    actor =
      Actor.for_api_client(tenant,
        api_client_id: "sales-receipt-controller-test",
        api_client_name: "Sales Receipt Controller Test",
        scopes: ["finance:read", "finance:write"]
      )

    assert {:ok, %{document_id: document_id}} =
             SalesReceiptWorkflow.process(
               tenant,
               %{
                 "receipt_id" => source_id,
                 "source_id" => source_id,
                 "source_system" => "api",
                 "currency" => "USD",
                 "total_amount" => "250.00",
                 "document_date" => "2026-04-01",
                 "effective_date" => "2026-04-01",
                 "receipt_date" => "2026-04-01",
                 "status" => approval_status,
                 "approval_status" => approval_status,
                 "revenue_account_id" => revenue_account.id,
                 "deposit_to_account_id" => deposit_account.id,
                 "lines" => [
                   %{
                     "line_ref" => "fixture-line-1",
                     "line_type" => "service",
                     "description" => "Fixture sale",
                     "amount" => "250.00",
                     "quantity" => "1",
                     "unit_amount" => "250.00",
                     "account_id" => revenue_account.id
                   }
                 ]
               },
               actor: actor,
               actor_provenance: [
                 surface: :api,
                 action: :create,
                 idempotency_key: command_key,
                 correlation_id: command_key,
                 executor_id: "SalesReceiptControllerTest:create"
               ],
               quarantine?: false
             )

    draft = Finance.get_sales_receipt!(document_id, tenant: tenant.id, actor: actor)

    case approval_status do
      "pending_approval" ->
        lifecycle_fixture!(tenant, actor, draft, :submit)

      "approved" ->
        pending = lifecycle_fixture!(tenant, actor, draft, :submit)
        lifecycle_fixture!(tenant, actor, pending, :approve)

      _draft ->
        draft
    end
  end

  defp lifecycle_fixture!(tenant, actor, receipt, action) do
    key = Ecto.UUID.generate()

    assert {:ok, updated} =
             SalesReceiptWorkflow.perform_action(tenant, receipt, action,
               actor: actor,
               actor_provenance: [
                 surface: :api,
                 action: action,
                 target_document_id: receipt.id,
                 idempotency_scope: "sales_receipt:api:command",
                 idempotency_key: key,
                 correlation_id: key,
                 executor_id: "SalesReceiptControllerTest:#{action}"
               ],
               quarantine?: false
             )

    updated
  end

  defp account_fixture(tenant, type, sub_type) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: "sales-receipt-account-#{System.unique_integer([:positive])}",
        name: "Sales Receipt #{type}",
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

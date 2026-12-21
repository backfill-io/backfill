# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BillPayments.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Actor
  alias Backfill.Inbound.Finance.BillPaymentWorkflow
  alias Backfill.Ledger.Reports.Form1099
  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Provenance.Specs.BillPayment, as: BillPaymentSpec
  alias Backfill.Resources.Finance.BillPayment
  alias Backfill.Test.TenantRecords

  @mutation_skip if GlMutationRegistry.registered_spec?(BillPaymentSpec),
                   do: false,
                   else: "BillPayment provenance spec is unregistered"

  describe "GET /v1/bill_payments" do
    test "returns empty list when no bill payments", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bill_payments")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns bill payments list", %{conn: conn} do
      client = api_client_fixture()
      _payment = bill_payment_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bill_payments")

      assert %{
               "object" => "list",
               "data" => [payment],
               "pagination" => _
             } = json_response(conn, 200)

      assert payment["object"] == "bill_payment"
      assert payment["data"]["source_id"] =~ "test-bp-"
      assert payment["data"]["vendor_id"]
      assert payment["data"]["currency"] == "USD"
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()
      _pending = bill_payment_fixture(client.tenant, %{status: "pending"})
      _completed = bill_payment_fixture(client.tenant, %{status: "completed"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bill_payments?status=pending")

      assert %{"data" => payments} = json_response(conn, 200)
      assert length(payments) == 1
      assert hd(payments)["data"]["status"] == "pending"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for _i <- 1..3 do
        bill_payment_fixture(client.tenant)
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bill_payments?limit=2&page=1")

      assert %{
               "data" => payments,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(payments) == 2
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/bill_payments")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/bill_payments/:id" do
    test "returns a single bill payment", %{conn: conn} do
      client = api_client_fixture()
      payment = bill_payment_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bill_payments/#{payment.id}")

      response = json_response(conn, 200)
      assert response["object"] == "bill_payment"
      assert response["id"] == payment.id
      assert response["data"]["source_id"] == payment.source_id
      assert response["data"]["currency"] == "USD"
    end

    test "returns 404 for non-existent bill payment", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bill_payments/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/bill_payments" do
    @tag skip: @mutation_skip
    test "creates a bill payment through the workflow and returns projected data", %{conn: conn} do
      client = api_client_fixture()
      vendor = vendor_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bill_payments", %{
          "source_id" => "bp-api-create",
          "vendor_id" => vendor.id,
          "amount" => "425.00",
          "currency" => "USD",
          "payment_date" => "2026-04-01",
          "payment_method" => "ach"
        })

      response = json_response(conn, 201)
      assert response["object"] == "bill_payment"
      assert response["data"]["source_id"] == "bp-api-create"
      assert response["data"]["status"] == "completed"
      assert response["data"]["vendor_id"] == vendor.id
      assert response["data"]["bill_id"] == nil
      assert response["data"]["payment_method"] == "ach"
      assert response["data"]["form_1099_type"] == nil
    end
  end

  describe "PUT /v1/bill_payments/:id" do
    @tag skip: @mutation_skip
    test "round-trips inherited eligibility when only the payment number changes", %{conn: conn} do
      client = api_client_fixture()
      conn = bearer_auth(conn, client)

      vendor =
        conn
        |> post("/v1/vendors", %{"name" => "Consultant", "metadata" => %{"is_1099" => true}})
        |> json_response(201)

      payment =
        conn
        |> post("/v1/bill_payments", %{
          "vendor_id" => vendor["id"],
          "amount" => "2100.00",
          "currency" => "USD",
          "payment_date" => "2026-04-01",
          "payment_method" => "ach"
        })
        |> json_response(201)

      id = payment["id"]
      path = "/v1/bill_payments/#{id}"
      assert [%{payments: [%{id: ^id}]}] = Form1099.generate(client.tenant.id, 2026).rows
      %{"data" => data} = conn |> get(path) |> json_response(200)
      refute Map.has_key?(data, "is_1099_eligible")
      refute Map.has_key?(data, "allocations")

      edited = conn |> put(path, Map.put(data, "payment_number", "BP-EDIT")) |> json_response(200)
      assert edited["data"]["payment_number"] == "BP-EDIT"
      refute Map.has_key?(edited["data"], "is_1099_eligible")
      assert [%{payments: [%{id: ^id}]}] = Form1099.generate(client.tenant.id, 2026).rows

      excluded = conn |> put(path, %{"is_1099_eligible" => false}) |> json_response(200)
      assert excluded["data"]["is_1099_eligible"] == false
      assert excluded["data"]["form_1099_type"] == "excluded"
      assert Form1099.generate(client.tenant.id, 2026).rows == []
    end

    @tag skip: @mutation_skip
    test "preserves explicit 1099 opt-outs until eligibility is restored", %{conn: conn} do
      client = api_client_fixture()
      vendor = vendor_fixture(client.tenant)
      conn = bearer_auth(conn, client)

      created =
        conn
        |> post("/v1/bill_payments", %{
          "vendor_id" => vendor.id,
          "amount" => "425.00",
          "currency" => "USD",
          "payment_date" => "2026-04-01",
          "payment_method" => "card",
          "form_1099_type" => "1099-NEC",
          "is_1099_eligible" => false
        })
        |> json_response(201)

      assert created["data"]["form_1099_type"] == "excluded"
      assert created["data"]["payment_method_type"] == "credit_card"
      path = "/v1/bill_payments/#{created["id"]}"

      edited = conn |> put(path, %{"payment_number" => "BP-EDIT"}) |> json_response(200)
      assert edited["data"]["form_1099_type"] == "excluded"

      included =
        conn
        |> put(path, %{"is_1099_eligible" => true, "payment_method" => "ach"})
        |> json_response(200)

      assert included["data"]["is_1099_eligible"] == true
      assert included["data"]["form_1099_type"] == nil
      assert included["data"]["payment_method_type"] == "ach"

      excluded = conn |> put(path, %{"is_1099_eligible" => false}) |> json_response(200)
      assert excluded["data"]["is_1099_eligible"] == false
      assert excluded["data"]["form_1099_type"] == "excluded"
    end

    @tag skip: @mutation_skip
    test "rejects empty allocations before applying any other edits", %{conn: conn} do
      client = api_client_fixture()
      payment = mutable_bill_payment_fixture(client)
      path = "/v1/bill_payments/#{payment.id}"
      conn = bearer_auth(conn, client)
      original = conn |> get(path) |> json_response(200)

      edited = put(conn, path, %{"allocations" => [], "payment_number" => "BP-INVALID"})

      assert %{"code" => "validation_error", "details" => %{"allocations" => _}} =
               json_response(edited, 422)

      assert conn |> get(path) |> json_response(200) == original
    end

    @tag skip: @mutation_skip
    test "updates a bill payment through the workflow", %{conn: conn} do
      client = api_client_fixture()
      payment = mutable_bill_payment_fixture(client)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/bill_payments/#{payment.id}", %{
          "payment_number" => "BP-UPDATED",
          "payment_method" => "check"
        })

      response = json_response(conn, 200)
      assert response["object"] == "bill_payment"
      assert response["data"]["payment_number"] == "BP-UPDATED"
      assert response["data"]["payment_method"] == "check"
    end
  end

  describe "DELETE /v1/bill_payments/:id" do
    @tag skip: @mutation_skip
    test "deletes a bill payment through the workflow", %{conn: conn} do
      client = api_client_fixture()
      payment = mutable_bill_payment_fixture(client)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/bill_payments/#{payment.id}")

      assert %{
               "id" => id,
               "object" => "bill_payment",
               "deleted" => true,
               "deletion_mode" => "tombstoned"
             } =
               json_response(conn, 200)

      assert id == payment.id
    end
  end

  defp bill_payment_fixture(tenant, attrs \\ %{}) do
    vendor = vendor_fixture(tenant)

    {:ok, payment} =
      Ash.create(
        BillPayment,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "test-bp-#{System.unique_integer([:positive])}",
            vendor_id: vendor.id,
            amount: Decimal.new("300.00"),
            currency: "USD",
            payment_date: ~D[2026-04-01],
            status: "pending"
          },
          attrs
        ),
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    payment
  end

  defp vendor_fixture(tenant) do
    {:ok, vendor} =
      Ash.create(
        Backfill.Resources.Finance.Vendor,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "test-vendor-#{System.unique_integer([:positive])}",
          name: "Test Vendor",
          currency: "USD"
        },
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    vendor
  end

  defp mutable_bill_payment_fixture(client) do
    vendor = vendor_fixture(client.tenant)
    command_key = Ecto.UUID.generate()

    actor =
      Actor.for_api_client(client.tenant,
        api_client_id: client.id,
        api_client_name: client.name,
        scopes: client.scopes
      )

    {:ok, result} =
      BillPaymentWorkflow.process(
        client.tenant,
        %{
          "vendor_id" => vendor.id,
          "amount" => "300",
          "currency" => "USD",
          "payment_date" => "2026-04-01",
          "status" => "completed"
        },
        actor: actor,
        actor_provenance: [
          surface: :api,
          action: :create,
          idempotency_key: command_key,
          correlation_id: command_key,
          executor_id: "BillPaymentControllerTest:create"
        ],
        quarantine?: false
      )

    TenantRecords.get!(client.tenant.id, BillPayment, result.document_id)
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

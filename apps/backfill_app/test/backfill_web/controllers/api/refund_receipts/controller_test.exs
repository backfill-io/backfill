# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.RefundReceipts.ControllerTest do
  use BackfillWeb.ConnCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query
  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.{Finance, Procurement}
  alias Backfill.Inbound.Finance.RefundReceiptWorkflow
  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion}
  alias Backfill.Resources.Finance.RefundReceipt
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.RunPoliciesWorker

  test "mechanically classifies every production REST RefundReceipt mutator" do
    routes =
      BackfillWeb.Router.__routes__()
      |> Enum.filter(&(&1.plug == BackfillWeb.Api.RefundReceipts.Controller))

    assert routes
           |> Enum.reject(&(&1.verb in [:get, "GET"]))
           |> Enum.map(fn route ->
             %{
               method: route.verb |> to_string() |> String.upcase(),
               path: route.path,
               controller_action: route.plug_opts
             }
           end)
           |> Enum.sort_by(&{&1.path, &1.controller_action}) ==
             GlMutationRegistry.refund_receipt_rest_mutators()
             |> Enum.map(&Map.drop(&1, [:provenance_action]))
             |> Enum.sort_by(&{&1.path, &1.controller_action})

    assert Enum.map(GlMutationRegistry.refund_receipt_rest_mutators(), & &1.provenance_action) ==
             [:create, :update, :delete]
  end

  describe "GET /v1/refund_receipts" do
    test "returns empty list when no refund receipts", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/refund_receipts")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns refund receipt list", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)

      _receipt =
        refund_receipt_fixture(client.tenant, %{
          customer_id: customer.id,
          document_number: "RR-1001",
          payment_id: "pay-1001",
          charge_id: "ch-1001",
          total_amount: Decimal.new("210.00"),
          net_amount: Decimal.new("200.00"),
          document_date: ~D[2026-04-10],
          effective_date: ~D[2026-04-11],
          refund_date: ~U[2026-04-10 00:00:00Z]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/refund_receipts")

      assert %{
               "object" => "list",
               "data" => [refund_receipt],
               "pagination" => _
             } = json_response(conn, 200)

      assert refund_receipt["object"] == "refund_receipt"
      assert refund_receipt["data"]["document_number"] == "RR-1001"
      assert refund_receipt["data"]["customer_id"] == customer.id
      assert refund_receipt["data"]["customer_name"] == customer.name
      assert refund_receipt["data"]["payment_id"] == "pay-1001"
      assert refund_receipt["data"]["charge_id"] == "ch-1001"
      assert refund_receipt["data"]["status"] == "succeeded"
      assert refund_receipt["data"]["currency"] == "USD"
      assert refund_receipt["data"]["total_amount"] == "210.00"
      assert refund_receipt["data"]["net_amount"] == "200.00"
      assert refund_receipt["data"]["document_date"] == "2026-04-10"
      assert refund_receipt["data"]["effective_date"] == "2026-04-11"
      assert refund_receipt["data"]["metadata"] == %{}
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()

      _succeeded =
        refund_receipt_fixture(client.tenant, %{
          status: "succeeded",
          document_number: "RR-SUCCEEDED"
        })

      _failed =
        refund_receipt_fixture(client.tenant, %{status: "failed", document_number: "RR-FAILED"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/refund_receipts?status=failed")

      assert %{"data" => refund_receipts} = json_response(conn, 200)
      assert length(refund_receipts) == 1
      assert hd(refund_receipts)["data"]["status"] == "failed"
      assert hd(refund_receipts)["data"]["document_number"] == "RR-FAILED"
    end

    test "rejects invalid filters", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/refund_receipts?status=missing")

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{"status" => _}
             } = json_response(conn, 422)
    end
  end

  describe "GET /v1/refund_receipts/:id" do
    test "returns a single refund receipt", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)

      receipt =
        refund_receipt_fixture(client.tenant, %{
          customer_id: customer.id,
          document_number: "RR-SHOW-1",
          total_amount: Decimal.new("225.00"),
          document_date: ~D[2026-04-11],
          effective_date: ~D[2026-04-12],
          refund_date: ~U[2026-04-11 00:00:00Z]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/refund_receipts/#{receipt.id}")

      response = json_response(conn, 200)
      assert response["object"] == "refund_receipt"
      assert response["id"] == receipt.id
      assert response["data"]["document_number"] == "RR-SHOW-1"
      assert response["data"]["customer_name"] == customer.name
      assert response["data"]["status"] == "succeeded"
      assert response["data"]["total_amount"] == "225.00"
      assert response["data"]["document_date"] == "2026-04-11"
      assert response["data"]["effective_date"] == "2026-04-12"
    end

    test "returns 404 for another tenant's refund receipt", %{conn: conn} do
      owner = api_client_fixture()
      other = api_client_fixture()
      receipt = refund_receipt_fixture(owner.tenant, %{})

      conn =
        conn
        |> bearer_auth(other)
        |> get("/v1/refund_receipts/#{receipt.id}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)

      update =
        build_conn()
        |> bearer_auth(other)
        |> put("/v1/refund_receipts/#{receipt.id}", %{"reason" => "cross-tenant"})

      assert %{"status" => "error", "code" => "not_found"} = json_response(update, 404)

      delete =
        build_conn()
        |> bearer_auth(other)
        |> delete("/v1/refund_receipts/#{receipt.id}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(delete, 404)
    end
  end

  describe "POST /v1/refund_receipts" do
    test "sanitizes invalid provenance details", %{conn: conn} do
      client = api_client_fixture()

      invalid =
        conn
        |> bearer_auth(client)
        |> post("/v1/refund_receipts", %{
          "currency" => "USD",
          "total_amount" => "20.00",
          "refund_date" => "2026-04-12T00:00:00Z",
          "lines" => [
            %{"line_key" => "duplicate-line", "line_ref" => "line-1", "amount" => "10.00"},
            %{"line_key" => "duplicate-line", "line_ref" => "line-2", "amount" => "10.00"}
          ]
        })

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{
                 "base" =>
                   "RefundReceipt references and line details must resolve exactly within the authenticated tenant"
               }
             } = json_response(invalid, 422)

      refute invalid.resp_body =~ "refund_receipt_line_key_duplicate"
      refute invalid.resp_body =~ "invalid_provenance"
    end

    test "creates one receipt with canonical, policy, audit, and retry evidence", %{conn: conn} do
      client = api_client_fixture()
      customer = customer_fixture(client.tenant)
      key = "refund-receipt-create-#{System.unique_integer([:positive])}"

      payload = %{
        "document_number" => "RR-POST-1",
        "customer_id" => customer.id,
        "payment_id" => "pay-2001",
        "charge_id" => "ch-2001",
        "currency" => "USD",
        "total_amount" => "325.00",
        "net_amount" => "315.00",
        "document_date" => "2026-04-12",
        "effective_date" => "2026-04-13",
        "refund_date" => "2026-04-12T00:00:00Z",
        "reason" => "requested_by_customer"
      }

      created =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/refund_receipts", payload)

      response = json_response(created, 201)
      assert response["object"] == "refund_receipt"
      assert response["data"]["document_number"] == "RR-POST-1"
      assert response["data"]["customer_id"] == customer.id
      assert response["data"]["payment_id"] == "pay-2001"
      assert response["data"]["status"] == "succeeded"
      assert response["data"]["source_system"] == "api"
      assert response["data"]["reason"] == "requested_by_customer"
      assert response["data"]["total_amount"] == "325.00"
      assert response["data"]["net_amount"] == "315.00"
      assert response["data"]["document_date"] == "2026-04-12"
      assert response["data"]["effective_date"] == "2026-04-13"

      version =
        TenantRecords.one!(
          client.tenant.id,
          from(stored in CanonicalVersion,
            where: stored.document_id == ^response["id"] and stored.latest
          )
        )

      mutation = TenantRecords.get!(client.tenant.id, CanonicalMutation, version.mutation_id)
      assert version.provenance_coverage_state == :covered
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
        |> post("/v1/refund_receipts", payload)

      assert json_response(retry, 201) == response
      assert get_resp_header(retry, "idempotency-replayed") == ["true"]

      changed =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/refund_receipts", Map.put(payload, "reason", "duplicate"))

      assert %{"code" => "idempotency_key_conflict"} = json_response(changed, 409)
      assert TenantRecords.count(client.tenant.id, RefundReceipt) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1
    end
  end

  describe "PUT /v1/refund_receipts/:id" do
    test "preserves omitted lists and clears lines and fees on explicit empty lists", %{
      conn: conn
    } do
      client = api_client_fixture()
      line = %{"line_key" => "refund-line", "line_ref" => "refund-line", "amount" => "100.00"}

      receipt =
        refund_receipt_fixture(client.tenant, %{lines: [line], fee_details: [%{"amount" => "0"}]})

      path = "/v1/refund_receipts/#{receipt.id}"
      conn = bearer_auth(conn, client)

      assert %{"data" => %{"lines" => [_], "fee_details" => [_]}} =
               conn |> put(path, %{"memo" => "Keep lines"}) |> json_response(200)

      edits = %{"lines" => [], "fee_details" => []}

      assert %{"data" => %{"lines" => [], "fee_details" => []}} =
               conn |> put(path, edits) |> json_response(200)

      assert %{"data" => %{"lines" => [], "fee_details" => []}} =
               conn |> get(path) |> json_response(200)
    end

    test "updates a refund receipt", %{conn: conn} do
      client = api_client_fixture()
      receipt = refund_receipt_fixture(client.tenant, %{document_number: "RR-OLD"})

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/refund_receipts/#{receipt.id}", %{
          "document_number" => "RR-UPDATED",
          "reason" => "duplicate"
        })

      response = json_response(conn, 200)
      assert response["object"] == "refund_receipt"
      assert response["data"]["document_number"] == "RR-UPDATED"
      assert response["data"]["reason"] == "duplicate"
    end

    test "rejects lifecycle status changes through ordinary update", %{conn: conn} do
      client = api_client_fixture()
      receipt = refund_receipt_fixture(client.tenant, %{status: "pending"})

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/refund_receipts/#{receipt.id}", %{"status" => "canceled"})

      assert %{"status" => "error", "code" => "conflict"} = json_response(conn, 409)

      assert {:ok, retained} =
               Procurement.get_canonical_refund_receipt(receipt.id,
                 tenant: client.tenant.id,
                 authorize?: false
               )

      assert retained.status == :pending
    end
  end

  describe "DELETE /v1/refund_receipts/:id" do
    test "deletes a refund receipt", %{conn: conn} do
      client = api_client_fixture()
      receipt = refund_receipt_fixture(client.tenant, %{})

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/refund_receipts/#{receipt.id}")

      assert %{"id" => id, "object" => "refund_receipt", "deleted" => true} =
               json_response(conn, 200)

      assert id == receipt.id

      assert {:ok, retained} =
               Procurement.get_canonical_refund_receipt(receipt.id,
                 tenant: client.tenant.id,
                 authorize?: false
               )

      assert retained.status == :canceled
    end
  end

  defp refund_receipt_fixture(tenant, attrs) do
    payload =
      %{
        "refund_id" => "test-rr-#{System.unique_integer([:positive])}",
        "source_system" => "test",
        "document_number" => "RR-#{System.unique_integer([:positive])}",
        "status" => "succeeded",
        "currency" => "USD",
        "total_amount" => "100.00",
        "refund_date" => "2026-04-01T00:00:00Z",
        "metadata" => %{}
      }
      |> Map.merge(
        Map.new(attrs, fn {key, value} ->
          {to_string(key), workflow_value(value)}
        end)
      )

    {:ok, %{document_id: id}} =
      RefundReceiptWorkflow.process(tenant, payload, quarantine?: false)

    Procurement.get_canonical_refund_receipt!(
      id,
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp workflow_value(%Decimal{} = value), do: Decimal.to_string(value)
  defp workflow_value(%Date{} = value), do: Date.to_iso8601(value)
  defp workflow_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp workflow_value(value), do: value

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

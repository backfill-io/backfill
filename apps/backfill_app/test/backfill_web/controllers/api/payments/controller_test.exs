# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Payments.ControllerTest do
  use BackfillWeb.ConnCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query

  alias Backfill.ApiClients.IdempotencyRecord
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.{PaymentReactor, PaymentWorkflow}
  alias Backfill.Provenance.{Digest, GlMutationRegistry, PaymentCommandIdentity}
  alias Backfill.Repo
  alias Backfill.TenantContext

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    LedgerMutationGroup,
    QuarantineRecord,
    TenantConnection
  }

  alias Backfill.Resources.Finance.{Invoice, Payment}
  alias Backfill.Test.TenantRecords
  alias Reactor

  import Backfill.ApiClientsFixtures
  import Backfill.FinanceFixtures

  test "mechanically classifies exactly the two production REST Payment mutators" do
    routes =
      BackfillWeb.Router.__routes__()
      |> Enum.filter(&(&1.plug == BackfillWeb.Api.Payments.Controller))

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
             GlMutationRegistry.payment_rest_mutators()
             |> Enum.map(&Map.drop(&1, [:provenance_action]))
             |> Enum.sort_by(&{&1.path, &1.controller_action})

    assert Enum.map(GlMutationRegistry.payment_rest_mutators(), & &1.provenance_action) == [
             :create,
             :complete
           ]
  end

  test "shared actor identity keeps existing Invoice and Expense REST retries release-stable", %{
    conn: conn
  } do
    previous_release = System.get_env("BACKFILL_RELEASE_DIGEST")

    on_exit(fn ->
      if previous_release do
        System.put_env("BACKFILL_RELEASE_DIGEST", previous_release)
      else
        System.delete_env("BACKFILL_RELEASE_DIGEST")
      end
    end)

    for {path, payload, key} <- [
          {
            "/v1/invoices",
            %{
              "invoice_id" => "release-invoice-#{System.unique_integer([:positive])}",
              "currency" => "USD",
              "total_amount" => "40.00",
              "document_date" => "2026-07-26",
              "issued_at" => "2026-07-26T10:00:00Z",
              "lines" => [
                %{
                  "line_ref" => "release-line",
                  "description" => "Release-stable Invoice",
                  "amount" => "40.00"
                }
              ]
            },
            "invoice-release-#{System.unique_integer([:positive])}"
          },
          {
            "/v1/expenses",
            %{
              "amount" => "25.00",
              "currency" => "USD",
              "expense_date" => "2026-07-26",
              "description" => "Release-stable Expense"
            },
            "expense-release-#{System.unique_integer([:positive])}"
          }
        ] do
      client = api_client_fixture()
      System.put_env("BACKFILL_RELEASE_DIGEST", "release-shared-a")

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post(path, payload)

      response = json_response(first, 201)
      TenantContext.put(client.tenant.id)

      group =
        Repo.one!(
          from(group in LedgerMutationGroup,
            where: group.tenant_id == ^client.tenant.id
          )
        )

      assert group.executor_version == "release-shared-a"

      Repo.delete_all(
        from(record in IdempotencyRecord,
          where: record.tenant_id == ^client.tenant.id
        )
      )

      System.put_env("BACKFILL_RELEASE_DIGEST", "release-shared-b")

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post(path, payload)

      assert json_response(retry, 201) == response
      TenantContext.put(client.tenant.id)
      assert Repo.get!(LedgerMutationGroup, group.id).executor_version == "release-shared-a"
      assert TenantRecords.count(client.tenant.id, LedgerMutationGroup) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
    end
  end

  describe "GET /v1/payments" do
    test "returns empty list when no payments", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns payments list", %{conn: conn} do
      client = api_client_fixture()
      _payment = payment_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments")

      assert %{
               "object" => "list",
               "data" => [payment],
               "pagination" => _
             } = json_response(conn, 200)

      assert payment["object"] == "payment"
      assert payment["data"]["source_id"] =~ "test-pay-"
      assert payment["data"]["source_system"] == "test"
      assert payment["data"]["currency"] == "USD"
      assert payment["data"]["status"] == "completed"
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()
      _completed = payment_fixture(client.tenant, %{"status" => "completed"})
      _pending = payment_fixture(client.tenant, %{"status" => "pending"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments?status=pending")

      assert %{"data" => payments} = json_response(conn, 200)
      assert length(payments) == 1
      assert hd(payments)["data"]["status"] == "pending"
    end

    test "filters by occurred date range", %{conn: conn} do
      client = api_client_fixture()

      _old =
        payment_fixture(client.tenant, %{
          "source_id" => "old-pay-#{System.unique_integer([:positive])}",
          "occurred_at" => "2026-03-15T12:00:00Z"
        })

      current =
        payment_fixture(client.tenant, %{
          "source_id" => "current-pay-#{System.unique_integer([:positive])}",
          "occurred_at" => "2026-04-15T12:00:00Z"
        })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments?start_date=2026-04-01&end_date=2026-04-30")

      assert %{"data" => [payment]} = json_response(conn, 200)
      assert payment["data"]["source_id"] == current.source_id
    end

    test "rejects invalid filters", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments?status=missing")

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{"status" => _}
             } = json_response(conn, 422)
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/payments")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/payments/:id" do
    test "returns a single payment", %{conn: conn} do
      client = api_client_fixture()
      payment = payment_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments/#{payment.id}")

      response = json_response(conn, 200)
      assert response["object"] == "payment"
      assert response["id"] == payment.id
      assert response["data"]["source_id"] == payment.source_id
      assert response["data"]["source_system"] == payment.source_system
      assert response["data"]["currency"] == "USD"
    end

    test "returns projection-backed canonical fields from the latest payload", %{conn: conn} do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)

      assert {:ok, %{document_id: payment_id}} =
               Reactor.run(PaymentReactor, %{
                 tenant: client.tenant,
                 payload: %{
                   "payment_id" => "pay-api-#{System.unique_integer([:positive])}",
                   "connection_id" => connection.id,
                   "amount" => "88.25",
                   "currency" => "USD",
                   "status" => "completed",
                   "occurred_at" => "2026-04-01T10:00:00Z",
                   "payment_method" => "card",
                   "reference_number" => "REF-9000",
                   "memo" => "Projection-backed payment",
                   "allocations" => [
                     %{
                       "invoice_id" => "INV-123",
                       "amount" => "88.25",
                       "allocated_at" => ~U[2026-04-01 10:00:00Z]
                     }
                   ]
                 }
               })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments/#{payment_id}")

      response = json_response(conn, 200)
      assert response["data"]["reference_number"] == "REF-9000"
      assert response["data"]["memo"] == "Projection-backed payment"
      refute Map.has_key?(response["data"], "unapplied_amount")

      assert response["data"]["allocations"] == [
               %{
                 "invoice_id" => "INV-123",
                 "amount" => "88.25",
                 "allocated_at" => "2026-04-01T10:00:00Z",
                 "final_allocation" => false,
                 "historical_rate_metadata" => %{},
                 "operational_adjustments" => []
               }
             ]
    end

    test "returns 404 for non-existent payment", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/payments/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/payments" do
    test "rejects payments without an occurrence timestamp", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/payments", Map.delete(payment_create_payload(), "occurred_at"))

      assert %{"details" => %{"occurred_at" => ["can't be blank"]}} = json_response(conn, 422)
      assert TenantRecords.count(client.tenant.id, Payment) == 0
    end

    test "creates a payment via ingest pipeline", %{conn: conn} do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/payments", %{
          "connection_id" => connection.id,
          "amount" => "75.50",
          "currency" => "USD",
          "status" => "completed",
          "occurred_at" => "2026-04-01T10:00:00Z",
          "payment_method" => "card"
        })

      response = json_response(conn, 201)
      assert response["object"] == "payment"
      assert response["data"]["source_id"]
      assert response["data"]["source_system"] == "api"
      assert response["data"]["currency"] == "USD"
      assert response["data"]["status"] == "completed"
      assert response["data"]["payment_method"] == "card"
    end

    test "records an actor-attributed covered occurrence and replays it exactly once", %{
      conn: conn
    } do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)
      key = "payment-create-#{System.unique_integer([:positive])}"

      payload = %{
        "connection_id" => connection.id,
        "payment_id" => "payment-rest-#{System.unique_integer([:positive])}",
        "amount" => "75.50",
        "currency" => "USD",
        "status" => "pending",
        "occurred_at" => "2026-07-26T10:00:00Z",
        "payment_method" => "card",
        "actor_id" => Ecto.UUID.generate(),
        "executor_id" => "forged",
        "source_system" => "forged",
        "expected_base_version_id" => Ecto.UUID.generate()
      }

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments", Jason.encode!(payload))

      response = json_response(first, 201)
      request_id = first |> get_resp_header("x-request-id") |> List.first()
      TenantContext.put(client.tenant.id)

      assert [group] =
               Repo.all(
                 from(group in LedgerMutationGroup,
                   where: group.tenant_id == ^client.tenant.id
                 )
               )

      assert [mutation] =
               Repo.all(
                 from(mutation in CanonicalMutation,
                   where: mutation.tenant_id == ^client.tenant.id
                 )
               )

      assert [version] =
               Repo.all(
                 from(version in CanonicalVersion,
                   where: version.tenant_id == ^client.tenant.id
                 )
               )

      assert response["data"]["source_system"] == "api"
      assert group.group_kind == :api
      assert group.initiator_kind == :api_client
      assert group.initiator_id == client.id
      assert group.executor_id == "BackfillWeb.Api.Payments.Controller:create"
      assert group.correlation_id == request_id
      assert group.status == :committed
      assert mutation.operation == :create
      assert mutation.mutation_group_id == group.id
      assert mutation.result_version_id == version.id
      assert version.mutation_id == mutation.id
      assert version.provenance_coverage_state == :covered

      assert Enum.count(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
               job.args["resource_id"] == response["id"] and
                 job.args["actor_type"] == "api_client" and
                 job.args["actor_id"] == client.id
             end) == 1

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments", Jason.encode!(payload))

      assert json_response(retry, 201) == response
      assert get_resp_header(retry, "idempotency-replayed") == ["true"]
      assert TenantRecords.count(client.tenant.id, LedgerMutationGroup) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1

      changed_intent =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments", payload |> Map.put("amount", "76.50") |> Jason.encode!())

      assert %{"code" => "idempotency_key_conflict"} =
               json_response(changed_intent, 409)

      assert TenantRecords.count(client.tenant.id, Payment) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1

      changed_command_same_locator =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header(
          "idempotency-key",
          "payment-create-new-command-#{System.unique_integer([:positive])}"
        )
        |> post("/v1/payments", Jason.encode!(payload))

      assert %{"code" => "conflict"} =
               json_response(changed_command_same_locator, 409)

      assert TenantRecords.count(client.tenant.id, Payment) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
    end

    test "uses an accepted Plug.RequestId when Idempotency-Key is absent", %{conn: conn} do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)
      request_id = "payment-request-#{System.unique_integer([:positive])}"

      payload =
        payment_create_payload()
        |> Map.put("connection_id", connection.id)

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("x-request-id", request_id)
        |> post("/v1/payments", payload)

      response = json_response(first, 201)
      assert get_resp_header(first, "x-request-id") == [request_id]

      assert response["data"]["source_id"] ==
               PaymentCommandIdentity.generated_source_id("request:#{request_id}")

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("x-request-id", request_id)
        |> post("/v1/payments", payload)

      assert json_response(retry, 201) == response

      group =
        Repo.with_tenant(client.tenant.id, fn ->
          Repo.get_by!(LedgerMutationGroup, tenant_id: client.tenant.id)
        end)

      {_scope, expected_key_hash} =
        Digest.idempotency(group.idempotency_scope, "request:#{request_id}")

      assert group.idempotency_key_hash == expected_key_hash
      assert group.correlation_id == request_id
      assert TenantRecords.count(client.tenant.id, Payment) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
    end

    test "rejects missing write scope and malformed or repeated command identities before state",
         %{
           conn: conn
         } do
      read_only = api_client_fixture(%{scopes: ["finance:read"]})

      forbidden =
        conn
        |> bearer_auth(read_only)
        |> post("/v1/payments", payment_create_payload())

      assert %{"code" => "forbidden"} = json_response(forbidden, 403)

      client = api_client_fixture()

      for {header, expected} <- [
            {"   ", "Idempotency-Key must not be blank."},
            {String.duplicate("x", 256), "Idempotency-Key must be 255 bytes or fewer."},
            {"bad\tkey", "Idempotency-Key contains invalid characters."}
          ] do
        rejected =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header("idempotency-key", header)
          |> post("/v1/payments", payment_create_payload())

        assert %{"code" => "invalid_idempotency_key", "message" => ^expected} =
                 json_response(rejected, 400)
      end

      repeated =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "first")
        |> Map.update!(:req_headers, fn headers ->
          [{"idempotency-key", "second"} | headers]
        end)
        |> post("/v1/payments", payment_create_payload())

      assert %{
               "code" => "invalid_idempotency_key",
               "message" => "Only one Idempotency-Key header is allowed."
             } = json_response(repeated, 400)

      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 0
    end

    test "returns 422 without quarantine or internal errors for invalid client dependencies" do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)

      base_payload =
        payment_create_payload()
        |> Map.put("connection_id", connection.id)

      invalid_payloads = [
        {"invoice", Map.put(base_payload, "invoice_id", Ecto.UUID.generate())},
        {"allocation", Map.put(base_payload, "allocations", ["nonsense"])},
        {"customer", Map.put(base_payload, "customer_id", Ecto.UUID.generate())},
        {"account", Map.put(base_payload, "deposit_to_account_id", Ecto.UUID.generate())},
        {"account-code", Map.put(base_payload, "deposit_to_account_code", "1000")},
        {"connection", Map.put(base_payload, "connection_id", Ecto.UUID.generate())},
        {
          "fx",
          Map.merge(base_payload, %{
            "source_currency" => "EUR",
            "settlement_currency" => "USD"
          })
        }
      ]

      for {case_name, payload} <- invalid_payloads do
        rejected =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header(
            "idempotency-key",
            "payment-invalid-#{case_name}-#{System.unique_integer([:positive])}"
          )
          |> post("/v1/payments", payload)

        assert rejected.status == 422,
               "#{case_name} returned #{rejected.status}: #{rejected.resp_body}"

        response = json_response(rejected, 422)
        assert response["code"] == "validation_error"
        refute inspect(response) =~ "payment_"
        refute inspect(response) =~ "persistence_failed"
      end

      assert TenantRecords.count(client.tenant.id, Payment) == 0
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 0
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 0
      assert TenantRecords.count(client.tenant.id, QuarantineRecord) == 0
    end

    test "rejects a server-owned create target with the precise workflow error" do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)

      actor =
        Backfill.Actor.for_api_client(client.tenant,
          scopes: client.scopes,
          api_client_id: client.id,
          api_client_name: client.name
        )

      assert {:error, :payment_create_target_not_allowed} =
               PaymentWorkflow.process(
                 client.tenant,
                 Map.put(payment_create_payload(), "connection_id", connection.id),
                 actor: actor,
                 actor_provenance: [
                   surface: :api,
                   action: :create,
                   idempotency_key: "target-not-allowed",
                   correlation_id: "target-not-allowed",
                   executor_id: "BackfillWeb.Api.Payments.Controller:create",
                   target_document_id: Ecto.UUID.generate()
                 ]
               )

      assert TenantRecords.count(client.tenant.id, LedgerMutationGroup) == 0
      assert TenantRecords.count(client.tenant.id, Payment) == 0
    end

    test "derives immutable allocation IDs from command and exact Invoice identity", %{conn: conn} do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)
      first_invoice = canonical_invoice!(client.tenant, connection, "rest-allocation-a")
      second_invoice = canonical_invoice!(client.tenant, connection, "rest-allocation-b")

      account =
        Ledger.create_canonical_account!(
          %{
            tenant_id: client.tenant.id,
            source_system: "manual",
            source_id: "deposit-#{System.unique_integer([:positive])}",
            name: "Payment deposit UUID only",
            type: "asset",
            sub_type: "bank",
            active: true
          },
          tenant: client.tenant.id,
          authorize?: false
        )

      key = "payment-allocations-#{System.unique_integer([:positive])}"

      payload =
        payment_create_payload()
        |> Map.merge(%{
          "connection_id" => connection.id,
          "payment_id" => "allocation-payment-#{System.unique_integer([:positive])}",
          "deposit_account_id" => account.id,
          "allocations" => [
            %{"invoice_id" => second_invoice.id, "amount" => "25.50"},
            %{"invoice_id" => first_invoice.id, "amount" => "50.00"}
          ]
        })

      created =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments", payload)

      response = json_response(created, 201)
      TenantContext.put(client.tenant.id)

      version =
        Repo.one!(
          from(version in CanonicalVersion,
            where:
              version.tenant_id == ^client.tenant.id and
                version.document_id == ^response["id"] and version.latest == true
          )
        )

      group =
        Repo.one!(
          from(group in LedgerMutationGroup,
            where: group.tenant_id == ^client.tenant.id
          )
        )

      {_scope, command_key_hash} =
        Digest.idempotency(group.idempotency_scope, "idempotency:#{key}")

      allocations = Map.new(version.payload["allocations"], &{&1["invoice_id"], &1})

      for invoice <- [first_invoice, second_invoice] do
        expected =
          Digest.component("payment-api-allocation-id", %{
            "command_key_hash" => command_key_hash,
            "invoice_id" => invoice.id,
            "tenant_id" => client.tenant.id
          })

        assert allocations[invoice.id]["allocation_id"] == "api-#{expected}"
      end

      assert version.payload["deposit_to_account_id"] == account.id
      refute Map.has_key?(version.payload, "deposit_to_account_code")

      duplicate =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header(
          "idempotency-key",
          "payment-duplicate-allocation-#{System.unique_integer([:positive])}"
        )
        |> post(
          "/v1/payments",
          payload
          |> Map.put("payment_id", "duplicate-allocation-payment")
          |> Map.put("allocations", [
            %{"invoice_id" => first_invoice.id, "amount" => "25.00"},
            %{"invoice_id" => first_invoice.id, "amount" => "50.50"}
          ])
        )

      assert %{"code" => "validation_error"} = json_response(duplicate, 422)
      assert TenantRecords.count(client.tenant.id, Payment) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
    end

    test "rehydrates accepted time and original release evidence after response loss", %{
      conn: conn
    } do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)
      key = "payment-release-retry-#{System.unique_integer([:positive])}"
      previous_release = System.get_env("BACKFILL_RELEASE_DIGEST")

      on_exit(fn ->
        if previous_release do
          System.put_env("BACKFILL_RELEASE_DIGEST", previous_release)
        else
          System.delete_env("BACKFILL_RELEASE_DIGEST")
        end
      end)

      System.put_env("BACKFILL_RELEASE_DIGEST", "release-payment-a")

      payload =
        payment_create_payload()
        |> Map.merge(%{
          "connection_id" => connection.id,
          "payment_id" => "release-payment-#{System.unique_integer([:positive])}"
        })

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments", payload)

      response = json_response(first, 201)
      TenantContext.put(client.tenant.id)

      group =
        Repo.one!(
          from(group in LedgerMutationGroup,
            where: group.tenant_id == ^client.tenant.id
          )
        )

      accepted_at = group.accepted_at
      assert group.executor_version == "release-payment-a"

      Repo.delete_all(
        from(record in IdempotencyRecord,
          where: record.tenant_id == ^client.tenant.id
        )
      )

      System.put_env("BACKFILL_RELEASE_DIGEST", "release-payment-b")

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments", payload)

      assert json_response(retry, 201) == response
      TenantContext.put(client.tenant.id)
      rehydrated = Repo.get!(LedgerMutationGroup, group.id)
      assert rehydrated.accepted_at == accepted_at
      assert rehydrated.executor_version == "release-payment-a"
      assert rehydrated.executor_digest == "release-payment-a"
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1
      assert TenantRecords.count(client.tenant.id, Payment) == 1
    end
  end

  describe "POST /v1/payments/:id/confirm" do
    test "transitions a legacy head and records semantic complete exactly once", %{conn: conn} do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)
      payment_id = legacy_payment!(client.tenant, connection, "pending")
      key = "payment-confirm-#{System.unique_integer([:positive])}"

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments/#{payment_id}/confirm")

      response = json_response(first, 200)
      assert response["data"]["status"] == "completed"
      TenantContext.put(client.tenant.id)

      assert [group] =
               Repo.all(
                 from(group in LedgerMutationGroup,
                   where: group.tenant_id == ^client.tenant.id
                 )
               )

      mutations =
        Repo.all(
          from(mutation in CanonicalMutation,
            where: mutation.tenant_id == ^client.tenant.id,
            order_by: mutation.group_ordinal
          )
        )

      assert Enum.map(mutations, & &1.operation) == [:document_type_transition, :patch]
      assert Enum.map(mutations, & &1.group_ordinal) == [1, 2]
      complete = List.last(mutations)
      assert complete.command["semantic_action"] == "complete"
      assert complete.document_id == payment_id
      assert group.executor_id == "BackfillWeb.Api.Payments.Controller:complete"
      assert group.initiator_id == client.id
      assert group.status == :committed

      actor_audit_count = fn ->
        Enum.count(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
          job.args["resource_id"] == payment_id and
            job.args["actor_type"] == "api_client" and
            job.args["actor_id"] == client.id
        end)
      end

      assert actor_audit_count.() == 1

      Repo.delete_all(
        from(record in IdempotencyRecord,
          where: record.tenant_id == ^client.tenant.id
        )
      )

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments/#{payment_id}/confirm")

      assert json_response(retry, 200) == response
      assert TenantRecords.count(client.tenant.id, LedgerMutationGroup) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 2
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 3
      assert actor_audit_count.() == 1
    end

    test "returns deferred notifications instead of crashing inside an outer transaction" do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)
      payment_id = legacy_payment!(client.tenant, connection, "pending")

      actor =
        Backfill.Actor.for_api_client(client.tenant,
          scopes: client.scopes,
          api_client_id: client.id,
          api_client_name: client.name
        )

      payment =
        Finance.get_canonical_payment!(payment_id,
          tenant: client.tenant.id,
          actor: actor
        )

      TenantContext.put(client.tenant.id)

      result =
        Repo.transaction(fn ->
          case PaymentWorkflow.confirm(client.tenant, payment,
                 actor: actor,
                 actor_provenance: [
                   surface: :api,
                   action: :complete,
                   idempotency_key: "outer-transaction-confirm",
                   correlation_id: "outer-transaction-confirm",
                   executor_id: "BackfillWeb.Api.Payments.Controller:complete",
                   target_document_id: payment_id
                 ]
               ) do
            {:error, {:deferred_notifications, deferred}} ->
              Repo.rollback({:deferred_notifications, length(deferred)})

            other ->
              other
          end
        end)

      assert {:error, {:deferred_notifications, count}} = result
      assert count > 0
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 0
    end

    test "rejects terminal heads and changed-target key reuse before another effect", %{
      conn: conn
    } do
      client = api_client_fixture()
      connection = tenant_connection_fixture(client.tenant)
      first = legacy_payment!(client.tenant, connection, "void")
      second = legacy_payment!(client.tenant, connection, "pending")
      failed = legacy_payment!(client.tenant, connection, "failed")
      key = "payment-confirm-target-#{System.unique_integer([:positive])}"

      rejected =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments/#{first}/confirm")

      assert %{"code" => "conflict"} = json_response(rejected, 409)

      failed_rejection =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header(
          "idempotency-key",
          "payment-confirm-failed-#{System.unique_integer([:positive])}"
        )
        |> post("/v1/payments/#{failed}/confirm")

      failed_response = json_response(failed_rejection, 409)
      assert failed_response["code"] == "conflict"
      refute inspect(failed_response) =~ "payment_action_state_invalid"

      changed_target =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/payments/#{second}/confirm")

      assert %{"code" => "idempotency_key_conflict"} = json_response(changed_target, 409)
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 0
    end
  end

  defp payment_fixture(tenant, attrs \\ %{}) do
    {:ok, payment} =
      create_canonical_payment(
        %{
          tenant_id: tenant.id,
          canonical:
            Map.merge(
              %{
                "source_id" => "test-pay-#{System.unique_integer([:positive])}",
                "source_system" => "test",
                "amount" => "50.00",
                "currency" => "USD",
                "status" => "completed",
                "occurred_at" => "2026-04-01T10:00:00Z"
              },
              attrs
            )
        },
        tenant: tenant.id,
        authorize?: false
      )

    payment
  end

  defp tenant_connection_fixture(tenant) do
    Ash.create!(
      TenantConnection,
      %{
        connector: "test",
        connection_id: "api_test_#{System.unique_integer([:positive])}",
        label: "API Test Connection",
        enabled: true,
        config: %{}
      },
      tenant: tenant.id
    )
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end

  defp payment_create_payload do
    %{
      "amount" => "75.50",
      "currency" => "USD",
      "status" => "pending",
      "occurred_at" => "2026-07-26T10:00:00Z"
    }
  end

  defp canonical_invoice!(tenant, connection, source_id) do
    invoice =
      Invoice
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        connection_id: connection.id,
        source_system: "api",
        source_id: "#{source_id}-#{System.unique_integer([:positive])}",
        document_type: "finance.invoice",
        document_number: source_id,
        approval_status: :draft,
        payment_status: :unpaid,
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        balance_due: Decimal.new("100.00"),
        amount_paid: Decimal.new("0"),
        document_date: ~D[2026-07-26],
        effective_date: ~D[2026-07-26],
        recorded_at: ~U[2026-07-26 10:00:00Z]
      })
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    {:ok, _version} =
      Versioning.create_version(invoice, "finance.invoice", tenant.id,
        payload_map: %{
          "source_id" => invoice.source_id,
          "source_system" => invoice.source_system,
          "connection_id" => invoice.connection_id,
          "currency" => "USD",
          "total_amount" => "100",
          "balance_due" => "100",
          "amount_paid" => "0"
        }
      )

    invoice
  end

  defp legacy_payment!(tenant, connection, status) do
    assert {:ok, %{document_id: payment_id}} =
             Reactor.run(PaymentReactor, %{
               tenant: tenant,
               payload:
                 payment_create_payload()
                 |> Map.merge(%{
                   "connection_id" => connection.id,
                   "payment_id" => "legacy-#{status}-#{System.unique_integer([:positive])}",
                   "status" => status
                 })
             })

    payment_id
  end
end

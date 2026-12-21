# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Expenses.ControllerTest do
  use BackfillWeb.ConnCase, async: true
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.Ledger
  alias Backfill.Inbound.Finance.ExpenseWorkflow
  alias Backfill.Ledger.Reports.Form1099
  alias Backfill.Provenance.Codecs.Expense, as: ExpenseCodec
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
  alias Backfill.Resources.Finance.Expense
  alias Backfill.Test.TenantRecords

  describe "GET /v1/expenses" do
    test "returns empty list when no expenses", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/expenses")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns expenses list with projected canonical fields", %{conn: conn} do
      client = api_client_fixture()
      expense = expense_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/expenses")

      assert %{
               "object" => "list",
               "data" => [record],
               "pagination" => _
             } = json_response(conn, 200)

      assert record["object"] == "expense"
      assert record["data"]["currency"] == "USD"
      assert record["data"]["source_id"] == expense.source_id
      assert record["data"]["status"] == "draft"
      assert record["data"]["document_date"] == Date.to_iso8601(expense.document_date)
      assert record["data"]["effective_date"] == Date.to_iso8601(expense.effective_date)
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()
      _draft = expense_fixture(client.tenant, %{approval_status: "draft"})
      _approved = expense_fixture(client.tenant, %{approval_status: "approved"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/expenses?status=draft")

      assert %{"data" => expenses} = json_response(conn, 200)
      assert length(expenses) == 1
      assert hd(expenses)["data"]["status"] == "draft"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for _i <- 1..3 do
        expense_fixture(client.tenant)
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/expenses?limit=2&page=1")

      assert %{
               "data" => expenses,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(expenses) == 2
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/expenses")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/expenses/:id" do
    test "returns a single expense with canonical payload fields", %{conn: conn} do
      client = api_client_fixture()

      assert {:ok, %{document_id: expense_id}} =
               ExpenseWorkflow.process(client.tenant, %{
                 "expense_id" => "exp-show-1",
                 "source_system" => "api",
                 "currency" => "USD",
                 "amount" => "250.00",
                 "document_date" => "2026-04-02",
                 "effective_date" => "2026-04-03",
                 "expense_date" => "2026-04-01",
                 "status" => "approved",
                 "vendor_name" => "Show Vendor",
                 "description" => "Projected expense",
                 "line_items" => [
                   %{
                     "line_type" => "line_item",
                     "description" => "Paper",
                     "amount" => "250.00",
                     "quantity" => "1"
                   }
                 ]
               })

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/expenses/#{expense_id}")

      response = json_response(conn, 200)
      assert response["object"] == "expense"
      assert response["id"] == expense_id
      assert response["data"]["currency"] == "USD"
      assert response["data"]["source_id"] == "exp-show-1"
      assert response["data"]["vendor_name"] == "Show Vendor"
      assert response["data"]["description"] == "Projected expense"
      assert response["data"]["document_date"] == "2026-04-02"
      assert response["data"]["effective_date"] == "2026-04-03"

      assert [line] = response["data"]["line_items"]
      assert line["description"] == "Paper"
      assert line["line_number"] == 1
      assert line["line_type"] == "product"
      assert line["amount"] == "250.00"
    end

    test "returns 404 for non-existent expense", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/expenses/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/expenses" do
    test "creates an expense through the workflow and returns projected data", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/expenses", %{
          "amount" => "180.00",
          "currency" => "USD",
          "document_date" => "2026-04-03",
          "effective_date" => "2026-04-04",
          "expense_date" => "2026-04-02",
          "vendor_name" => "API Vendor",
          "description" => "API-created expense"
        })

      response = json_response(conn, 201)
      assert response["object"] == "expense"
      assert response["data"]["vendor_name"] == "API Vendor"
      assert response["data"]["source_system"] == "api"
      assert response["data"]["description"] == "API-created expense"
      assert response["data"]["document_date"] == "2026-04-03"
      assert response["data"]["effective_date"] == "2026-04-04"
      assert Decimal.equal?(Decimal.new(response["data"]["amount"]), Decimal.new("180.00"))

      assert [group] = TenantRecords.all(client.tenant.id, LedgerMutationGroup)
      assert [mutation] = TenantRecords.all(client.tenant.id, CanonicalMutation)
      assert [version] = TenantRecords.all(client.tenant.id, CanonicalVersion)

      assert group.group_kind == :api
      assert group.initiator_kind == :api_client
      assert group.initiator_id == client.id
      assert group.actor_id == nil
      assert group.executor_id == "BackfillWeb.Api.Expenses.Controller:create"
      assert group.status == :committed
      assert mutation.mutation_group_id == group.id
      assert mutation.result_version_id == version.id
      assert version.mutation_id == mutation.id
      assert version.provenance_coverage_state == :covered

      assert Enum.any?(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
               job.args["resource_id"] == response["id"] and
                 job.args["actor_type"] == "api_client" and
                 job.args["actor_id"] == client.id
             end)
    end
  end

  describe "PUT /v1/expenses/:id" do
    test "round-trips inherited eligibility when only the description changes", %{conn: conn} do
      client = api_client_fixture()
      conn = bearer_auth(conn, client)
      {expense_account, payment_account} = ready_accounts!(client.tenant)

      vendor =
        conn
        |> post("/v1/vendors", %{"name" => "Writer", "metadata" => %{"is_1099" => true}})
        |> json_response(201)

      id =
        create_api_expense!(client, %{
          "vendor_id" => vendor["id"],
          "expense_account_id" => expense_account.id,
          "payment_account_id" => payment_account.id,
          "payment_method" => "check",
          "form_1099_type" => "1099-MISC-2"
        })

      submit_api_action!(client, id, :submit)
      submit_api_action!(client, id, :approve)
      path = "/v1/expenses/#{id}"
      assert [%{payments: [%{id: ^id}]}] = Form1099.generate(client.tenant.id, 2026).rows
      %{"data" => data} = conn |> get(path) |> json_response(200)
      refute Map.has_key?(data, "is_1099_eligible")

      edited = conn |> put(path, Map.put(data, "description", "Edited")) |> json_response(200)
      assert edited["data"]["description"] == "Edited"
      assert edited["data"]["form_1099_type"] == "1099-MISC-2"
      refute Map.has_key?(edited["data"], "is_1099_eligible")
      assert [%{payments: [%{id: ^id}]}] = Form1099.generate(client.tenant.id, 2026).rows

      excluded = conn |> put(path, %{"is_1099_eligible" => false}) |> json_response(200)
      assert excluded["data"]["is_1099_eligible"] == false
      assert excluded["data"]["form_1099_type"] == "excluded"
      assert Form1099.generate(client.tenant.id, 2026).rows == []
    end

    test "updates 1099 category and distinguishes explicit opt-outs from omission", %{conn: conn} do
      client = api_client_fixture()

      expense_id =
        create_api_expense!(client, %{
          "is_1099_eligible" => false,
          "payment_method" => "debit_card"
        })

      conn = bearer_auth(conn, client)
      path = "/v1/expenses/#{expense_id}"

      created = TenantRecords.get!(client.tenant.id, Expense, expense_id)
      assert created.form_1099_type == "excluded"
      assert created.payment_method_type == "credit_card"

      included =
        conn
        |> put(path, %{"is_1099_eligible" => true, "payment_method" => "check"})
        |> json_response(200)

      assert included["data"]["is_1099_eligible"] == true
      assert included["data"]["form_1099_type"] == nil
      assert included["data"]["payment_method_type"] == "check"

      classified = conn |> put(path, %{"form_1099_type" => "1099-MISC-2"}) |> json_response(200)
      assert classified["data"]["form_1099_type"] == "1099-MISC-2"
      assert classified["data"]["is_1099_eligible"] == true

      excluded =
        conn
        |> put(path, %{"is_1099_eligible" => false, "form_1099_type" => "1099-MISC-2"})
        |> json_response(200)

      assert excluded["data"]["is_1099_eligible"] == false
      assert excluded["data"]["form_1099_type"] == "excluded"

      edited = conn |> put(path, %{"description" => "Unrelated change"}) |> json_response(200)
      assert edited["data"]["form_1099_type"] == "excluded"
    end

    test "updates projected resource-backed fields", %{conn: conn} do
      client = api_client_fixture()

      create_conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/expenses", %{
          "amount" => "75.00",
          "currency" => "USD",
          "expense_date" => "2026-04-02",
          "description" => "Expense before API update"
        })

      expense_id = json_response(create_conn, 201)["id"]

      conn =
        build_conn()
        |> bearer_auth(client)
        |> put("/v1/expenses/#{expense_id}", %{
          "amount" => "300.00",
          "description" => "Updated via API"
        })

      response = json_response(conn, 200)
      assert response["object"] == "expense"
      assert response["id"] == expense_id
      assert response["data"]["description"] == "Updated via API"
      assert Decimal.equal?(Decimal.new(response["data"]["amount"]), Decimal.new("300.00"))

      versions = TenantRecords.all(client.tenant.id, CanonicalVersion)
      mutations = TenantRecords.all(client.tenant.id, CanonicalMutation)
      groups = TenantRecords.all(client.tenant.id, LedgerMutationGroup)
      assert length(versions) == 2
      assert length(mutations) == 2
      assert length(groups) == 2

      updated_version = Enum.find(versions, & &1.latest)
      created_version = Enum.find(versions, &(&1.id != updated_version.id))
      updated_mutation = Enum.find(mutations, &(&1.result_version_id == updated_version.id))
      created_mutation = Enum.find(mutations, &(&1.result_version_id == created_version.id))
      update_group = Enum.find(groups, &(&1.executor_id =~ ":update"))
      create_group = Enum.find(groups, &(&1.executor_id =~ ":create"))

      assert update_group.group_kind == :api
      assert update_group.executor_id == "BackfillWeb.Api.Expenses.Controller:update"
      assert updated_mutation.mutation_group_id == update_group.id
      assert updated_mutation.expected_base_version_id == created_version.id
      assert updated_mutation.result_version_id == updated_version.id
      assert updated_version.parent_version_id == created_version.id
      assert updated_version.mutation_id == updated_mutation.id
      assert create_group.id == created_mutation.mutation_group_id
    end

    test "binds a versioned nil-connection Expense to the path target", %{conn: conn} do
      client = api_client_fixture()

      assert {:ok, created} =
               ExpenseWorkflow.process(
                 client.tenant,
                 %{
                   "expense_id" => "legacy-versioned-#{System.unique_integer([:positive])}",
                   "source_system" => "legacy-api",
                   "currency" => "USD",
                   "amount" => "75.00",
                   "expense_date" => "2026-04-02",
                   "description" => "Before bound API update"
                 },
                 default_connection?: false
               )

      assert TenantRecords.get!(client.tenant.id, Expense, created.document_id).connection_id ==
               nil

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/expenses/#{created.document_id}", %{
          "amount" => "85.00",
          "description" => "After bound API update"
        })

      response = json_response(conn, 200)
      assert response["id"] == created.document_id
      assert response["data"]["description"] == "After bound API update"

      assert TenantRecords.count(client.tenant.id, Expense) == 1
      assert [mutation] = TenantRecords.all(client.tenant.id, CanonicalMutation)
      assert mutation.document_id == created.document_id
      assert mutation.expected_base_version_id == created.document_version_id
    end

    test "fails closed for a versionless Expense without creating a duplicate", %{conn: conn} do
      client = api_client_fixture()
      expense = expense_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/expenses/#{expense.id}", %{"amount" => "95.00"})

      assert %{
               "code" => "conflict",
               "message" =>
                 "Expense cannot be updated until its canonical version history is available"
             } = json_response(conn, 409)

      assert TenantRecords.count(client.tenant.id, Expense) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 0
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 0
      assert TenantRecords.count(client.tenant.id, LedgerMutationGroup) == 0
    end

    test "returns one idempotency error contract for malformed PUT keys", %{conn: conn} do
      client = api_client_fixture()
      expense = expense_fixture(client.tenant)

      for {header, expected} <- [
            {"   ", "Idempotency-Key must not be blank."},
            {String.duplicate("x", 256), "Idempotency-Key must be 255 bytes or fewer."},
            {"bad\tkey", "Idempotency-Key contains invalid characters."}
          ] do
        rejected =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header("idempotency-key", header)
          |> put("/v1/expenses/#{expense.id}", %{"amount" => "95.00"})

        assert %{"code" => "invalid_idempotency_key", "message" => ^expected} =
                 json_response(rejected, 400)
      end

      repeated_conn =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "first")
        |> Map.update!(:req_headers, fn headers ->
          [{"idempotency-key", "second"} | headers]
        end)
        |> put("/v1/expenses/#{expense.id}", %{"amount" => "95.00"})

      assert %{
               "code" => "invalid_idempotency_key",
               "message" => "Only one Idempotency-Key header is allowed."
             } = json_response(repeated_conn, 400)

      assert TenantRecords.count(client.tenant.id, Expense) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 0
    end
  end

  describe "expense lifecycle endpoints" do
    test "submit is actor-attributed, server-owned, reciprocal, and retry-stable", %{conn: conn} do
      client = api_client_fixture()
      expense_id = create_api_expense!(client)
      idempotency_key = "submit-#{System.unique_integer([:positive])}"

      conn =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", idempotency_key)
        |> post("/v1/expenses/#{expense_id}/submit", %{
          "action" => "approve",
          "executor_id" => "forged-executor"
        })

      response = json_response(conn, 200)
      assert response["object"] == "expense"
      assert response["data"]["status"] == "pending_approval"

      mutation = assert_api_action_occurrence!(client, conn, expense_id, :submit, :patch, 5)
      mutation_count = TenantRecords.count(client.tenant.id, CanonicalMutation)
      version_count = TenantRecords.count(client.tenant.id, CanonicalVersion)

      retry_conn =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", idempotency_key)
        |> post("/v1/expenses/#{expense_id}/submit")

      assert json_response(retry_conn, 200)["data"]["status"] == "pending_approval"
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == mutation_count
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == version_count
      assert mutation.id == action_mutation!(client.tenant.id, expense_id, :submit).id
    end

    test "approve records an authenticated semantic occurrence", %{conn: conn} do
      client = api_client_fixture()
      {expense_account, payment_account} = ready_accounts!(client.tenant)

      expense_id =
        create_api_expense!(client, %{
          "expense_account_id" => expense_account.id,
          "payment_account_id" => payment_account.id
        })

      submit_api_action!(client, expense_id, :submit)

      conn =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "approve-#{System.unique_integer([:positive])}")
        |> post("/v1/expenses/#{expense_id}/approve")

      response = json_response(conn, 200)
      assert response["data"]["status"] == "approved"
      assert_api_action_occurrence!(client, conn, expense_id, :approve, :patch, 5)
    end

    test "reject records an authenticated semantic occurrence", %{conn: conn} do
      client = api_client_fixture()
      expense_id = create_api_expense!(client)
      submit_api_action!(client, expense_id, :submit)

      conn =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "reject-#{System.unique_integer([:positive])}")
        |> post("/v1/expenses/#{expense_id}/reject")

      response = json_response(conn, 200)
      assert response["data"]["status"] == "rejected"
      assert_api_action_occurrence!(client, conn, expense_id, :reject, :patch, 5)
    end

    test "void records one reciprocal tombstone occurrence", %{conn: conn} do
      client = api_client_fixture()
      expense_id = create_api_expense!(client)

      conn =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "void-#{System.unique_integer([:positive])}")
        |> post("/v1/expenses/#{expense_id}/void")

      response = json_response(conn, 200)
      assert response["data"]["status"] == "void"

      mutation = assert_api_action_occurrence!(client, conn, expense_id, :void, :void, 5)

      assert TenantRecords.get!(client.tenant.id, CanonicalVersion, mutation.result_version_id).version_type ==
               :tombstone
    end

    test "fails closed for invalid state, versionless head, and malformed command keys", %{
      conn: conn
    } do
      client = api_client_fixture()
      expense_id = create_api_expense!(client)
      submit_api_action!(client, expense_id, :submit)
      submit_api_action!(client, expense_id, :reject)

      invalid_conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/expenses/#{expense_id}/submit")

      assert %{"code" => "conflict"} = json_response(invalid_conn, 409)

      versionless = expense_fixture(client.tenant)

      versionless_conn =
        build_conn()
        |> bearer_auth(client)
        |> post("/v1/expenses/#{versionless.id}/submit")

      assert %{"code" => "conflict"} = json_response(versionless_conn, 409)

      for {header_value, expected_message} <- [
            {"   ", "Idempotency-Key must not be blank."},
            {String.duplicate("x", 256), "Idempotency-Key must be 255 bytes or fewer."},
            {"bad\tkey", "Idempotency-Key contains invalid characters."}
          ] do
        malformed_conn =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header("idempotency-key", header_value)
          |> post("/v1/expenses/#{versionless.id}/submit")

        assert %{"code" => "invalid_idempotency_key", "message" => ^expected_message} =
                 json_response(malformed_conn, 400)
      end

      repeated_conn =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "first")
        |> Map.update!(:req_headers, fn headers ->
          [{"idempotency-key", "second"} | headers]
        end)
        |> post("/v1/expenses/#{versionless.id}/submit")

      assert %{
               "code" => "invalid_idempotency_key",
               "message" => "Only one Idempotency-Key header is allowed."
             } = json_response(repeated_conn, 400)
    end
  end

  describe "DELETE /v1/expenses/:id" do
    test "tombstones a draft without hard delete and retries one-to-one", %{conn: conn} do
      client = api_client_fixture()
      expense_id = create_api_expense!(client)
      idempotency_key = "delete-#{System.unique_integer([:positive])}"

      conn =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", idempotency_key)
        |> delete("/v1/expenses/#{expense_id}")

      response = json_response(conn, 200)
      assert response["deleted"] == true
      assert response["tombstoned"] == true

      mutation = assert_api_action_occurrence!(client, conn, expense_id, :delete, :tombstone, 6)
      assert TenantRecords.get!(client.tenant.id, Expense, expense_id).approval_status == :void

      assert TenantRecords.get!(client.tenant.id, CanonicalVersion, mutation.result_version_id).version_type ==
               :tombstone

      mutation_count = TenantRecords.count(client.tenant.id, CanonicalMutation)
      version_count = TenantRecords.count(client.tenant.id, CanonicalVersion)

      retry_conn =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", idempotency_key)
        |> delete("/v1/expenses/#{expense_id}")

      assert json_response(retry_conn, 200)["tombstoned"] == true
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == mutation_count
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == version_count
      assert TenantRecords.get!(client.tenant.id, Expense, expense_id)
    end

    test "returns 404 for non-existent expense", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/expenses/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end

    test "does not expose or mutate another tenant's Expense", %{conn: conn} do
      owner = api_client_fixture()
      attacker = api_client_fixture()
      expense_id = create_api_expense!(owner)

      conn =
        conn
        |> bearer_auth(attacker)
        |> delete("/v1/expenses/#{expense_id}")

      assert %{"code" => "not_found"} = json_response(conn, 404)
      assert TenantRecords.get!(owner.tenant.id, Expense, expense_id).approval_status == :draft

      refute Enum.any?(TenantRecords.all(owner.tenant.id, CanonicalMutation), fn mutation ->
               mutation.document_id == expense_id and
                 mutation.command["semantic_action"] == "delete"
             end)
    end
  end

  defp create_api_expense!(client, attrs \\ %{}) do
    params =
      Map.merge(
        %{
          "amount" => "75.00",
          "currency" => "USD",
          "expense_date" => "2026-07-21",
          "description" => "Canonical API lifecycle fixture"
        },
        attrs
      )

    conn =
      build_conn()
      |> bearer_auth(client)
      |> put_req_header(
        "idempotency-key",
        "create-lifecycle-#{System.unique_integer([:positive])}"
      )
      |> post("/v1/expenses", params)

    json_response(conn, 201)["id"]
  end

  defp submit_api_action!(client, expense_id, action) do
    conn =
      build_conn()
      |> bearer_auth(client)
      |> put_req_header(
        "idempotency-key",
        "setup-#{action}-#{System.unique_integer([:positive])}"
      )
      |> post("/v1/expenses/#{expense_id}/#{action}")

    assert json_response(conn, 200)
    conn
  end

  defp assert_api_action_occurrence!(client, conn, expense_id, action, operation, codec_version) do
    mutation = action_mutation!(client.tenant.id, expense_id, action)
    version = TenantRecords.get!(client.tenant.id, CanonicalVersion, mutation.result_version_id)
    parent = TenantRecords.get!(client.tenant.id, CanonicalVersion, version.parent_version_id)
    group = TenantRecords.get!(client.tenant.id, LedgerMutationGroup, mutation.mutation_group_id)
    request_id = conn |> get_resp_header("x-request-id") |> List.first()

    assert mutation.operation == operation
    assert mutation.command_codec_version == codec_version
    assert mutation.command["semantic_action"] == Atom.to_string(action)
    assert mutation.expected_base_version_id == version.parent_version_id
    assert mutation.expected_base_content_hash == ExpenseCodec.content_hash(parent)
    assert mutation.result_version_id == version.id
    assert version.mutation_id == mutation.id

    assert version.version_type ==
             if(action in [:reject, :void, :delete], do: :tombstone, else: :update)

    assert group.group_kind == :api
    assert group.initiator_kind == :api_client
    assert group.initiator_id == client.id
    assert group.actor_id == nil
    assert group.executor_kind == :api
    assert group.executor_id == "BackfillWeb.Api.Expenses.Controller:#{action}"
    assert group.correlation_id == request_id
    assert group.status == :committed
    mutation
  end

  defp action_mutation!(tenant_id, expense_id, action) do
    matches =
      tenant_id
      |> TenantRecords.all(CanonicalMutation)
      |> Enum.filter(fn mutation ->
        mutation.document_id == expense_id and
          mutation.command["semantic_action"] == Atom.to_string(action)
      end)

    assert [mutation] = matches
    mutation
  end

  defp ready_accounts!(tenant) do
    expense_account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "api-expense-#{System.unique_integer([:positive])}",
          name: "API Expense",
          type: "expense",
          sub_type: "expense",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    payment_account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "api-cash-#{System.unique_integer([:positive])}",
          name: "API Cash",
          type: "asset",
          sub_type: "cash",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    {expense_account, payment_account}
  end

  defp expense_fixture(tenant, attrs \\ %{}) do
    {:ok, expense} =
      Ash.create(
        Expense,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "test-exp-#{System.unique_integer([:positive])}",
            document_type: "finance.expense",
            currency: "USD",
            amount: Decimal.new("75.00"),
            expense_date: Date.utc_today(),
            approval_status: "draft"
          },
          attrs
        ),
        action: :create,
        tenant: tenant.id,
        authorize?: false
      )

    expense
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

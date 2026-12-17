# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.CreditMemos.ControllerTest do
  use BackfillWeb.ConnCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query
  import Backfill.ApiClientsFixtures
  import Backfill.FinanceFixtures, only: [create_canonical_invoice!: 2]

  alias Backfill.{AccountsFixtures, Actor}
  alias Backfill.ApiClients.IdempotencyRecord
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger, Procurement}
  alias Backfill.Finance.CreditMemoApplicationService
  alias Backfill.Inbound.Finance.CreditMemoWorkflow
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Provenance.{Digest, GlMutationRegistry}
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
  alias Backfill.Resources.Finance.{Account, CreditMemo, Invoice}
  alias Backfill.Test.TenantRecords

  test "mechanically classifies every production REST CreditMemo mutator" do
    routes =
      BackfillWeb.Router.__routes__()
      |> Enum.filter(&(&1.plug == BackfillWeb.Api.CreditMemos.Controller))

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
             GlMutationRegistry.credit_memo_rest_mutators()
             |> Enum.map(&Map.drop(&1, [:provenance_action]))
             |> Enum.sort_by(&{&1.path, &1.controller_action})

    assert GlMutationRegistry.credit_memo_rest_mutators()
           |> Enum.map(& &1.provenance_action)
           |> Enum.sort() == [:approve, :create, :delete, :reject, :submit, :update, :void]

    assert routes
           |> Enum.reject(&(&1.verb in [:get, "GET"]))
           |> Enum.map(& &1.plug_opts)
           |> Enum.sort() == [:approve, :create, :delete, :reject, :submit, :update, :void]
  end

  describe "authenticated REST CreditMemo provenance" do
    test "create binds API authority, deterministic identity, UUID dependencies, and actor audit",
         %{conn: conn} do
      client = api_client_fixture()
      account = account_fixture(client.tenant)
      customer = customer_fixture(client.tenant)
      key = "credit-memo-create-#{System.unique_integer([:positive])}"
      payload = rest_create_payload(account.id, customer.id)

      created =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/credit_memos", payload)

      response = json_response(created, 201)

      {_scope, source_digest} =
        Digest.idempotency("credit-memo-generated-source:api", "idempotency:#{key}")

      assert response["data"]["source_system"] == "api"
      assert response["data"]["source_id"] == "api-#{source_digest}"
      assert response["data"]["status"] == "open"

      assert TenantRecords.get!(client.tenant.id, Account, account.id).code ==
               nil

      assert [group] =
               TenantRecords.all(client.tenant.id, LedgerMutationGroup)

      assert [mutation] =
               TenantRecords.all(client.tenant.id, CanonicalMutation)

      assert [version] =
               TenantRecords.all(client.tenant.id, CanonicalVersion)

      assert group.group_kind == :api
      assert group.initiator_kind == :api_client
      assert group.initiator_id == client.id
      assert group.actor_id == nil
      assert group.executor_id == "BackfillWeb.Api.CreditMemos.Controller:create"
      assert group.idempotency_scope == "credit_memo:api:command"
      assert mutation.operation == :create
      assert mutation.document_id == response["id"]
      assert mutation.result_version_id == version.id
      assert version.mutation_id == mutation.id
      assert version.provenance_coverage_state == :covered
      assert version.payload["customer_id"] == customer.id
      assert get_in(version.payload, ["lines", Access.at(0), "account_id"]) == account.id
      assert get_in(version.payload, ["lines", Access.at(0), "line_key"]) == "provider-line-1"

      assert mutation.command["application_projection"]["edge_authority"] == "not_claimed"
      assert mutation.command["application_projection"]["amount_applied"] == "0"
      assert mutation.command["hook_execution"] == mutation.read_set["hook_execution"]

      assert get_in(mutation.command, ["hook_execution", "selection", "action_type"]) ==
               "create"

      assert mutation.command["entity_reads"] == mutation.read_set["entity_reads"]
      assert get_in(mutation.read_set, ["entity_reads", "customer", "id"]) == customer.id

      assert Enum.map(mutation.read_set["entity_reads"]["accounts"], & &1["id"]) == [
               account.id
             ]

      assert Enum.count(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
               job.args["resource_id"] == response["id"] and
                 job.args["actor_type"] == "api_client" and
                 job.args["actor_id"] == client.id
             end) == 1

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/credit_memos", payload)

      assert json_response(retry, 201) == response
      assert get_resp_header(retry, "idempotency-replayed") == ["true"]
      assert TenantRecords.count(client.tenant.id, CreditMemo) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1

      changed_action =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> put("/v1/credit_memos/#{response["id"]}", %{"memo" => "changed action"})

      assert %{"code" => "idempotency_key_conflict"} = json_response(changed_action, 409)

      second_actor = api_client_fixture(%{tenant: client.tenant, name: "Second API actor"})

      changed_actor =
        build_conn()
        |> bearer_auth(second_actor)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/credit_memos", payload)

      assert %{"code" => "conflict"} = json_response(changed_actor, 409)
      assert TenantRecords.count(client.tenant.id, CreditMemo) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
    end

    test "create is release-stable after response loss and rejects changed intent", %{conn: conn} do
      client = api_client_fixture()
      account = account_fixture(client.tenant)
      key = "credit-memo-release-#{System.unique_integer([:positive])}"
      payload = rest_create_payload(account.id)
      previous_release = System.get_env("BACKFILL_RELEASE_DIGEST")

      on_exit(fn ->
        if previous_release,
          do: System.put_env("BACKFILL_RELEASE_DIGEST", previous_release),
          else: System.delete_env("BACKFILL_RELEASE_DIGEST")
      end)

      System.put_env("BACKFILL_RELEASE_DIGEST", "credit-memo-release-a")

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/credit_memos", Jason.encode!(payload))

      response = json_response(first, 201)

      group =
        TenantRecords.one!(client.tenant.id, LedgerMutationGroup)

      accepted_at = group.accepted_at
      assert group.executor_version == "credit-memo-release-a"

      Repo.with_tenant(client.tenant.id, fn ->
        Repo.delete_all(
          from(record in IdempotencyRecord,
            where: record.tenant_id == ^client.tenant.id
          )
        )
      end)

      System.put_env("BACKFILL_RELEASE_DIGEST", "credit-memo-release-b")

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/credit_memos", Jason.encode!(payload))

      assert json_response(retry, 201) == response

      rehydrated =
        TenantRecords.get!(client.tenant.id, LedgerMutationGroup, group.id)

      assert rehydrated.accepted_at == accepted_at
      assert rehydrated.executor_version == "credit-memo-release-a"
      assert rehydrated.executor_digest == "credit-memo-release-a"

      changed =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post(
          "/v1/credit_memos",
          payload |> Map.put("memo", "changed") |> Jason.encode!()
        )

      assert %{"code" => "idempotency_key_conflict"} = json_response(changed, 409)
      assert TenantRecords.count(client.tenant.id, CreditMemo) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
    end

    test "generated request identity is deterministic when Idempotency-Key is absent", %{
      conn: conn
    } do
      client = api_client_fixture()
      account = account_fixture(client.tenant)
      payload = rest_create_payload(account.id)

      created =
        conn
        |> bearer_auth(client)
        |> post("/v1/credit_memos", payload)

      response = json_response(created, 201)
      [request_id] = get_resp_header(created, "x-request-id")

      {_scope, source_digest} =
        Digest.idempotency("credit-memo-generated-source:api", "request:#{request_id}")

      assert response["data"]["source_id"] == "api-#{source_digest}"

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("x-request-id", request_id)
        |> post("/v1/credit_memos", payload)

      assert json_response(retry, 201) == response
      assert TenantRecords.count(client.tenant.id, LedgerMutationGroup) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1
    end

    test "strict identity, finance scope, and server authority reject before state", %{conn: conn} do
      read_only = api_client_fixture(%{scopes: ["finance:read"]})

      forbidden =
        conn
        |> bearer_auth(read_only)
        |> post("/v1/credit_memos", %{})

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
          |> post("/v1/credit_memos", %{})

        assert %{"code" => "invalid_idempotency_key", "message" => ^expected} =
                 json_response(rejected, 400)
      end

      repeated =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "first")
        |> Map.update!(:req_headers, &[{"idempotency-key", "second"} | &1])
        |> put("/v1/credit_memos/#{Ecto.UUID.generate()}", %{})

      assert %{
               "code" => "invalid_idempotency_key",
               "message" => "Only one Idempotency-Key header is allowed."
             } = json_response(repeated, 400)

      forged =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-forged")
        |> post("/v1/credit_memos", %{
          "memo_id" => "forged-business-source",
          "source_system" => "forged",
          "connection_id" => Ecto.UUID.generate(),
          "actor_id" => Ecto.UUID.generate(),
          "amount_applied" => "10"
        })

      assert %{"code" => "validation_error"} = json_response(forged, 422)
      assert TenantRecords.count(client.tenant.id, CreditMemo) == 0
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 0
    end

    test "update preserves omitted state, versions stable-line changes, and keeps root-only application truth",
         %{conn: conn} do
      client = api_client_fixture()
      first_account = account_fixture(client.tenant)
      second_account = account_fixture(client.tenant, "Second Credit Memo Revenue")

      create_payload = rest_create_payload(first_account.id)

      created =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-update-create")
        |> post("/v1/credit_memos", create_payload)

      response = json_response(created, 201)
      update_key = "credit-memo-update-#{System.unique_integer([:positive])}"

      update_payload = %{
        "memo" => "partial update",
        "lines" => [
          line("provider-line-2", second_account.id, "40.00"),
          line("provider-line-1", first_account.id, "60.00")
        ],
        "total_amount" => "100.00"
      }

      updated =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", update_key)
        |> put("/v1/credit_memos/#{response["id"]}", update_payload)

      updated_response = json_response(updated, 200)
      assert updated_response["data"]["currency"] == "USD"
      assert updated_response["data"]["status"] == "open"
      assert get_resp_header(updated, "idempotency-replayed") == ["false"]

      versions =
        TenantRecords.all(
          client.tenant.id,
          from(version in CanonicalVersion,
            where:
              version.tenant_id == ^client.tenant.id and
                version.document_id == ^response["id"],
            order_by: version.version_sequence
          )
        )

      assert length(versions) == 2
      latest = List.last(versions)
      assert latest.payload["document_number"] == create_payload["document_number"]
      assert latest.payload["memo"] == "partial update"

      assert Enum.map(latest.payload["lines"], & &1["line_key"]) == [
               "provider-line-1",
               "provider-line-2"
             ]

      mutation =
        TenantRecords.one!(
          client.tenant.id,
          from(mutation in CanonicalMutation,
            where:
              mutation.tenant_id == ^client.tenant.id and
                mutation.operation == :replace and not is_nil(mutation.expected_base_version_id)
          )
        )

      assert mutation.expected_base_version_id == hd(versions).id
      assert mutation.command["application_projection"]["edge_authority"] == "not_claimed"

      assert get_in(mutation.command, ["hook_execution", "selection", "action_type"]) ==
               "update"

      assert mutation.command["hook_execution"] == mutation.read_set["hook_execution"]
      assert CreditMemoApplicationService.get_applications(client.tenant.id, response["id"]) == []

      assert Enum.count(all_enqueued(worker: Backfill.Workers.AuditLogWorker), fn job ->
               job.args["resource_id"] == response["id"] and
                 job.args["actor_type"] == "api_client" and
                 job.args["actor_id"] == client.id
             end) == 2

      retry =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", update_key)
        |> put("/v1/credit_memos/#{response["id"]}", update_payload)

      assert json_response(retry, 200) == updated_response
      assert get_resp_header(retry, "idempotency-replayed") == ["true"]
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 2
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 2

      application_edit =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-application-edit")
        |> put("/v1/credit_memos/#{response["id"]}", %{"amount_applied" => "10"})

      assert %{"code" => "validation_error"} = json_response(application_edit, 422)

      changed_body =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", update_key)
        |> put("/v1/credit_memos/#{response["id"]}", %{"memo" => "different"})

      assert %{"code" => "idempotency_key_conflict"} = json_response(changed_body, 409)

      changed_path =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", update_key)
        |> put("/v1/credit_memos/#{Ecto.UUID.generate()}", update_payload)

      assert %{"code" => "idempotency_key_conflict"} = json_response(changed_path, 409)

      Repo.with_tenant(client.tenant.id, fn ->
        Repo.delete_all(
          from(record in IdempotencyRecord,
            where:
              record.tenant_id == ^client.tenant.id and
                record.api_client_id == ^client.id and
                record.method == "PUT" and
                record.path == ^"/v1/credit_memos/#{response["id"]}" and
                record.key_prefix == ^String.slice(update_key, 0, 16)
          )
        )
      end)

      changed_path_after_response_cache_loss =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", update_key)
        |> put("/v1/credit_memos/#{Ecto.UUID.generate()}", update_payload)

      assert %{"code" => "conflict"} =
               json_response(changed_path_after_response_cache_loss, 409)

      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 2
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 2

      foreign_actor = api_client_fixture()

      hidden_tenant =
        build_conn()
        |> bearer_auth(foreign_actor)
        |> put_req_header("idempotency-key", update_key)
        |> put("/v1/credit_memos/#{response["id"]}", update_payload)

      assert %{"code" => "not_found"} = json_response(hidden_tenant, 404)

      equal_content =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-update-equal-content")
        |> put("/v1/credit_memos/#{response["id"]}", update_payload)

      assert json_response(equal_content, 200) == updated_response
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 3
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 2

      restored =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-update-restore-a")
        |> put("/v1/credit_memos/#{response["id"]}", %{
          "memo" => nil,
          "lines" => create_payload["lines"],
          "total_amount" => create_payload["total_amount"]
        })

      assert json_response(restored, 200)["id"] == response["id"]

      restored_versions =
        TenantRecords.all(
          client.tenant.id,
          from(version in CanonicalVersion,
            where:
              version.tenant_id == ^client.tenant.id and
                version.document_id == ^response["id"],
            order_by: version.version_sequence
          )
        )

      assert length(restored_versions) == 3

      assert hd(restored_versions).canonical_content_hash ==
               List.last(restored_versions).canonical_content_hash

      assert Enum.map(List.last(restored_versions).payload["lines"], & &1["line_key"]) == [
               "provider-line-1"
             ]

      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 4
    end

    test "memo-only update preserves an authenticated application and cannot apply twice",
         %{conn: conn} do
      client = api_client_fixture()
      account = account_fixture(client.tenant)
      customer = customer_fixture(client.tenant)

      created =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-applied-create")
        |> post("/v1/credit_memos", rest_create_payload(account.id, customer.id))

      response = json_response(created, 201)

      invoice =
        create_canonical_invoice!(
          %{
            tenant_id: client.tenant.id,
            source_system: "test",
            source_id: "credit-memo-rest-application-invoice",
            document_number: "INV-CM-REST-APPLICATION",
            document_type: "finance.invoice",
            currency: "USD",
            total_amount: "100.00",
            balance_due: "100.00",
            amount_paid: "0.00",
            document_date: ~D[2026-07-27],
            approval_status: :approved,
            payment_status: :unpaid,
            customer_id: customer.id
          },
          tenant: client.tenant.id,
          authorize?: false
        )

      {:ok, _invoice_version} =
        Versioning.create_version(invoice, "finance.invoice", client.tenant.id,
          payload_map: invoice_version_payload(invoice)
        )

      {user, _tenant, tenant_user} =
        AccountsFixtures.user_with_tenant_fixture(%{tenant: client.tenant})

      actor = Actor.new(user, client.tenant, tenant_user)
      memo = TenantRecords.get!(client.tenant.id, CreditMemo, response["id"])
      application_key = "credit-memo-rest-application-#{Ecto.UUID.generate()}"
      application_opts = application_opts(actor, memo.id, application_key)

      assert {:ok, applied} =
               CreditMemoWorkflow.apply_credit(
                 client.tenant,
                 memo,
                 %{invoice.id => Decimal.new("100.00")},
                 application_opts
               )

      assert Decimal.equal?(applied.amount_applied, Decimal.new("100.00"))
      assert Decimal.equal?(applied.amount_remaining, Decimal.new("0"))
      assert applied.application_status == :applied

      updated =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-applied-memo-update")
        |> put("/v1/credit_memos/#{response["id"]}", %{"memo" => "preserve application"})

      updated_response = json_response(updated, 200)
      assert updated_response["data"]["status"] == "applied"

      stored_memo =
        TenantRecords.get!(client.tenant.id, CreditMemo, response["id"])

      stored_invoice =
        TenantRecords.get!(client.tenant.id, Invoice, invoice.id)

      assert Decimal.equal?(stored_memo.amount_applied, Decimal.new("100.00"))
      assert Decimal.equal?(stored_memo.amount_remaining, Decimal.new("0"))
      assert stored_memo.application_status == :applied
      assert Decimal.equal?(stored_invoice.amount_paid, Decimal.new("100.00"))
      assert Decimal.equal?(stored_invoice.balance_due, Decimal.new("0"))
      assert stored_invoice.payment_status == :paid

      assert [%{invoice_id: invoice_id, amount: applied_amount}] =
               CreditMemoApplicationService.get_applications(
                 client.tenant.id,
                 response["id"]
               )

      assert invoice_id == invoice.id
      assert Decimal.equal?(applied_amount, Decimal.new("100.00"))

      latest =
        TenantRecords.one!(
          client.tenant.id,
          from(version in CanonicalVersion,
            where:
              version.tenant_id == ^client.tenant.id and
                version.document_id == ^response["id"] and version.latest
          )
        )

      assert latest.payload["memo"] == "preserve application"
      assert latest.payload["amount_applied"] == "100"
      assert latest.payload["amount_remaining"] == "0"
      assert latest.payload["application_status"] == "applied"

      assert {:ok, retried_application} =
               CreditMemoWorkflow.apply_credit(
                 client.tenant,
                 stored_memo,
                 %{invoice.id => Decimal.new("100.00")},
                 application_opts(actor, stored_memo.id, "#{application_key}-second")
               )

      assert Decimal.equal?(retried_application.amount_applied, Decimal.new("100.00"))
      assert Decimal.equal?(retried_application.amount_remaining, Decimal.new("0"))

      assert length(
               CreditMemoApplicationService.get_applications(
                 client.tenant.id,
                 response["id"]
               )
             ) == 1

      unchanged_invoice =
        TenantRecords.get!(client.tenant.id, Invoice, invoice.id)

      assert Decimal.equal?(unchanged_invoice.amount_paid, Decimal.new("100.00"))
    end

    test "REST correction rejects lifecycle, body identity, and unclaimed relationship authority",
         %{conn: conn} do
      client = api_client_fixture()
      account = account_fixture(client.tenant)

      invalid_creates = [
        {"missing-status", Map.delete(rest_create_payload(account.id), "status")},
        {"applied-status", Map.put(rest_create_payload(account.id), "status", "applied")},
        {"partial-status",
         Map.put(rest_create_payload(account.id), "status", "partially_applied")},
        {"void-status", Map.put(rest_create_payload(account.id), "status", "void")},
        {"void-approval", Map.put(rest_create_payload(account.id), "approval_status", "void")},
        {"invoice-edge",
         Map.put(rest_create_payload(account.id), "invoice_id", Ecto.UUID.generate())}
      ]

      for {name, payload} <- invalid_creates do
        rejected =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header("idempotency-key", "credit-memo-create-authority-#{name}")
          |> post("/v1/credit_memos", payload)

        assert %{"code" => "validation_error"} = json_response(rejected, 422)
      end

      created =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-correction-authority-create")
        |> post("/v1/credit_memos", rest_create_payload(account.id))

      response = json_response(created, 201)

      invalid_updates = [
        {"application-lifecycle", %{"status" => "applied"}},
        {"void-status", %{"status" => "void"}},
        {"approval-lifecycle", %{"approval_status" => "approved"}},
        {"void-approval", %{"approval_status" => "void"}},
        {"invoice-edge", %{"invoice_id" => Ecto.UUID.generate()}},
        {"body-id", %{"id" => Ecto.UUID.generate()}}
      ]

      for {name, payload} <- invalid_updates do
        rejected =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header("idempotency-key", "credit-memo-update-authority-#{name}")
          |> put("/v1/credit_memos/#{response["id"]}", payload)

        assert %{"code" => "validation_error"} = json_response(rejected, 422)
      end

      assert TenantRecords.count(client.tenant.id, CreditMemo) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1

      voided =
        build_conn()
        |> bearer_auth(client)
        |> post("/v1/credit_memos/#{response["id"]}/void")

      assert json_response(voided, 200)["data"]["approval_status"] == "void"

      void_correction =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-update-existing-void")
        |> put("/v1/credit_memos/#{response["id"]}", %{"memo" => "must stay void"})

      assert %{"code" => "validation_error"} = json_response(void_correction, 422)
    end

    test "update appends the authenticated legacy type transition and fails closed without a head",
         %{conn: conn} do
      client = api_client_fixture()
      account = account_fixture(client.tenant)
      source_id = "legacy-rest-credit-memo-#{System.unique_integer([:positive])}"

      legacy_payload =
        account.id
        |> rest_create_payload()
        |> Map.merge(%{
          "memo_id" => source_id,
          "source_id" => source_id,
          "source_system" => "api",
          "connection_id" => ConnectionDefaults.ensure_api_connection_id!(client.tenant),
          "amount_applied" => "0",
          "amount_remaining" => "100",
          "application_status" => "open"
        })

      assert {:ok, legacy_result} =
               CreditMemoWorkflow.process(client.tenant, legacy_payload, quarantine?: false)

      legacy =
        TenantRecords.get!(client.tenant.id, CanonicalVersion, legacy_result.document_version_id)

      assert legacy.document_type == "credit_memo"

      immutable_legacy = %{
        payload: legacy.payload,
        payload_hash: legacy.payload_hash,
        canonical_content_hash: legacy.canonical_content_hash,
        parent_version_id: legacy.parent_version_id
      }

      updated =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-legacy-transition")
        |> put("/v1/credit_memos/#{legacy_result.document_id}", %{
          "memo" => "authenticated REST correction"
        })

      assert json_response(updated, 200)["id"] == legacy_result.document_id

      versions =
        TenantRecords.all(
          client.tenant.id,
          from(version in CanonicalVersion,
            where:
              version.tenant_id == ^client.tenant.id and
                version.document_id == ^legacy_result.document_id,
            order_by: version.version_sequence
          )
        )

      assert Enum.map(versions, & &1.document_type) == [
               "credit_memo",
               "finance.credit_memo",
               "finance.credit_memo"
             ]

      assert %{
               payload: legacy.payload,
               payload_hash: legacy.payload_hash,
               canonical_content_hash: legacy.canonical_content_hash,
               parent_version_id: legacy.parent_version_id
             } == immutable_legacy

      mutations =
        TenantRecords.all(
          client.tenant.id,
          from(mutation in CanonicalMutation,
            where:
              mutation.tenant_id == ^client.tenant.id and
                mutation.document_id == ^legacy_result.document_id,
            order_by: mutation.group_ordinal
          )
        )

      assert Enum.map(mutations, & &1.operation) == [:document_type_transition, :replace]
      assert Enum.map(mutations, & &1.result_version_id) == Enum.map(tl(versions), & &1.id)

      orphan = credit_memo_fixture(client.tenant)

      no_head =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", "credit-memo-no-head")
        |> put("/v1/credit_memos/#{orphan.id}", %{"memo" => "must fail"})

      assert %{"code" => "conflict"} = json_response(no_head, 409)
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 2
    end

    test "line, customer, and account dependencies fail closed before canonical state", %{
      conn: _conn
    } do
      client = api_client_fixture()
      account = account_fixture(client.tenant)
      foreign = api_client_fixture()
      foreign_account = account_fixture(foreign.tenant)
      foreign_customer = customer_fixture(foreign.tenant)

      invalid_payloads = [
        {"missing-line-key",
         rest_create_payload(account.id)
         |> put_in(["lines", Access.at(0)], %{"amount" => "100", "account_id" => account.id})},
        {"duplicate-line-key",
         rest_create_payload(account.id)
         |> Map.put("lines", [
           line("duplicate", account.id, "50"),
           line("duplicate", account.id, "50")
         ])},
        {"unstable-line-key",
         rest_create_payload(account.id)
         |> Map.put("lines", [line("line_1", account.id, "100")])},
        {"foreign-account", rest_create_payload(foreign_account.id)},
        {"foreign-customer",
         rest_create_payload(account.id) |> Map.put("customer_id", foreign_customer.id)},
        {"malformed-account",
         rest_create_payload(account.id)
         |> put_in(["lines", Access.at(0), "account_id"], "4000")},
        {"malformed-customer",
         rest_create_payload(account.id) |> Map.put("customer_id", "customer-code")},
        {"unclaimed-exchange-rate",
         rest_create_payload(account.id) |> Map.put("exchange_rate", "1.25")},
        {"cross-currency-without-rate-authority",
         rest_create_payload(account.id) |> Map.put("applied_document_currency", "EUR")},
        {"account-code-only",
         rest_create_payload(account.id)
         |> put_in(["lines", Access.at(0)], %{
           "line_ref" => "account-code-only",
           "amount" => "100",
           "account_code" => "4000"
         })}
      ]

      for {name, payload} <- invalid_payloads do
        rejected =
          build_conn()
          |> bearer_auth(client)
          |> put_req_header(
            "idempotency-key",
            "credit-memo-invalid-#{name}-#{System.unique_integer([:positive])}"
          )
          |> post("/v1/credit_memos", payload)

        assert rejected.status == 422,
               "#{name} returned #{rejected.status}: #{rejected.resp_body}"

        assert json_response(rejected, 422)["code"] == "validation_error"
      end

      assert TenantRecords.count(client.tenant.id, CreditMemo) == 0
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 0
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 0
    end

    test "create and update require API authentication", %{conn: conn} do
      create =
        conn
        |> put_req_header("idempotency-key", "credit-memo-unauthenticated-create")
        |> post("/v1/credit_memos", %{})

      assert %{"code" => "unauthorized"} = json_response(create, 401)

      update =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("idempotency-key", "credit-memo-unauthenticated-update")
        |> put("/v1/credit_memos/#{Ecto.UUID.generate()}", %{})

      assert %{"code" => "unauthorized"} = json_response(update, 401)
    end
  end

  describe "GET /v1/credit_memos" do
    test "returns empty list when no credit memos", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/credit_memos")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns credit memos list", %{conn: conn} do
      client = api_client_fixture()
      memo_record = credit_memo_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/credit_memos")

      assert %{
               "object" => "list",
               "data" => [memo],
               "pagination" => _
             } = json_response(conn, 200)

      assert memo["object"] == "credit_memo"
      assert memo["data"]["currency"] == "USD"
      assert memo["data"]["source_id"] == memo_record.source_id
    end

    test "filters by application status", %{conn: conn} do
      client = api_client_fixture()
      _open = credit_memo_fixture(client.tenant, %{status: "open"})
      _applied = credit_memo_fixture(client.tenant, %{status: "applied"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/credit_memos?status=applied")

      assert %{"data" => memos} = json_response(conn, 200)
      assert length(memos) == 1
      assert hd(memos)["data"]["status"] == "applied"
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for _i <- 1..3 do
        credit_memo_fixture(client.tenant)
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/credit_memos?limit=2&page=1")

      assert %{
               "data" => memos,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(memos) == 2
    end

    test "rejects invalid filters", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/credit_memos?status=missing")

      assert %{
               "status" => "error",
               "code" => "validation_error",
               "details" => %{"status" => _}
             } = json_response(conn, 422)
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/credit_memos")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/credit_memos/:id" do
    test "returns a single credit memo", %{conn: conn} do
      client = api_client_fixture()
      memo = credit_memo_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/credit_memos/#{memo.id}")

      response = json_response(conn, 200)
      assert response["object"] == "credit_memo"
      assert response["id"] == memo.id
      assert response["data"]["currency"] == "USD"
      assert response["data"]["source_id"] == memo.source_id
    end

    test "returns 404 for non-existent credit memo", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/credit_memos/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "DELETE /v1/credit_memos/:id" do
    test "deletes a credit memo", %{conn: conn} do
      client = api_client_fixture()
      memo = provenance_credit_memo_fixture(conn, client)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/credit_memos/#{memo.id}")

      response = json_response(conn, 200)
      assert response["deleted"] == true
    end

    test "returns 404 for non-existent credit memo", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/credit_memos/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "credit memo lifecycle endpoints" do
    test "submits a draft credit memo for approval", %{conn: conn} do
      client = api_client_fixture()
      memo = provenance_credit_memo_fixture(conn, client)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/credit_memos/#{memo.id}/submit")

      response = json_response(conn, 200)
      assert response["object"] == "credit_memo"
      assert response["data"]["approval_status"] == "pending_approval"
    end

    test "approves a pending credit memo", %{conn: conn} do
      tenant = Backfill.TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      client = api_client_fixture(%{tenant: tenant})

      memo =
        conn
        |> provenance_credit_memo_fixture(client)
        |> submit_credit_memo_fixture(conn, client)

      response =
        conn
        |> bearer_auth(client)
        |> post("/v1/credit_memos/#{memo.id}/approve")
        |> json_response(200)

      assert response["id"] == memo.id
      assert response["data"]["approval_status"] == "approved"
    end

    test "rejecting a draft credit memo returns a conflict without changing the memo", %{
      conn: conn
    } do
      client = api_client_fixture()
      memo = provenance_credit_memo_fixture(conn, client)

      rejected =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", Ecto.UUID.generate())
        |> post("/v1/credit_memos/#{memo.id}/reject")

      assert %{"status" => "error", "code" => "conflict", "message" => message} =
               json_response(rejected, 409)

      assert message =~ "lifecycle action is not valid"

      response =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/credit_memos/#{memo.id}")
        |> json_response(200)

      assert response["id"] == memo.id
      assert response["data"]["approval_status"] == "draft"
      assert response["data"]["status"] == "open"
      assert TenantRecords.count(client.tenant.id, CanonicalVersion) == 1
      assert TenantRecords.count(client.tenant.id, CanonicalMutation) == 1
    end

    test "rejects a pending credit memo", %{conn: conn} do
      client = api_client_fixture()

      memo =
        conn
        |> provenance_credit_memo_fixture(client)
        |> submit_credit_memo_fixture(conn, client)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/credit_memos/#{memo.id}/reject")

      response = json_response(conn, 200)
      assert response["data"]["approval_status"] == "rejected"
    end

    test "voids a credit memo", %{conn: conn} do
      client = api_client_fixture()
      memo = provenance_credit_memo_fixture(conn, client)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/credit_memos/#{memo.id}/void")

      response = json_response(conn, 200)
      assert response["data"]["approval_status"] == "void"
    end

    test "returns 409 for an invalid lifecycle state", %{conn: conn} do
      client = api_client_fixture()

      memo =
        conn
        |> provenance_credit_memo_fixture(client)
        |> submit_credit_memo_fixture(conn, client)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/credit_memos/#{memo.id}/submit")

      assert %{
               "status" => "error",
               "code" => "conflict",
               "message" => message
             } = json_response(conn, 409)

      assert message =~ "lifecycle action is not valid"
    end
  end

  defp provenance_credit_memo_fixture(conn, client) do
    account = account_fixture(client.tenant)
    customer = customer_fixture(client.tenant)
    key = "credit-memo-fixture-#{Ecto.UUID.generate()}"

    created =
      conn
      |> bearer_auth(client)
      |> put_req_header("idempotency-key", key)
      |> post("/v1/credit_memos", rest_create_payload(account.id, customer.id))

    id = json_response(created, 201)["id"]

    Procurement.get_canonical_credit_memo!(id,
      tenant: client.tenant.id,
      authorize?: false
    )
  end

  defp submit_credit_memo_fixture(memo, conn, client) do
    submitted =
      conn
      |> bearer_auth(client)
      |> post("/v1/credit_memos/#{memo.id}/submit")

    assert json_response(submitted, 200)["data"]["approval_status"] == "pending_approval"

    Procurement.get_canonical_credit_memo!(memo.id,
      tenant: client.tenant.id,
      authorize?: false
    )
  end

  defp credit_memo_fixture(tenant, attrs \\ %{}) do
    {:ok, memo} =
      Ash.create(
        CreditMemo,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "test-cm-#{System.unique_integer([:positive])}",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            issued_at: ~U[2026-04-01 00:00:00Z],
            status: "draft"
          },
          attrs
        ),
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    memo
  end

  defp account_fixture(tenant, name \\ "Credit Memo Revenue Without Code") do
    account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "credit-memo-account-#{System.unique_integer([:positive])}",
          name: name,
          type: "revenue",
          sub_type: "sales",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    Repo.with_tenant(tenant.id, fn ->
      assert {1, _} = Repo.update_all(where(Account, id: ^account.id), set: [code: nil])
    end)

    account
  end

  defp customer_fixture(tenant) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_id" => "credit-memo-customer-#{System.unique_integer([:positive])}",
            "source_system" => "api",
            "name" => "Credit Memo Customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    customer
  end

  defp rest_create_payload(account_id, customer_id \\ nil) do
    %{
      "document_number" => "CM-REST-#{System.unique_integer([:positive])}",
      "approval_status" => "draft",
      "status" => "open",
      "currency" => "USD",
      "total_amount" => "100.00",
      "subtotal" => "100.00",
      "tax_amount" => "0.00",
      "discount_amount" => "0.00",
      "document_date" => "2026-07-27",
      "effective_date" => "2026-07-27",
      "issued_at" => "2026-07-27T10:00:00Z",
      "metadata" => %{"business_reference" => "rest-credit-memo"},
      "lines" => [line("provider-line-1", account_id, "100.00")]
    }
    |> then(fn payload ->
      if customer_id, do: Map.put(payload, "customer_id", customer_id), else: payload
    end)
  end

  defp line(line_ref, account_id, amount) do
    %{
      "line_ref" => line_ref,
      "line_type" => "product",
      "description" => "REST Credit Memo",
      "amount" => amount,
      "quantity" => "1",
      "unit_amount" => amount,
      "account_id" => account_id,
      "tax_amount" => "0",
      "taxable_amount" => amount,
      "tax_rate" => "0",
      "discount_amount" => "0",
      "return_quantity" => "1",
      "dimensions" => %{},
      "metadata" => %{}
    }
  end

  defp application_opts(actor, target_document_id, key) do
    [
      actor: actor,
      actor_provenance: [
        surface: :ui,
        action: :apply,
        target_document_id: target_document_id,
        idempotency_scope: "credit_memo:ui:application",
        idempotency_key: key,
        correlation_id: key,
        executor_id: "CreditMemos.ControllerTest:application",
        executor_version: "test-v1",
        executor_digest: String.duplicate("d", 64)
      ]
    ]
  end

  defp invoice_version_payload(invoice) do
    %{
      "source_id" => invoice.source_id,
      "source_system" => invoice.source_system,
      "connection_id" => invoice.connection_id,
      "document_number" => invoice.document_number,
      "customer_id" => invoice.customer_id,
      "approval_status" => "approved",
      "payment_status" => "unpaid",
      "status" => "approved",
      "currency" => invoice.currency,
      "total_amount" => Decimal.to_string(invoice.total_amount),
      "balance_due" => Decimal.to_string(invoice.balance_due),
      "amount_paid" => Decimal.to_string(invoice.amount_paid),
      "document_date" => Date.to_iso8601(invoice.document_date),
      "effective_date" => Date.to_iso8601(invoice.document_date),
      "issued_at" => "2026-07-27T00:00:00Z",
      "lines" => []
    }
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

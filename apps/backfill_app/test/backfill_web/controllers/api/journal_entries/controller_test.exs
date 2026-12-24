# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.JournalEntries.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, JournalEntry}
  alias Backfill.TenantsFixtures
  alias Backfill.Test.{PolicyJournalFixtures, TenantRecords}

  describe "GET /v1/journal_entries" do
    test "returns empty list when no journal entries", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns journal entries list", %{conn: conn} do
      client = api_client_fixture()
      _entry = journal_entry_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries")

      assert %{
               "object" => "list",
               "data" => [entry],
               "pagination" => _
             } = json_response(conn, 200)

      assert entry["object"] == "journal_entry"
      assert entry["data"]["status"] == "draft"
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()
      _draft = journal_entry_fixture(client.tenant)

      _posted =
        journal_entry_fixture(client.tenant, %{status: :posted, posted_at: DateTime.utc_now()})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries?status=draft")

      assert %{"data" => entries} = json_response(conn, 200)
      assert length(entries) == 1
      assert hd(entries)["data"]["status"] == "draft"
    end

    test "rejects invalid filters", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries?status=bogus")

      assert %{"status" => "error", "code" => "validation_error"} = json_response(conn, 422)

      conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/journal_entries?start_date=not-a-date")

      assert %{"status" => "error", "code" => "validation_error"} = json_response(conn, 422)
    end

    test "respects pagination params", %{conn: conn} do
      client = api_client_fixture()

      for _i <- 1..3 do
        journal_entry_fixture(client.tenant)
      end

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries?limit=2&page=1")

      assert %{
               "data" => entries,
               "pagination" => %{"page" => 1, "limit" => 2}
             } = json_response(conn, 200)

      assert length(entries) == 2
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/journal_entries")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/journal_entries/:id" do
    test "returns a single journal entry with lines", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries/#{entry.id}")

      response = json_response(conn, 200)
      assert response["object"] == "journal_entry"
      assert response["id"] == entry.id
      assert response["data"]["status"] == "draft"
      assert is_list(response["data"]["lines"])
      assert Map.has_key?(response["data"], "totals")
      assert response["data"]["functional_currency"] == "USD"
      assert response["data"]["primary_transaction_currency"] == "USD"
      assert response["data"]["currency_schema_version"] == 1
      assert response["data"]["currency_conversion_status"] == "not_required"

      assert response["data"]["functional_totals"] == %{
               "currency" => "USD",
               "debits" => "100.00",
               "credits" => "100.00",
               "balanced" => true
             }

      assert response["data"]["transaction_totals"] == [
               %{
                 "currency" => "USD",
                 "debits" => "100.00",
                 "credits" => "100.00",
                 "balanced" => true
               }
             ]

      assert Enum.all?(response["data"]["lines"], fn line ->
               line["transaction_currency"] == "USD" and
                 line["functional_currency"] == "USD" and
                 line["exchange_rate"] == "1"
             end)
    end

    test "marks functional totals unavailable for unresolved legacy entries", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant)
      entry_id = Ecto.UUID.dump!(entry.id)

      Repo.with_tenant(client.tenant.id, fn ->
        Repo.query!(
          "UPDATE finance_journal_entries SET currency_conversion_status = 'legacy_unresolved' WHERE id = $1",
          [entry_id]
        )

        Repo.query!(
          "UPDATE finance_journal_entry_lines SET functional_currency = NULL, functional_debit_amount = NULL, functional_credit_amount = NULL WHERE journal_entry_id = $1",
          [entry_id]
        )
      end)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries/#{entry.id}")

      assert json_response(conn, 200)["data"]["functional_totals"] == %{
               "available" => false,
               "balanced" => nil,
               "credits" => nil,
               "currency" => "USD",
               "debits" => nil,
               "reason" => "legacy_unresolved"
             }
    end

    test "returns 404 for non-existent journal entry", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/journal_entries/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  test "all journal writes require an explicit retry identity", %{conn: conn} do
    client = api_client_fixture()
    path = "/v1/journal_entries/#{Ecto.UUID.generate()}"

    for {method, url} <- [
          {:post, "/v1/journal_entries"},
          {:put, path},
          {:delete, path},
          {:post, path <> "/confirm"},
          {:patch, path <> "/memo"}
        ] do
      response =
        conn
        |> bearer_auth(client)
        |> delete_req_header("idempotency-key")
        |> Phoenix.ConnTest.dispatch(@endpoint, method, url, %{})
        |> json_response(422)

      assert %{"code" => "validation_error", "details" => %{"idempotency_key" => _}} = response
    end
  end

  describe "POST /v1/journal_entries" do
    test "creates a draft journal entry with lines", %{conn: conn} do
      client = api_client_fixture()
      {cash, revenue} = create_accounts(client.tenant, code?: false)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries", %{
          "entry_date" => "2025-06-15",
          "memo" => "Test entry",
          "period_unlock_password" => "synthetic-unlock",
          "lines" => [
            %{"account_id" => cash.id, "debit_amount" => "100.00"},
            %{"account_id" => revenue.id, "credit_amount" => "100.00"}
          ]
        })

      response = json_response(conn, 201)
      refute conn.resp_body =~ "synthetic-unlock"
      refute Map.has_key?(response["data"], "period_unlock_password")
      assert response["object"] == "journal_entry"
      assert response["data"]["status"] == "draft"
      assert response["data"]["memo"] == "Test entry"
      assert length(response["data"]["lines"]) == 2
      assert Enum.all?(response["data"]["lines"], & &1["account_id"])
      assert response["data"]["totals"]["balanced"] == true
      assert Enum.all?(response["data"]["lines"], &is_binary(&1["line_ref"]))
    end

    test "retries one create command without duplicating the journal", %{conn: conn} do
      client = api_client_fixture()
      {cash, revenue} = create_accounts(client.tenant, code?: false)
      key = "rest-journal-retry"

      payload = %{
        "entry_date" => "2025-06-15",
        "memo" => "Retry-safe entry",
        "lines" => [
          %{"account_id" => cash.id, "debit_amount" => "100.00"},
          %{"account_id" => revenue.id, "credit_amount" => "100.00"}
        ]
      }

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/journal_entries", payload)
        |> json_response(201)

      retried =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/journal_entries", payload)
        |> json_response(201)

      assert retried["id"] == first["id"]
    end

    test "accepts finance write scope for journal-entry mutations", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read", "finance:write"]})
      {cash, revenue} = create_accounts(client.tenant, code?: false)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries", %{
          "entry_date" => "2025-06-15",
          "memo" => "Finance scoped entry",
          "lines" => [
            %{"account_id" => cash.id, "debit_amount" => "100.00"},
            %{"account_id" => revenue.id, "credit_amount" => "100.00"}
          ]
        })

      response = json_response(conn, 201)
      assert response["data"]["memo"] == "Finance scoped entry"
    end

    test "rejects account-code-only lines", %{conn: conn} do
      client = api_client_fixture()
      {cash, revenue} = create_accounts(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries", %{
          "entry_date" => "2025-06-15",
          "lines" => [
            %{"account_code" => cash.code, "debit_amount" => "100.00"},
            %{"account_code" => revenue.code, "credit_amount" => "100.00"}
          ]
        })

      response = json_response(conn, 422)

      assert response["status"] == "error"
      assert inspect(response["details"]) =~ "account_id"
    end

    test "returns error when entry_date is missing", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries", %{
          "lines" => [%{"account_code" => "1000", "debit_amount" => "100.00"}]
        })

      assert %{"status" => "error"} = json_response(conn, 422)
    end

    test "returns error when lines are missing", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries", %{
          "entry_date" => "2025-06-15"
        })

      assert %{"status" => "error"} = json_response(conn, 422)
    end

    test "rejects an unknown currency with a structured validation response", %{conn: conn} do
      client = api_client_fixture()
      {cash, revenue} = create_accounts(client.tenant, code?: false)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries", %{
          "entry_date" => "2025-06-15",
          "currency" => "ZZZ",
          "lines" => [
            %{"account_id" => cash.id, "debit_amount" => "100.00"},
            %{"account_id" => revenue.id, "credit_amount" => "100.00"}
          ]
        })

      assert %{"status" => "error", "code" => "validation_error", "details" => details} =
               json_response(conn, 422)

      assert inspect(details) =~ "invalid_currency"
    end
  end

  describe "PUT /v1/journal_entries/:id" do
    test "updates a draft entry through account-id-first lines", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant)
      entry = Ash.load!(entry, :lines, tenant: client.tenant.id, authorize?: false)
      {cash, revenue} = create_accounts(client.tenant, code?: false)

      [first_line, second_line] = Enum.sort_by(entry.lines, & &1.line_number)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/journal_entries/#{entry.id}", %{
          "entry_date" => "2025-07-01",
          "memo" => "Updated through API",
          "lines" => [
            %{
              "line_ref" => first_line.source_line_id,
              "account_id" => cash.id,
              "debit_amount" => "125.00",
              "dimensions" => %{"department" => "ops"}
            },
            %{
              "line_ref" => second_line.source_line_id,
              "account_id" => revenue.id,
              "credit_amount" => "125.00"
            }
          ]
        })

      response = json_response(conn, 200)

      assert response["data"]["entry_date"] == "2025-07-01"
      assert response["data"]["memo"] == "Updated through API"
      assert response["data"]["totals"]["balanced"] == true

      assert Enum.find(response["data"]["lines"], &(&1["account_id"] == cash.id))["dimensions"] ==
               %{
                 "department" => "ops"
               }
    end

    test "rejects account-code-only replacement lines", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant)
      {cash, revenue} = create_accounts(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/journal_entries/#{entry.id}", %{
          "lines" => [
            %{"account_code" => cash.code, "debit_amount" => "100.00"},
            %{"account_code" => revenue.code, "credit_amount" => "100.00"}
          ]
        })

      response = json_response(conn, 422)

      assert response["status"] == "error"
      assert inspect(response["details"]) =~ "account_id"
    end
  end

  describe "POST /v1/journal_entries/:id/confirm" do
    @tag sandbox_isolation: "REPEATABLE READ"
    test "a finance writer cannot confirm a policy draft through the manual endpoint", %{
      conn: conn
    } do
      tenant =
        TenantsFixtures.tenant_fixture(with_default_chart: true, posting_mode: :require_approval)

      client = api_client_fixture(%{tenant: tenant, scopes: ["finance:read", "finance:write"]})
      entry = PolicyJournalFixtures.payment_draft!(tenant)
      assert %{lineage_kind: :policy_run, status: :draft} = entry

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries/#{entry.id}/confirm", %{})

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
      saved = TenantRecords.get!(tenant.id, JournalEntry, entry.id)
      assert saved.status == :draft
      assert saved.approval_status == entry.approval_status
      assert is_nil(saved.posted_at)
    end

    test "posts a manual draft through the authenticated command", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/journal_entries/#{entry.id}/confirm", %{})

      response = json_response(conn, 200)
      assert response["data"]["status"] == "posted"
      assert response["id"] == entry.id
    end
  end

  describe "DELETE /v1/journal_entries/:id" do
    test "retains an authenticated draft tombstone", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/journal_entries/#{entry.id}")

      assert %{"id" => id, "deleted" => true} = json_response(conn, 200)
      assert id == entry.id

      deleted = TenantRecords.get!(client.tenant.id, JournalEntry, entry.id)
      assert deleted.status == :deleted
      assert deleted.metadata["manual_tombstone"]["command"] == "delete_draft"
    end

    test "returns 404 for non-existent journal entry", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> delete("/v1/journal_entries/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "PATCH /v1/journal_entries/:id/memo" do
    test "updates memo on a draft entry", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> patch("/v1/journal_entries/#{entry.id}/memo", %{"memo" => "New memo"})

      response = json_response(conn, 200)
      assert response["data"]["memo"] == "New memo"
      assert response["data"]["status"] == "draft"
    end

    test "updates memo on a posted entry", %{conn: conn} do
      client = api_client_fixture()

      entry =
        journal_entry_fixture(client.tenant, %{status: :posted, posted_at: DateTime.utc_now()})

      conn =
        conn
        |> bearer_auth(client)
        |> patch("/v1/journal_entries/#{entry.id}/memo", %{"memo" => "Post-posting note"})

      response = json_response(conn, 200)
      assert response["data"]["memo"] == "Post-posting note"
      assert response["data"]["status"] == "posted"
    end

    test "clears memo when set to null", %{conn: conn} do
      client = api_client_fixture()
      entry = journal_entry_fixture(client.tenant, %{memo: "Has a memo"})

      conn =
        conn
        |> bearer_auth(client)
        |> patch("/v1/journal_entries/#{entry.id}/memo", %{"memo" => nil})

      response = json_response(conn, 200)
      assert is_nil(response["data"]["memo"])
    end

    test "returns 404 for non-existent entry", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> patch("/v1/journal_entries/#{Ecto.UUID.generate()}/memo", %{
          "memo" => "Should fail"
        })

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  # Create two accounts with unique codes for balanced journal entries
  defp create_accounts(tenant, opts \\ []) do
    uniq = System.unique_integer([:positive])
    code? = Keyword.get(opts, :code?, true)

    {:ok, cash} =
      Ash.create(
        Account,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "test-acct-cash-#{uniq}",
          name: "Cash #{uniq}",
          code: if(code?, do: "1#{uniq}"),
          type: "asset"
        },
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, revenue} =
      Ash.create(
        Account,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "test-acct-rev-#{uniq}",
          name: "Revenue #{uniq}",
          code: if(code?, do: "4#{uniq}"),
          type: "revenue"
        },
        action: :ingest,
        tenant: tenant.id,
        authorize?: false
      )

    {cash, revenue}
  end

  defp journal_entry_fixture(tenant, attrs \\ %{}) do
    {cash, revenue} = create_accounts(tenant)
    source_id = "test-journal-#{Ecto.UUID.generate()}"

    {:ok, entry} =
      Ash.create(
        JournalEntry,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_id: source_id,
            source_system: "api_fixture",
            entry_date: ~D[2025-06-15],
            status: :draft,
            memo: "Test journal entry",
            lineage_kind: :manual_workflow,
            lineage_key: "api_fixture:#{source_id}",
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                source_line_id: "api-fixture-line:#{Ecto.UUID.generate()}",
                account_id: cash.id,
                account_code: cash.code,
                debit_amount: Decimal.new("100.00")
              },
              %{
                tenant_id: tenant.id,
                line_number: 2,
                source_line_id: "api-fixture-line:#{Ecto.UUID.generate()}",
                account_id: revenue.id,
                account_code: revenue.code,
                credit_amount: Decimal.new("100.00")
              }
            ]
          },
          attrs
        ),
        action: :create,
        tenant: tenant.id,
        authorize?: false
      )

    entry
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", Ecto.UUID.generate())
  end
end

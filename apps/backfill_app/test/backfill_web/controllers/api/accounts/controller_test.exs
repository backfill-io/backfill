# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Accounts.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.Ledger
  alias Backfill.TenantsFixtures

  describe "GET /v1/accounts" do
    test "reads only page balances with fixed account and ledger query counts" do
      client = api_client_fixture(%{scopes: ["finance:read"]})
      account_count = 22
      for n <- 1..account_count, do: account_fixture(client.tenant, %{name: "Account #{n}"})

      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:backfill, :repo, :query],
          &__MODULE__.track_account_reads/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      for limit <- [1, account_count] do
        response = list_accounts(client, "limit=#{limit}")
        assert length(response["data"]) == limit
        assert response["pagination"]["total_count"] == account_count
        assert response["pagination"]["has_more"] == (limit == 1)
        assert Enum.all?(response["data"], &(&1["data"]["balance"] == "0"))

        assert_received {:accounts, count}
        assert count =~ ~r/count\(/i
        assert_received {:accounts, page}
        assert page =~ "LIMIT"
        refute_received {:accounts, _}

        assert_received {:ledger, params}
        page_ids = MapSet.new(response["data"], & &1["id"])
        assert Enum.any?(params, &(is_list(&1) and MapSet.new(&1) == page_ids))
        refute_received {:ledger, _}
      end

      assert %{
               "data" => [],
               "pagination" => %{"total_count" => ^account_count, "has_more" => false}
             } =
               list_accounts(client, "limit=1&page=#{account_count + 1}")

      refute_received {:ledger, _}
    end

    test "pages filtered accounts by type, name and optional code with stable ties" do
      client = api_client_fixture()
      attrs = %{source_system: "csv_upload", code: nil, active: false}
      first = account_fixture(client.tenant, attrs)
      second = account_fixture(client.tenant, attrs)
      coded = account_fixture(client.tenant, %{active: false, code: "1000"})

      revenue =
        account_fixture(client.tenant, %{
          type: "revenue",
          sub_type: "income",
          name: "Sales",
          active: false,
          code: "4000"
        })

      account_fixture(client.tenant)
      account_fixture(TenantsFixtures.tenant_fixture(), attrs)

      expected = Enum.sort([first.id, second.id]) ++ [coded.id]
      response = list_accounts(client, "active=false&type=asset")
      assert Enum.map(response["data"], & &1["id"]) == expected
      assert response["pagination"]["total_count"] == 3

      assert %{
               "data" => [%{"id" => id, "data" => %{"code" => nil, "is_active" => false}}],
               "pagination" => %{"total_count" => 3, "page" => 2, "has_more" => true}
             } =
               list_accounts(client, "active=false&type=asset&sort=name,code&limit=1&page=2")

      assert id == Enum.at(expected, 1)

      assert %{"data" => [%{"id" => revenue_id}]} =
               list_accounts(client, "active=false&sort=-type,name&limit=1")

      assert revenue_id == revenue.id

      assert %{"data" => [%{"id" => coded_id}]} =
               list_accounts(client, "active=false&type=asset&sort=-code&limit=1")

      assert coded_id == coded.id
    end

    test "uses book statuses and dates, leaving only unresolved balances unavailable" do
      client = api_client_fixture()
      cash = account_fixture(client.tenant, %{source_system: "csv_upload", code: nil})
      revenue = account_fixture(client.tenant, %{type: "revenue", sub_type: "income"})
      expense = account_fixture(client.tenant, %{type: "expense", sub_type: "expense"})

      for {status, amount} <- [posted: 40, pending_reversal: 10, reversed: 5, draft: 100] do
        entry(cash, revenue, amount, ~D[2025-01-31], %{status: status})
      end

      entry(expense, cash, 7, ~D[2025-01-01])
      entry(cash, revenue, 200, ~D[2025-02-01])
      entry(expense, revenue, 10, ~D[2025-02-01], %{currency: "EUR"})

      january = balances_by_id(client, "2025-01-31")
      assert january[cash.id]["code"] == nil
      assert january[cash.id]["normal_balance"] == "debit"
      assert january[revenue.id]["normal_balance"] == "credit"
      assert january[expense.id]["normal_balance"] == "debit"
      assert Decimal.eq?(january[cash.id]["balance"], 48)
      assert Decimal.eq?(january[revenue.id]["balance"], 55)
      assert Decimal.eq?(january[expense.id]["balance"], 7)

      february = balances_by_id(client, "2025-02-01")
      assert Decimal.eq?(february[cash.id]["balance"], 248)
      assert february[revenue.id]["balance"] == nil
      assert february[expense.id]["balance"] == nil
    end

    test "returns accounts list", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/accounts")

      assert %{
               "object" => "list",
               "as_of_date" => _,
               "data" => accounts,
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)

      assert is_list(accounts)
    end

    test "accepts as_of_date parameter", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/accounts?as_of_date=2025-01-01")

      assert %{
               "object" => "list",
               "as_of_date" => "2025-01-01",
               "data" => _
             } = json_response(conn, 200)
    end

    test "returns 401 without valid signature", %{conn: conn} do
      conn = get(conn, "/v1/accounts")
      assert json_response(conn, 401)
    end

    test "filters by type parameter", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/accounts?type=asset")

      assert %{
               "object" => "list",
               "data" => accounts
             } = json_response(conn, 200)

      # All returned accounts should be of asset type (or empty if COA has no assets)
      Enum.each(accounts, fn acct ->
        assert acct["data"]["account_type"] == "asset"
      end)
    end

    test "rejects invalid query filters", %{conn: conn} do
      client = api_client_fixture()

      date_conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/accounts?as_of_date=not-a-date")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(date_conn, 422)

      type_conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/accounts?type=bogus")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(type_conn, 422)

      active_conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/accounts?active=maybe")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(active_conn, 422)
    end
  end

  describe "GET /v1/accounts/:code_or_id" do
    test "returns account details with a balance for the account UUID", %{conn: conn} do
      client = api_client_fixture()
      account = account_fixture(client.tenant)
      id = account.id

      response = conn |> bearer_auth(client) |> get("/v1/accounts/#{id}") |> json_response(200)

      assert %{"id" => ^id, "object" => "account", "data" => data} = response
      assert data["account_type"] == "asset"
      assert data["is_active"] == true
      assert data["normal_balance"] == "debit"
      assert Map.has_key?(data, "balance")
    end

    test "returns 404 for non-existent code", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/accounts/9999")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end

    test "returns 404 for non-existent UUID", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/accounts/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/accounts" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/accounts", %{})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "replays the stored response for duplicate idempotency keys", %{conn: conn} do
      client = api_client_fixture()
      unique = System.unique_integer([:positive])
      code = "1990-#{unique}"

      body =
        Jason.encode!(%{
          "account_id" => "api-idem-account-#{unique}",
          "name" => "Idempotent API Account #{unique}",
          "code" => code,
          "type" => "asset",
          "sub_type" => "bank"
        })

      key = "account-create-#{unique}"

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/accounts", body)

      replay =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/accounts", body)

      assert json_response(first, 201) == json_response(replay, 201)
      assert json_response(first, 201)["data"]["account_id"] == "api-idem-account-#{unique}"
      assert get_resp_header(first, "idempotency-replayed") == ["false"]
      assert get_resp_header(replay, "idempotency-replayed") == ["true"]

      list_conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/accounts?type=asset")

      assert %{"data" => accounts} = json_response(list_conn, 200)
      assert accounts |> Enum.filter(&(get_in(&1, ["data", "code"]) == code)) |> length() == 1
    end

    test "returns 409 when an idempotency key is reused with a different body", %{conn: conn} do
      client = api_client_fixture()
      unique = System.unique_integer([:positive])
      key = "account-conflict-#{unique}"

      first_body =
        Jason.encode!(%{
          "account_id" => "api-conflict-account-#{unique}",
          "name" => "Original API Account",
          "type" => "asset"
        })

      first =
        conn
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/accounts", first_body)

      assert json_response(first, 201)["data"]["name"] == "Original API Account"

      conflict_body =
        Jason.encode!(%{
          "account_id" => "api-conflict-account-#{unique}",
          "name" => "Changed API Account",
          "type" => "asset"
        })

      conflict =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("idempotency-key", key)
        |> post("/v1/accounts", conflict_body)

      assert %{
               "status" => "error",
               "code" => "idempotency_key_conflict"
             } = json_response(conflict, 409)
    end
  end

  describe "PUT /v1/accounts/:id" do
    test "updates an account by UUID", %{conn: conn} do
      client = api_client_fixture()
      account = account_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/accounts/#{account.id}", %{
          "name" => "Updated API Account",
          "code" => "1999",
          "description" => "Updated from API",
          "active" => false
        })

      response = json_response(conn, 200)
      assert response["object"] == "account"
      assert response["id"] == account.id
      assert response["data"]["name"] == "Updated API Account"
      assert response["data"]["code"] == "1999"
      assert response["data"]["description"] == "Updated from API"
      assert response["data"]["is_active"] == false
    end

    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})
      account = account_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/accounts/#{account.id}", %{"name" => "Blocked Update"})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "returns 404 for account code identifiers", %{conn: conn} do
      client = api_client_fixture()
      _account = account_fixture(client.tenant, %{code: "1000"})

      conn =
        conn
        |> bearer_auth(client)
        |> put("/v1/accounts/1000", %{"name" => "Code Update"})

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/accounts/bulk" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/accounts/bulk", %{accounts: []})

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "creates multiple chart of accounts entries", %{conn: conn} do
      client = api_client_fixture()

      body =
        Jason.encode!(%{
          accounts: [
            %{
              account_id: "api-bulk-cash-#{System.unique_integer([:positive])}",
              name: "API Bulk Cash",
              type: "asset",
              sub_type: "bank"
            },
            %{
              account_id: "api-bulk-revenue-#{System.unique_integer([:positive])}",
              name: "API Bulk Revenue",
              type: "revenue"
            }
          ]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/accounts/bulk", body)

      assert %{
               "object" => "bulk_result",
               "data" => %{
                 "processed" => 2,
                 "succeeded" => 2,
                 "failed" => 0,
                 "results" => results
               }
             } = json_response(conn, 200)

      assert [%{"status" => "success"}, %{"status" => "success"}] = results
    end

    test "returns per-item errors for invalid accounts", %{conn: conn} do
      client = api_client_fixture()

      body =
        Jason.encode!(%{
          accounts: [
            %{name: "Valid Bulk Expense", type: "expense"},
            %{name: "Missing Type"}
          ]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/accounts/bulk", body)

      assert %{
               "object" => "bulk_result",
               "data" => %{
                 "processed" => 2,
                 "succeeded" => 1,
                 "failed" => 1,
                 "results" => [_success, error]
               }
             } = json_response(conn, 200)

      assert error["status"] == "error"
      assert error["index"] == 1
    end

    test "rejects non-array accounts payload", %{conn: conn} do
      client = api_client_fixture()
      body = Jason.encode!(%{accounts: "not-an-array"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/accounts/bulk", body)

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(conn, 422)
    end
  end

  def track_account_reads(_event, _measurements, %{query: sql} = metadata, caller) do
    if self() == caller or caller in Process.get(:"$callers", []) do
      cond do
        sql =~ ~r/^SELECT.*finance_journal_entry_lines/is ->
          send(caller, {:ledger, metadata.cast_params})

        sql =~ ~r/^SELECT.*finance_accounts/is ->
          send(caller, {:accounts, sql})

        true ->
          :ok
      end
    end
  end

  defp list_accounts(client, query) do
    build_conn()
    |> bearer_auth(client)
    |> get("/v1/accounts?" <> query)
    |> json_response(200)
  end

  defp balances_by_id(client, date) do
    response = list_accounts(client, "as_of_date=#{date}")
    Map.new(response["data"], &{&1["id"], &1["data"]})
  end

  defp entry(debit, credit, amount, date, attrs \\ %{}) do
    Ledger.create_journal_entry!(
      Map.merge(
        %{
          tenant_id: debit.tenant_id,
          entry_date: date,
          status: :posted,
          lines: [
            %{line_number: 1, account_id: debit.id, debit_amount: amount},
            %{line_number: 2, account_id: credit.id, credit_amount: amount}
          ]
        },
        attrs
      ),
      tenant: debit.tenant_id,
      authorize?: false
    )
  end

  defp account_fixture(tenant, attrs \\ %{}) do
    Ledger.create_canonical_account!(
      Map.merge(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "acct-#{System.unique_integer([:positive])}",
          name: "Test Account",
          code: "1000-#{System.unique_integer([:positive])}",
          type: "asset",
          sub_type: "bank",
          active: true
        },
        attrs
      ),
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

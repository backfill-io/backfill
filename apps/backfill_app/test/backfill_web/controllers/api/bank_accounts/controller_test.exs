# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BankAccounts.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.BankAccount

  test "finance read alone does not grant linked bank account access" do
    client = api_client_fixture(%{scopes: ["finance:read"]})

    for path <- ["/v1/bank/accounts", "/v1/bank/accounts/#{Ecto.UUID.generate()}"] do
      assert %{"code" => "forbidden"} =
               build_conn() |> bearer_auth(client) |> get(path) |> json_response(403)
    end
  end

  describe "GET /v1/bank/accounts" do
    test "returns empty list when no accounts", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/accounts")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "loads per-account pending counts with the same number of reads for one or multiple accounts",
         %{conn: conn} do
      client = api_client_fixture()
      populated = bank_account_fixture(client.tenant)
      empty = bank_account_fixture(client.tenant, %{name: "Empty Account"})
      create_pending_transaction!(populated)
      create_pending_transaction!(populated)

      counter = :counters.new(1, [])
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:backfill, :repo, :query],
          &__MODULE__.count_transaction_reads/4,
          {self(), counter}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      first_page =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/bank/accounts?sort=-name&limit=1")
        |> json_response(200)

      assert [%{"id" => id}] = first_page["data"]
      assert id == populated.id
      single_account_reads = :counters.get(counter, 1)
      assert single_account_reads > 0
      :counters.put(counter, 1, 0)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/accounts?sort=-name")

      assert %{
               "object" => "list",
               "data" => [account, empty_account],
               "pagination" => %{"total_count" => 2}
             } = json_response(conn, 200)

      assert account["data"]["bank_account_id"] =~ "test-"
      assert account["data"]["name"] == "Test Bank Account"
      assert account["data"]["institution_name"] == "Test Bank"
      assert account["id"] == populated.id
      assert account["data"]["pending_transactions"] == 2
      assert empty_account["id"] == empty.id
      assert empty_account["data"]["pending_transactions"] == 0
      assert :counters.get(counter, 1) == single_account_reads
    end

    test "filters by active status", %{conn: conn} do
      client = api_client_fixture()
      _active = bank_account_fixture(client.tenant, %{status: :active, name: "Active"})
      _inactive = bank_account_fixture(client.tenant, %{status: :inactive, name: "Inactive"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/accounts?active=true")

      assert %{"data" => accounts} = json_response(conn, 200)
      assert length(accounts) == 1
      assert hd(accounts)["data"]["name"] == "Active"

      inactive_conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/bank/accounts?active=false")

      assert %{"data" => inactive_accounts} = json_response(inactive_conn, 200)
      assert length(inactive_accounts) == 1
      assert hd(inactive_accounts)["data"]["name"] == "Inactive"
    end

    test "rejects invalid filter params", %{conn: conn} do
      client = api_client_fixture()

      active_conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/accounts?active=maybe")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(active_conn, 422)

      status_conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/bank/accounts?status=missing")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(status_conn, 422)
    end

    test "returns 401 without valid signature", %{conn: conn} do
      conn = get(conn, "/v1/bank/accounts")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/bank/accounts/:id" do
    test "returns account with transaction counts", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      create_pending_transaction!(account)

      excluded = create_pending_transaction!(account)
      Banking.exclude_bank_transaction!(excluded, %{}, tenant: client.tenant.id)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/accounts/#{account.id}")

      response = json_response(conn, 200)
      assert response["object"] == "bank_account"
      assert response["id"] == account.id
      assert response["data"]["name"] == "Test Bank Account"
      assert response["data"]["bank_account_id"] == account.source_id
      assert response["data"]["pending_transactions"] == 1
      assert response["data"]["total_transactions"] == 2
    end

    test "returns 404 for non-existent account", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/accounts/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/bank/accounts/:id/sync" do
    test "initiates sync for account", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/accounts/#{account.id}/sync")

      response = json_response(conn, 200)
      assert response["object"] == "bank_account_sync"
      assert response["id"] == account.id
      assert response["data"]["status"] == "sync_initiated"
      assert response["data"]["message"] =~ "queued"
    end

    test "returns 404 for non-existent account", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/accounts/#{Ecto.UUID.generate()}/sync")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  def count_transaction_reads(_event, _measurements, %{query: query}, {test_pid, counter}) do
    if (self() == test_pid or test_pid in Process.get(:"$callers", [])) and
         Regex.match?(~r/^\s*(?:SELECT|WITH)\b.*\bfinance_bank_transactions\b/is, query) do
      :counters.add(counter, 1, 1)
    end
  end

  defp bank_account_fixture(tenant, attrs \\ %{}) do
    {:ok, account} =
      Ash.create(
        BankAccount,
        Map.merge(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "test-#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "Test Bank Account",
            account_type: "checking",
            currency: "USD",
            status: :active
          },
          attrs
        ),
        tenant: tenant.id
      )

    account
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end

  defp create_pending_transaction!(account) do
    Banking.create_bank_transaction!(
      %{
        tenant_id: account.tenant_id,
        bank_account_id: account.id,
        source_system: "test",
        source_id: "txn-#{System.unique_integer([:positive])}",
        amount: Decimal.new("1.00"),
        currency: "USD",
        posted_at: DateTime.utc_now()
      },
      tenant: account.tenant_id
    )
  end
end

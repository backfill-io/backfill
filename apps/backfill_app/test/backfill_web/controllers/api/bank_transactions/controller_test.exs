# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BankTransactions.ControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures
  import Ash.Query

  alias Backfill.Actor
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankTransactionSuccessorService
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Resources.Finance.Account
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.Resources.Finance.Expense

  describe "GET /v1/bank/transactions" do
    test "returns empty list when no transactions", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{"page" => 1, "limit" => 50}
             } = json_response(conn, 200)
    end

    test "returns transactions list", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      _txn = bank_transaction_fixture(client.tenant, account)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions")

      assert %{
               "object" => "list",
               "data" => [txn],
               "pagination" => _
             } = json_response(conn, 200)

      assert txn["data"]["description"] == "Test Transaction"
      assert txn["data"]["amount"] == "100.00"
    end

    test "filters by bank_account_id", %{conn: conn} do
      client = api_client_fixture()
      account1 = bank_account_fixture(client.tenant, %{name: "Account 1"})
      account2 = bank_account_fixture(client.tenant, %{name: "Account 2"})
      _txn1 = bank_transaction_fixture(client.tenant, account1, %{description: "Txn 1"})
      _txn2 = bank_transaction_fixture(client.tenant, account2, %{description: "Txn 2"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions?bank_account_id=#{account1.id}")

      assert %{"data" => txns} = json_response(conn, 200)
      assert length(txns) == 1
      assert hd(txns)["data"]["description"] == "Txn 1"
    end

    test "filters by status", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      _pending = bank_transaction_fixture(client.tenant, account, %{status: "pending"})
      _posted = bank_transaction_fixture(client.tenant, account, %{status: "posted"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions?status=pending")

      assert %{"data" => txns} = json_response(conn, 200)
      assert length(txns) == 1
      assert hd(txns)["data"]["status"] == "pending"
    end

    test "rejects invalid query params", %{conn: conn} do
      client = api_client_fixture()

      status_conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions?status=missing")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(status_conn, 422)

      date_conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/bank/transactions?start_date=not-a-date")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(date_conn, 422)

      limit_conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/bank/transactions?limit=0")

      assert %{"status" => "error", "code" => "validation_error"} =
               json_response(limit_conn, 422)
    end

    test "returns 401 without valid signature", %{conn: conn} do
      conn = get(conn, "/v1/bank/transactions")
      assert json_response(conn, 401)
    end
  end

  describe "GET /v1/bank/transactions/pending" do
    test "returns only pending transactions", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      _pending = bank_transaction_fixture(client.tenant, account, %{status: "pending"})
      _posted = bank_transaction_fixture(client.tenant, account, %{status: "posted"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions/pending")

      assert %{
               "object" => "list",
               "data" => txns,
               "total_pending" => 1
             } = json_response(conn, 200)

      assert length(txns) == 1
      assert hd(txns)["data"]["status"] == "pending"
    end
  end

  describe "GET /v1/bank/transactions/:id" do
    test "returns transaction details", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions/#{txn.id}")

      assert %{"object" => "bank_transaction"} = response = json_response(conn, 200)
      assert response["id"] == txn.id
      assert response["data"]["transaction_id"] == txn.source_id
      assert response["data"]["description"] == "Test Transaction"
    end

    test "returns 404 for non-existent transaction", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/bank/transactions/:id/categorize" do
    test "categorizes transaction with type", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account)

      body = Jason.encode!(%{transaction_type: "expense", category: "Office Supplies"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/categorize", body)

      assert %{"object" => "bank_transaction"} = response = json_response(conn, 200)
      assert response["data"]["transaction_type"] == "expense"
      assert response["data"]["category"] == "Office Supplies"
    end

    test "categorizes transaction with expense account id", %{conn: conn} do
      client = api_client_fixture(%{tenant: tenant_fixture(with_default_chart: true)})
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account)
      expense_account = expense_account_fixture(client.tenant)

      body =
        Jason.encode!(%{
          transaction_type: "expense",
          expense_account_id: expense_account.id
        })

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/categorize", body)

      assert %{"object" => "bank_transaction"} = response = json_response(conn, 200)
      assert response["data"]["transaction_type"] == "expense"
      assert response["data"]["expense_account_id"] == expense_account.id
    end

    test "does not support legacy account code categorization params", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account)

      body = Jason.encode!(%{expense_account_code: "5000"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/categorize", body)

      assert %{"object" => "bank_transaction"} = response = json_response(conn, 200)
      assert is_nil(response["data"]["expense_account_id"])
    end

    test "returns 404 for non-existent transaction", %{conn: conn} do
      client = api_client_fixture()
      body = Jason.encode!(%{transaction_type: "expense"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{Ecto.UUID.generate()}/categorize", body)

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  describe "POST /v1/bank/transactions/:id/reconcile" do
    test "requires finance write scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{Ecto.UUID.generate()}/reconcile", "{}")

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'finance:write' scope"
             } = json_response(conn, 403)
    end

    test "marks a posted transaction as reconciled", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account, %{status: "posted"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/reconcile", "{}")

      assert %{"object" => "bank_transaction"} = response = json_response(conn, 200)
      assert response["data"]["status"] == "reconciled"
      assert is_binary(response["data"]["reconciled_at"])
    end

    test "returns conflict when transaction cannot be reconciled", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account, %{status: "pending"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/reconcile", "{}")

      assert %{
               "status" => "error",
               "code" => "conflict",
               "message" => message
             } = json_response(conn, 409)

      assert message =~ "can only reconcile posted bank transactions"
    end
  end

  describe "POST /v1/bank/transactions/:id/unreconcile" do
    test "returns a reconciled transaction to posted state", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)

      posted_txn = bank_transaction_fixture(client.tenant, account, %{status: "posted"})
      {:ok, txn} = Ash.update(posted_txn, %{}, action: :reconcile, tenant: client.tenant.id)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/unreconcile", "{}")

      assert %{"object" => "bank_transaction"} = response = json_response(conn, 200)
      assert response["data"]["status"] == "posted"
      assert is_nil(response["data"]["reconciled_at"])
    end

    test "preserves a transaction cleared on a completed statement", %{conn: conn} do
      %{client: client, transaction: txn, draft: draft, opts: opts} = selected_feed_transaction()
      completed = Banking.complete_bank_reconciliation!(draft, %{}, opts)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/unreconcile", "{}")

      assert %{"status" => "error", "code" => "conflict"} = json_response(conn, 409)

      assert %{status: :reconciled, reconciled_at: reconciled_at} =
               Banking.get_bank_transaction!(txn.id, opts)

      assert reconciled_at == txn.reconciled_at
      id = txn.id

      assert %{status: "completed", reconciled_transaction_ids: [^id], transaction_count: 1} =
               Banking.get_bank_reconciliation!(completed.id, opts)
    end

    test "preserves both statements when two drafts claim a transaction", %{conn: conn} do
      %{client: client, transaction: txn, draft: january, opts: opts} =
        selected_feed_transaction()

      {:ok, february} =
        CurrencyReconciliation.start_statement(
          txn.bank_account_id,
          client.tenant,
          ~D[2026-02-01],
          ~D[2026-02-28],
          txn.amount,
          opts[:actor]
        )

      # Older statements could contain overlapping selections.
      Backfill.Repo.with_tenant(client.tenant.id, fn ->
        february
        |> Ecto.Changeset.change(reconciled_transaction_ids: [txn.id], transaction_count: 1)
        |> Backfill.Repo.update!()
      end)

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/unreconcile", "{}")

      assert %{"status" => "error", "code" => "conflict"} = json_response(conn, 409)
      assert Banking.get_bank_transaction!(txn.id, opts).status == :reconciled
      id = txn.id

      for statement_id <- [january.id, february.id] do
        assert %{status: "in_progress", reconciled_transaction_ids: [^id], transaction_count: 1} =
                 Banking.get_bank_reconciliation!(statement_id, opts)
      end
    end

    test "returns conflict when transaction is not reconciled", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account, %{status: "posted"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/#{txn.id}/unreconcile", "{}")

      assert %{
               "status" => "error",
               "code" => "conflict",
               "message" => message
             } = json_response(conn, 409)

      assert message =~ "can only unreconcile reconciled bank transactions"
    end
  end

  describe "GET /v1/bank/transactions/:id/matches" do
    test "finance read scope returns a matched expense", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account, %{amount: Decimal.new("-100.00")})

      expense =
        Ash.create!(
          Expense,
          %{
            tenant_id: client.tenant.id,
            amount: Decimal.new("100.00"),
            currency: "USD",
            approval_status: :approved,
            expense_date: DateTime.to_date(txn.posted_at),
            vendor_name: "Office Supply"
          },
          tenant: client.tenant.id
        )

      response = conn |> bearer_auth(client) |> get("/v1/bank/transactions/#{txn.id}/matches")

      assert %{"data" => [match], "pagination" => %{"total_count" => 1}} =
               json_response(response, 200)

      assert match["document_type"] == "expense"
      assert match["document_id"] == expense.id
      assert match["counterparty_name"] == "Office Supply"
    end

    test "banking read scope alone cannot read match suggestions", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["banking:read"]})
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account)

      response = conn |> bearer_auth(client) |> get("/v1/bank/transactions/#{txn.id}/matches")
      error = json_response(response, 403)
      assert error["code"] == "forbidden"
      refute Map.has_key?(error, "data")
    end

    test "a finance reader cannot get suggestions for another tenant's transaction", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})
      other = tenant_fixture()
      txn = bank_transaction_fixture(other, bank_account_fixture(other))

      response = conn |> bearer_auth(client) |> get("/v1/bank/transactions/#{txn.id}/matches")
      assert %{"code" => "not_found"} = json_response(response, 404)
    end

    test "returns match suggestions as a list envelope", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account, %{status: "posted"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/bank/transactions/#{txn.id}/matches")

      assert %{
               "object" => "list",
               "data" => [],
               "pagination" => %{
                 "page" => 1,
                 "limit" => 0,
                 "total_count" => 0,
                 "has_more" => false
               }
             } = json_response(conn, 200)
    end
  end

  describe "POST /v1/bank/transactions/batch" do
    test "batch categorizes multiple transactions", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn1 = bank_transaction_fixture(client.tenant, account, %{description: "Txn 1"})
      txn2 = bank_transaction_fixture(client.tenant, account, %{description: "Txn 2"})

      body =
        Jason.encode!(%{
          transactions: [
            %{id: txn1.id, transaction_type: "expense"},
            %{id: txn2.id, transaction_type: "deposit"}
          ]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/batch", body)

      assert %{
               "object" => "batch_result",
               "data" => %{
                 "processed" => 2,
                 "succeeded" => 2,
                 "failed" => 0,
                 "results" => results
               }
             } = json_response(conn, 200)

      assert length(results) == 2
      assert Enum.all?(results, fn r -> r["status"] == "success" end)
    end

    test "batch excludes transactions", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account)

      body =
        Jason.encode!(%{
          transactions: [
            %{id: txn.id, action: "exclude", exclude_reason: "Duplicate"}
          ]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/batch", body)

      assert %{"object" => "batch_result", "data" => %{"succeeded" => 1}} =
               json_response(conn, 200)
    end

    test "handles partial failures", %{conn: conn} do
      client = api_client_fixture()
      account = bank_account_fixture(client.tenant)
      txn = bank_transaction_fixture(client.tenant, account)

      body =
        Jason.encode!(%{
          transactions: [
            %{id: txn.id, transaction_type: "expense"},
            %{id: Ecto.UUID.generate(), transaction_type: "expense"}
          ]
        })

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/batch", body)

      assert %{
               "object" => "batch_result",
               "data" => %{
                 "processed" => 2,
                 "succeeded" => 1,
                 "failed" => 1
               }
             } = json_response(conn, 200)
    end

    test "returns error for non-array transactions", %{conn: conn} do
      client = api_client_fixture()
      body = Jason.encode!(%{transactions: "not-an-array"})

      conn =
        conn
        |> bearer_auth(client)
        |> post("/v1/bank/transactions/batch", body)

      assert %{"status" => "error", "code" => "validation_error"} = json_response(conn, 422)
    end
  end

  defp selected_feed_transaction do
    client = api_client_fixture()
    account = bank_account_fixture(client.tenant)
    actor = Actor.for_api_client(client.tenant, api_client_id: client.id, scopes: client.scopes)
    opts = [tenant: client.tenant.id, actor: actor]

    txn =
      bank_transaction_fixture(client.tenant, account, %{
        status: "posted",
        posted_at: ~U[2026-01-05 12:00:00Z]
      })

    {:ok, draft} =
      CurrencyReconciliation.start_statement(
        account.id,
        client.tenant,
        ~D[2026-01-01],
        ~D[2026-01-31],
        txn.amount,
        actor
      )

    {:ok, reconciled} =
      BankTransactionSuccessorService.reconcile(txn, client.tenant,
        actor: actor,
        surface: :api,
        reconciliation: draft
      )

    %{
      client: client,
      transaction: reconciled,
      draft: Banking.get_bank_reconciliation!(draft.id, opts),
      opts: opts
    }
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

  defp bank_transaction_fixture(tenant, bank_account, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          bank_account_id: bank_account.id,
          source_system: "test",
          source_id: "txn-#{System.unique_integer([:positive])}",
          amount: Decimal.new("100.00"),
          currency: "USD",
          posted_at: DateTime.utc_now(),
          description: "Test Transaction",
          transaction_type: "other",
          status: "pending"
        },
        attrs
      )

    {:ok, txn} =
      if Map.get(attrs, :status) in [:pending, "pending"] do
        Ash.create(BankTransaction, attrs, tenant: tenant.id)
      else
        canonical =
          attrs
          |> Map.drop([:tenant_id, :bank_account_id])
          |> Map.new(fn {key, value} -> {to_string(key), value} end)

        Banking.ingest_bank_transaction(
          %{
            "tenant_id" => tenant.id,
            "bank_account_id" => bank_account.id,
            "canonical" => canonical
          },
          tenant: tenant.id,
          authorize?: false
        )
      end

    txn
  end

  defp expense_account_fixture(tenant) do
    Account
    |> filter(type == :expense)
    |> Ash.read!(tenant: tenant.id, authorize?: false)
    |> hd()
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

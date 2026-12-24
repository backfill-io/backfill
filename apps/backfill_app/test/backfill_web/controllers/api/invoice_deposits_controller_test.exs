# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.InvoiceDepositsControllerTest do
  use BackfillWeb.ConnCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.ApiClients
  alias Backfill.ApiClientsFixtures
  alias Backfill.BookkeepingAccess
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Ledger
  alias Backfill.FinancialProposals
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Permissions
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, BankAccount, BankTransaction, Invoice, Payment}
  alias Backfill.TenantsFixtures
  alias Backfill.Workers.RunPoliciesWorker

  setup tags do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    client = client!(tenant)
    accounts = accounts!(tenant)
    invoice_id = invoice!(tenant, accounts)
    invoice = read!(client, "/v1/invoices/#{invoice_id}/settlement")

    bank =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          institution_name: "Test Bank",
          name: "Checking",
          account_type: "checking",
          currency: "USD",
          gl_account_id: accounts[Map.get(tags, :deposit_slot, "bank")].id
        },
        tenant: tenant.id,
        authorize?: false
      )

    txn = deposit!(tenant, bank, %{reference_number: "Bank statement label"})
    assert read!(client, "/v1/bank/accounts/#{bank.id}")["gl_account_id"] == bank.gl_account_id
    deposit = read!(client, "/v1/bank/transactions/#{txn.id}")

    payload = %{
      "invoice_id" => invoice_id,
      "customer_id" => invoice["customer_id"],
      "bank_account_id" => bank.id,
      "deposit_to_account_id" => bank.gl_account_id,
      "amount" => "100.00",
      "currency" => "USD",
      "posted_at" => deposit["posted_at"],
      "expected_invoice_updated_at" => invoice["updated_at"]
    }

    %{client: client, tenant: tenant, accounts: accounts, payload: payload, txn: txn, bank: bank}
  end

  test "one bank mutation settles the invoice, links the deposit and replays without duplicating",
       ctx do
    key = Ecto.UUID.generate()
    invoice_id = ctx.payload["invoice_id"]
    customer_id = ctx.payload["customer_id"]
    txn_id = ctx.txn.id

    assert %{
             "id" => payment_id,
             "object" => "bank_invoice_payment",
             "data" => %{
               "invoice_id" => ^invoice_id,
               "bank_transaction_id" => ^txn_id,
               "amount" => "100.00",
               "currency" => "USD"
             }
           } = response = submit(ctx, ctx.payload, key) |> json_response(200)

    assert response == submit(ctx, ctx.payload, key) |> json_response(200)
    submit(ctx, %{ctx.payload | "amount" => "75.00"}, key) |> json_response(409)
    submit(ctx, ctx.payload) |> json_response(409)
    assert count_payments(ctx) == 1

    assert %{
             "source_system" => "bank_transaction",
             "allocations" => [%{"invoice_id" => ^invoice_id, "amount" => amount}]
           } =
             read!(ctx.client, "/v1/payments/#{payment_id}")

    assert Decimal.eq?(amount, "100.00")

    assert %{
             "status" => "posted",
             "transaction_type" => "invoice_payment",
             "customer_id" => ^customer_id
           } =
             read!(ctx.client, "/v1/bank/transactions/#{txn_id}")

    assert %{"payment_status" => "paid", "balance_due" => due, "updated_at" => updated_at} =
             read!(ctx.client, "/v1/invoices/#{invoice_id}/settlement")

    assert Decimal.eq?(due, "0")
    duplicate = deposit!(ctx.tenant, ctx.bank)

    submit(%{ctx | txn: duplicate}, %{ctx.payload | "expected_invoice_updated_at" => updated_at})
    |> json_response(409)

    assert count_payments(ctx) == 1
  end

  for first <- [:inbox, :api] do
    test "one receipt targeting two invoices is applied once with #{first} first", ctx do
      {_, _, _, actor} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
      other_id = issue!(ctx.tenant, ctx.accounts, ctx.payload["customer_id"], "approved")

      input = %{
        "invoice_id" => other_id,
        "deposit_account_id" => ctx.payload["deposit_to_account_id"],
        "amount" => "100.000",
        "currency" => "USD",
        "payment_date" => "2026-01-20",
        "reference" => "Receipt from Inbox"
      }

      assert {:ok, proposal} =
               FinancialProposals.submit(actor, :record_payment, input, idempotency_key: "inbox")

      approve = fn -> FinancialProposals.approve(actor, proposal.id, proposal.digest) end
      key = Ecto.UUID.generate()
      apply_deposit = fn status -> submit(ctx, ctx.payload, key) |> json_response(status) end

      case unquote(first) do
        :inbox ->
          assert {:ok, %{status: :complete, result: %{"document_id" => payment_id}}} = approve.()
          assert {:ok, %{status: :complete}} = approve.()

          # An edit may replace payment metadata without changing the approved receipt.
          Repo.with_tenant(ctx.tenant.id, fn ->
            assert {1, _} =
                     Repo.update_all(
                       from(p in Payment,
                         where: p.tenant_id == ^ctx.tenant.id and p.id == ^payment_id
                       ),
                       set: [metadata: %{}]
                     )
          end)

          assert apply_deposit.(409)["message"] =~ "existing receipt"
          assert read!(ctx.client, "/v1/bank/transactions/#{ctx.txn.id}")["status"] == "pending"

          assert read!(ctx.client, "/v1/invoices/#{ctx.payload["invoice_id"]}/settlement")[
                   "payment_status"
                 ] == "unpaid"

        :api ->
          assert apply_deposit.(200) == apply_deposit.(200)
          assert {:error, :duplicate_payment} = approve.()

          assert read!(ctx.client, "/v1/invoices/#{other_id}/settlement")["payment_status"] ==
                   "unpaid"
      end

      assert count_payments(ctx) == 1
    end
  end

  for first <- [:manual, :bank] do
    @tag deposit_slot: "cash"
    test "omitted deposit account matches the cash slot with #{first} first", ctx do
      other = issue!(ctx.tenant, ctx.accounts, ctx.payload["customer_id"], "approved")

      case unquote(first) do
        :manual ->
          manual_payment(ctx, other) |> json_response(201)
          submit(ctx, ctx.payload) |> json_response(409)
          assert read!(ctx.client, "/v1/bank/transactions/#{ctx.txn.id}")["status"] == "pending"

        :bank ->
          submit(ctx, ctx.payload) |> json_response(200)
          manual_payment(ctx, other) |> json_response(409)

          assert read!(ctx.client, "/v1/invoices/#{other}/settlement")["payment_status"] ==
                   "unpaid"
      end

      assert count_payments(ctx) == 1
    end
  end

  @tag deposit_slot: "cash", sandbox_isolation: "repeatable read"
  test "a posted receipt keeps its original account after the default cash slot moves", ctx do
    other = issue!(ctx.tenant, ctx.accounts, ctx.payload["customer_id"], "approved")
    manual_payment(ctx, other) |> json_response(201)

    assert [job] =
             all_enqueued(worker: RunPoliciesWorker, meta: %{document_type: "finance.payment"})

    assert :ok = RunPoliciesWorker.perform(job)

    Repo.with_tenant(ctx.tenant.id, fn ->
      accounts = from(a in Account, where: a.tenant_id == ^ctx.tenant.id)

      assert {1, _} =
               Repo.update_all(from(a in accounts, where: a.slot == "cash"), set: [slot: nil])

      assert {1, _} =
               Repo.update_all(from(a in accounts, where: a.slot == "bank"), set: [slot: "cash"])
    end)

    submit(ctx, ctx.payload) |> json_response(409)
    assert count_payments(ctx) == 1
  end

  for first <- [:proposal, :manual] do
    test "manual API and proposal payments reject the same receipt with #{first} first", ctx do
      {actor, proposal} = receipt_proposal(ctx, ctx.accounts["cash"].id)
      approve = fn -> FinancialProposals.approve(actor, proposal.id, proposal.digest) end

      case unquote(first) do
        :proposal ->
          assert {:ok, _} = approve.()

          manual_payment(ctx, ctx.payload["invoice_id"], ctx.accounts["cash"].id)
          |> json_response(409)

        :manual ->
          manual_payment(ctx, ctx.payload["invoice_id"]) |> json_response(201)
          assert {:error, :duplicate_payment} = approve.()
      end

      assert count_payments(ctx) == 1
    end
  end

  for first <- [:proposal, :bank] do
    test "equal receipts in different accounts can settle with #{first} first", ctx do
      {actor, proposal} = receipt_proposal(ctx, ctx.accounts["cash"].id)
      approve = fn -> FinancialProposals.approve(actor, proposal.id, proposal.digest) end

      case unquote(first) do
        :proposal ->
          assert {:ok, _} = approve.()
          submit(ctx, ctx.payload) |> json_response(200)

        :bank ->
          submit(ctx, ctx.payload) |> json_response(200)
          assert {:ok, _} = approve.()
      end

      assert count_payments(ctx) == 2
    end
  end

  test "distinct reviewed bank credits of equal value can settle different invoices", ctx do
    other = issue!(ctx.tenant, ctx.accounts, ctx.payload["customer_id"], "approved")
    invoice = read!(ctx.client, "/v1/invoices/#{other}/settlement")
    second = deposit!(ctx.tenant, ctx.bank, %{reference_number: "different bank receipt"})

    payload = %{
      ctx.payload
      | "invoice_id" => other,
        "expected_invoice_updated_at" => invoice["updated_at"]
    }

    submit(ctx, ctx.payload) |> json_response(200)
    submit(%{ctx | txn: second}, payload) |> json_response(200)
    assert count_payments(ctx) == 2
  end

  test "a missing payment dimension leaves the bank credit and invoice untouched", ctx do
    Ledger.create_dimension_definition!(
      %{tenant_id: ctx.tenant.id, key: "region", label: "Region", required_scopes: ["payment"]},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    assert (submit(ctx, ctx.payload) |> json_response(409))["message"] =~ "dimension"
    assert count_payments(ctx) == 0
    assert read!(ctx.client, "/v1/bank/transactions/#{ctx.txn.id}")["status"] == "pending"

    assert read!(ctx.client, "/v1/invoices/#{ctx.payload["invoice_id"]}/settlement")[
             "payment_status"
           ] == "unpaid"
  end

  test "rejects stale or mismatched fields, partial deposits and draft invoices", ctx do
    for {field, value} <- [
          {"customer_id", Ecto.UUID.generate()},
          {"bank_account_id", Ecto.UUID.generate()},
          {"deposit_to_account_id", ctx.accounts["cash"].id},
          {"amount", "50"},
          {"posted_at", "2026-01-21T00:00:00Z"},
          {"expected_invoice_updated_at", "2020-01-01T00:00:00Z"}
        ] do
      submit(ctx, Map.put(ctx.payload, field, value)) |> json_response(409)
    end

    partial = deposit!(ctx.tenant, ctx.bank, %{amount: Decimal.new("20")})
    submit(%{ctx | txn: partial}, %{ctx.payload | "amount" => "20"}) |> json_response(409)

    assigned =
      deposit!(ctx.tenant, ctx.bank, %{transaction_type: "deposit", revenue_account_code: "4000"})

    submit(%{ctx | txn: assigned}, ctx.payload) |> json_response(409)

    draft_id = invoice!(ctx.tenant, ctx.accounts, "draft")
    draft = read!(ctx.client, "/v1/invoices/#{draft_id}/settlement")

    payload = %{
      ctx.payload
      | "invoice_id" => draft_id,
        "customer_id" => draft["customer_id"],
        "expected_invoice_updated_at" => draft["updated_at"]
    }

    submit(ctx, payload) |> json_response(409)
    assert count_payments(ctx) == 0
  end

  test "a deposit dated in a closed period leaves the invoice and bank row untouched", ctx do
    close_books(ctx.tenant, ~D[2026-01-20])
    refused = submit(ctx, ctx.payload) |> json_response(422)
    assert refused["code"] == "period_closed"
    assert refused["message"] =~ "2026-01-20"
    assert count_payments(ctx) == 0
    assert read!(ctx.client, "/v1/bank/transactions/#{ctx.txn.id}")["status"] == "pending"

    settlement = read!(ctx.client, "/v1/invoices/#{ctx.payload["invoice_id"]}/settlement")
    assert settlement["payment_status"] == "unpaid"
    assert settlement["updated_at"] == ctx.payload["expected_invoice_updated_at"]

    close_books(ctx.tenant, ~D[2026-01-19])
    submit(ctx, ctx.payload) |> json_response(200)
    assert count_payments(ctx) == 1
  end

  test "a deposit applies when the company has no native connection yet", ctx do
    %{num_rows: 1} =
      Repo.with_tenant(ctx.tenant.id, fn ->
        Repo.query!("UPDATE tenant_connections SET connection_id = 'imported'")
      end)

    submit(ctx, ctx.payload) |> json_response(200)
    assert count_payments(ctx) == 1
  end

  test "a bank account linked to receivables cannot settle an invoice", ctx do
    ar = ctx.accounts["ar"].id

    %{num_rows: 1} =
      Repo.with_tenant(ctx.tenant.id, fn ->
        Repo.query!("UPDATE finance_bank_accounts SET gl_account_id = $1", [Ecto.UUID.dump!(ar)])
      end)

    submit(ctx, %{ctx.payload | "deposit_to_account_id" => ar}) |> json_response(409)
    assert count_payments(ctx) == 0
  end

  test "malformed commands and missing request identity have no effect", ctx do
    submit(ctx, ctx.payload, nil) |> json_response(400)

    for invalid <- [
          %{"amount" => 100},
          %{"amount" => "-1"},
          %{"amount" => "100.001"},
          %{"currency" => "CAD"},
          %{"memo" => "unexpected"},
          %{"invoice_id" => "invalid"}
        ] do
      submit(ctx, Map.merge(ctx.payload, invalid)) |> json_response(422)
    end

    assert count_payments(ctx) == 0
  end

  test "requires all scopes and blocks other tenants' deposits and invoices",
       ctx do
    for scopes <- [
          ~w(finance:read banking:read),
          ~w(finance:read banking:apply_payment),
          ~w(banking:read banking:apply_payment),
          ~w(finance:read banking:* banking:apply_payment),
          ~w(finance:read banking:read banking:*),
          ~w(finance:read banking:read banking:write banking:categorize receivables:write),
          ~w(finance:write banking:read),
          ~w(finance:read finance:write)
        ] do
      submit(%{ctx | client: client!(ctx.tenant, scopes)}, ctx.payload) |> json_response(403)
    end

    other = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    other_id = invoice!(other, accounts!(other))
    submit(%{ctx | client: client!(other)}, ctx.payload) |> json_response(404)
    submit(ctx, %{ctx.payload | "invoice_id" => other_id}) |> json_response(404)
    assert count_payments(ctx) == 0
  end

  test "retains the original full writer contract", ctx do
    writer = client!(ctx.tenant, ~w(finance:read banking:read finance:write))
    submit(%{ctx | client: writer}, ctx.payload) |> json_response(200)
    assert count_payments(ctx) == 1
  end

  test "revoking the payment grant blocks cached responses", ctx do
    key = Ecto.UUID.generate()
    submit(ctx, ctx.payload, key) |> json_response(200)
    {:ok, _} = ApiClients.update_api_client(ctx.client, %{scopes: ~w(finance:read banking:read)})
    submit(ctx, ctx.payload, key) |> json_response(403)
    assert count_payments(ctx) == 1
  end

  test "Ash rejects unbound, unrelated or partial invoice updates", ctx do
    actor =
      Actor.for_api_client(ctx.tenant, scopes: ctx.client.scopes, api_client_id: ctx.client.id)

    invoice = Ash.get!(Invoice, ctx.payload["invoice_id"], tenant: ctx.tenant.id, actor: actor)
    reviewed = BookkeepingAccess.bind_invoice_deposit(actor, ctx.txn, invoice)
    other = BookkeepingAccess.bind_invoice_deposit(actor, ctx.txn, %{id: Ecto.UUID.generate()})

    for {candidate, amount} <- [
          {actor, "100"},
          {other, "100"},
          {reviewed, "25"},
          {reviewed, "125"}
        ] do
      assert {:error, %Ash.Error.Forbidden{}} =
               invoice
               |> Ash.Changeset.for_update(:update_balance, %{amount_paid: amount},
                 actor: candidate
               )
               |> Ash.update(tenant: ctx.tenant.id)
    end
  end

  test "the restricted key cannot create manual payments, modify invoices or change bank data",
       ctx do
    actor =
      Actor.for_api_client(ctx.tenant, scopes: ctx.client.scopes, api_client_id: ctx.client.id)

    refute Permissions.has_permission?(actor, "finance:write")
    refute Permissions.has_permission?(actor, "ledger:write")
    refute Permissions.has_permission?(actor, "banking:write")

    for path <- [
          "/v1/payments",
          "/v1/journal_entries",
          "/v1/invoices/#{ctx.payload["invoice_id"]}/mark_paid",
          "/v1/bank/transactions/batch",
          "/v1/bank/transactions/#{ctx.txn.id}/reconcile",
          "/v1/bank/accounts/#{ctx.bank.id}/sync"
        ] do
      build_conn()
      |> put_req_header("authorization", "Bearer #{ctx.client.token}")
      |> put_req_header("idempotency-key", Ecto.UUID.generate())
      |> post(path, %{})
      |> json_response(403)
    end

    assert count_payments(ctx) == 0
  end

  defp client!(tenant, scopes \\ ~w(finance:read banking:read banking:apply_payment)) do
    ApiClientsFixtures.api_client_fixture(%{tenant: tenant, scopes: scopes})
  end

  defp read!(client, path) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> get(path)
    |> json_response(200)
    |> Map.fetch!("data")
  end

  defp submit(ctx, body, key \\ Ecto.UUID.generate()) do
    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{ctx.client.token}")
      |> put_req_header("content-type", "application/json")

    conn = if key, do: put_req_header(conn, "idempotency-key", key), else: conn
    post(conn, "/v1/bank/transactions/#{ctx.txn.id}/apply_payment", Jason.encode!(body))
  end

  defp receipt_proposal(ctx, account_id) do
    {_, _, _, actor} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    other = issue!(ctx.tenant, ctx.accounts, ctx.payload["customer_id"], "approved")

    input = %{
      "invoice_id" => other,
      "deposit_account_id" => account_id,
      "amount" => "100.000",
      "currency" => "USD",
      "payment_date" => "2026-01-20",
      "reference" => "WIRE-1"
    }

    {:ok, proposal} =
      FinancialProposals.submit(actor, :record_payment, input, idempotency_key: "receipt")

    {actor, proposal}
  end

  defp manual_payment(ctx, invoice_id, account_id \\ nil) do
    client = client!(ctx.tenant, ~w(finance:read finance:write))

    payload = %{
      "connection_id" => ConnectionDefaults.ensure_api_connection_id!(ctx.tenant),
      "customer_id" => ctx.payload["customer_id"],
      "amount" => "100",
      "currency" => "USD",
      "status" => "completed",
      "occurred_at" => "2026-01-20T02:35:00Z",
      "reference_number" => if(account_id, do: "WIRE-1", else: ctx.txn.reference_number),
      "allocations" => [%{"invoice_id" => invoice_id, "amount" => "100"}]
    }

    payload =
      if account_id, do: Map.put(payload, "deposit_to_account_id", account_id), else: payload

    build_conn()
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", Ecto.UUID.generate())
    |> post("/v1/payments", Jason.encode!(payload))
  end

  defp close_books(tenant, date) do
    %{num_rows: 1} =
      Repo.with_tenant(tenant.id, fn ->
        Repo.query!("UPDATE tenants SET books_closed_through = $1 WHERE id = $2", [
          date,
          Ecto.UUID.dump!(tenant.id)
        ])
      end)
  end

  defp count_payments(ctx) do
    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.aggregate(from(p in Payment, where: p.tenant_id == ^ctx.tenant.id), :count)
    end)
  end

  defp deposit!(tenant, bank, attrs \\ %{}) do
    Ash.create!(
      BankTransaction,
      Map.merge(
        %{
          tenant_id: tenant.id,
          bank_account_id: bank.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          amount: Decimal.new("100.00"),
          currency: "USD",
          posted_at: ~U[2026-01-20 12:00:00Z],
          description: "Invoice deposit",
          transaction_type: "other",
          status: :pending
        },
        attrs
      ),
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp accounts!(tenant) do
    Repo.with_tenant(tenant.id, fn ->
      Repo.all(from(a in Account, where: a.tenant_id == ^tenant.id))
      |> Map.new(&{&1.slot, &1})
    end)
  end

  defp invoice!(tenant, accounts, approval \\ "approved") do
    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Synthetic API settlement customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    issue!(tenant, accounts, customer.id, approval)
  end

  defp issue!(tenant, accounts, customer_id, approval) do
    connection_id = ConnectionDefaults.ensure_api_connection_id!(tenant)
    source_id = Ecto.UUID.generate()

    assert {:ok, %{document_id: invoice_id}} =
             InvoiceWorkflow.process(
               tenant,
               %{
                 "invoice_id" => source_id,
                 "source_id" => source_id,
                 "source_system" => "api",
                 "connection_id" => connection_id,
                 "customer_id" => customer_id,
                 "document_number" => source_id,
                 "status" => approval,
                 "approval_status" => approval,
                 "payment_status" => "unpaid",
                 "currency" => "USD",
                 "total_amount" => "100",
                 "balance_due" => "100",
                 "amount_paid" => "0",
                 "document_date" => "2026-01-01",
                 "effective_date" => "2026-01-01",
                 "issued_at" => "2026-01-01T00:00:00Z",
                 "due_at" => "2026-01-15T00:00:00Z",
                 "lines" => [
                   %{
                     "line_key" => "synthetic-line",
                     "line_ref" => "synthetic-line",
                     "line_type" => "product",
                     "description" => "Synthetic service",
                     "amount" => "100",
                     "quantity" => "1",
                     "unit_amount" => "100",
                     "account_id" => accounts["revenue"].id,
                     "tax_amount" => "0",
                     "taxable_amount" => "100",
                     "tax_rate" => "0",
                     "discount_amount" => "0",
                     "dimensions" => %{},
                     "metadata" => %{}
                   }
                 ]
               },
               reactor_async?: false,
               quarantine?: false
             )

    invoice_id
  end
end

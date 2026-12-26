# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BookkeepingScopeTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures

  alias Backfill.{Actor, ApiClients, Permissions}
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Resources.Finance.{Account, BankAccount, BankTransaction}

  setup do
    tenant = tenant_fixture(%{with_default_chart: true})
    chart = Ash.read!(Account, tenant: tenant.id, authorize?: false) |> Map.new(&{&1.slot, &1.id})

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Example customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    %{tenant: tenant, chart: chart, customer: customer.id}
  end

  test "restricted credentials never become general writers and require explicit read access",
       ctx do
    scopes = ~w(finance:read receivables:write journals:create banking:categorize)
    client = api_client_fixture(%{tenant: ctx.tenant, scopes: scopes})
    actor = Actor.for_api_client(ctx.tenant, scopes: scopes, api_client_id: client.id)
    refute Permissions.has_permission?(actor, "finance:write")
    refute Permissions.has_permission?(actor, "ledger:write")
    id = Ecto.UUID.generate()

    for path <- [
          "/v1/invoices/#{id}/approve",
          "/v1/invoices/#{id}/void",
          "/v1/invoices/#{id}/mark_paid",
          "/v1/invoices/#{id}/confirm",
          "/v1/payments/#{id}/confirm",
          "/v1/customers",
          "/v1/journal_entries/#{id}/confirm",
          "/v1/bank/transactions/#{id}/reconcile",
          "/v1/bank/transactions/#{id}/categorize"
        ] do
      request(client, path, %{}) |> json_response(403)
    end

    auth(client) |> delete("/v1/invoices/#{id}") |> json_response(403)

    auth(client)
    |> delete("/v1/attachments/#{id}?record_type=invoice&record_id=#{id}")
    |> json_response(403)

    for grants <- [
          ~w(finance:read),
          ~w(receivables:write),
          ~w(finance:read receivables:*),
          ~w(finance:read journals:create),
          ~w(finance:read banking:categorize)
        ] do
      limited = api_client_fixture(%{tenant: ctx.tenant, scopes: grants})
      request(limited, "/v1/invoices", invoice(ctx)) |> json_response(403)
    end
  end

  test "a restricted create keeps the invoice number distinct from the source ID", ctx do
    client = operator(ctx, "receivables:write")
    body = Map.put(invoice(ctx), "document_number", "INV-42")
    key = Ecto.UUID.generate()

    response = request(client, "/v1/invoices", body, key) |> json_response(201)
    assert %{"id" => id, "data" => %{"document_number" => "INV-42"}} = response

    assert %{"data" => %{"document_number" => "INV-42"}} =
             auth(client) |> get("/v1/invoices/#{id}/settlement") |> json_response(200)

    assert request(client, "/v1/invoices", body, key) |> json_response(201) == response

    for duplicate <- [
          Map.put(invoice(ctx), "document_number", "INV-42"),
          Map.put(invoice(ctx), "document_number", " inv-42 "),
          %{body | "document_number" => "INV-43"}
        ] do
      assert %{"code" => "conflict"} =
               request(client, "/v1/invoices", duplicate) |> json_response(409)
    end

    assert %{"data" => [%{"id" => ^id}]} =
             auth(client) |> get("/v1/invoices") |> json_response(200)
  end

  test "a restricted draft without a number uses the source ID for duplicate checks", ctx do
    client = operator(ctx, "receivables:write")
    body = invoice(ctx)
    number = body["invoice_id"]

    assert %{"data" => %{"document_number" => ^number}} =
             request(client, "/v1/invoices", body) |> json_response(201)

    duplicate = Map.put(invoice(ctx), "document_number", number)

    assert %{"code" => "conflict"} =
             request(client, "/v1/invoices", duplicate) |> json_response(409)
  end

  test "only new draft invoices, draft PDFs and reviewed posting are permitted", ctx do
    client = operator(ctx, "receivables:write")
    body = invoice(ctx)

    for attrs <- [
          %{"status" => "approved"},
          %{"payment_status" => "paid"},
          %{"customer_id" => Ecto.UUID.generate()},
          %{"payload" => %{"status" => "approved"}}
        ] do
      request(client, "/v1/invoices", Map.merge(body, attrs)) |> json_response(403)
    end

    %{"id" => id} = request(client, "/v1/invoices", body) |> json_response(201)
    path = "/v1/invoices/#{id}"

    pdf = %{
      "record_type" => "invoice",
      "record_id" => id,
      "filename" => "receipt.pdf",
      "content_type" => "application/pdf",
      "base64_content" => Base.encode64("%PDF-1.4\n%%EOF")
    }

    request(client, "/v1/attachments", %{pdf | "record_type" => "expense"}) |> json_response(403)
    request(client, "/v1/attachments", pdf) |> json_response(201)

    %{"data" => %{"updated_at" => ts}} = auth(client) |> get(path) |> json_response(200)

    assert %{"data" => %{"status" => "approved"}} =
             request(client, path <> "/post", %{"expected_updated_at" => ts})
             |> json_response(200)

    assert request(client, "/v1/invoices", Map.put(body, "memo", "replaced")).status == 409

    assert %{"data" => %{"status" => "approved"}} =
             auth(client) |> get(path) |> json_response(200)

    payment = payment(ctx, id)

    request(client, "/v1/payments", %{payment | "allocations" => []}) |> json_response(403)

    for slot <- ["expense", "ar"] do
      request(client, "/v1/payments", %{payment | "deposit_to_account_id" => ctx.chart[slot]})
      |> json_response(403)
    end

    request(client, "/v1/payments", payment) |> json_response(201)
  end

  test "a receivables key can record a payment with a required reporting dimension", ctx do
    client = operator(ctx, "receivables:write")

    %{"id" => id, "data" => %{"updated_at" => ts}} =
      request(client, "/v1/invoices", invoice(ctx)) |> json_response(201)

    request(client, "/v1/invoices/#{id}/post", %{"expected_updated_at" => ts})
    |> json_response(200)

    opts = [tenant: ctx.tenant.id, authorize?: false]

    region =
      Ledger.create_dimension_definition!(
        %{
          tenant_id: ctx.tenant.id,
          key: "region",
          label: "Region",
          type: :enum,
          config: %{"use_value_set" => true},
          required_scopes: ["payment"]
        },
        opts
      )

    Ledger.create_dimension_value!(
      %{
        tenant_id: ctx.tenant.id,
        dimension_definition_id: region.id,
        value: "west",
        label: "West"
      },
      opts
    )

    payment = payment(ctx, id)
    invalid = Map.put(payment, "dimensions", %{"region" => "unknown"})

    for body <- [payment, invalid] do
      assert %{"code" => "validation_error"} =
               request(client, "/v1/payments", body) |> json_response(422)
    end

    valid = Map.put(payment, "dimensions", %{"region" => "west"})
    [allocation] = payment["allocations"]
    nested = Map.put(allocation, "dimensions", valid["dimensions"])
    request(client, "/v1/payments", %{valid | "allocations" => [nested]}) |> json_response(403)
    request(client, "/v1/payments", Map.put(valid, "metadata", %{})) |> json_response(403)
    assert Finance.list_canonical_payments!(opts) == []
    assert Finance.get_canonical_invoice!(id, opts).payment_status == :unpaid

    %{"id" => payment_id} = request(client, "/v1/payments", valid) |> json_response(201)

    assert %{"data" => %{"dimensions" => %{"region" => "west"}}} =
             auth(client) |> get("/v1/payments/#{payment_id}") |> json_response(200)

    assert Finance.get_canonical_invoice!(id, opts).payment_status == :paid
  end

  test "journal creation does not allow period overrides, reversal targets, or replay after revocation",
       ctx do
    client = operator(ctx, "journals:create")

    body = %{
      "entry_date" => "2026-01-01",
      "currency" => "USD",
      "memo" => "Manual test",
      "status" => "posted",
      "lines" => [
        %{"account_id" => ctx.chart["expense"], "debit_amount" => "25.00"},
        %{"account_id" => ctx.chart["cash"], "credit_amount" => "25.00"}
      ]
    }

    for attrs <- [
          %{"period_unlock_password" => "bad"},
          %{"reverses_entry_id" => Ecto.UUID.generate()},
          %{"source_system" => "manual"}
        ] do
      request(client, "/v1/journal_entries", Map.merge(body, attrs)) |> json_response(403)
    end

    key = Ecto.UUID.generate()

    assert %{"data" => %{"status" => "posted"}} =
             request(client, "/v1/journal_entries", body, key) |> json_response(201)

    {:ok, _} = ApiClients.update_api_client(client, %{scopes: ["finance:read"]})
    request(client, "/v1/journal_entries", body, key) |> json_response(403)
  end

  test "batch can categorize only unclassified pending withdrawals", ctx do
    client = operator(ctx, "banking:categorize")

    bank =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: ctx.tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Checking",
          institution_name: "Bank",
          account_type: "checking",
          currency: "USD",
          status: :active
        },
        tenant: ctx.tenant.id
      )

    txn = fn amount ->
      Ash.create!(
        BankTransaction,
        %{
          tenant_id: ctx.tenant.id,
          bank_account_id: bank.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          amount: Decimal.new(amount),
          currency: "USD",
          posted_at: ~U[2026-01-02 12:00:00Z],
          description: "Test",
          transaction_type: "other",
          status: "pending"
        },
        tenant: ctx.tenant.id
      )
    end

    path = "/v1/bank/transactions/batch"

    row = %{
      "action" => "categorize",
      "id" => txn.("-25").id,
      "transaction_type" => "expense",
      "expense_account_id" => ctx.chart["expense"]
    }

    auth(client) |> get("/v1/bank/accounts") |> json_response(403)
    request(client, "/v1/bank/accounts/#{bank.id}/sync", %{}) |> json_response(403)

    for scopes <- [
          ~w(banking:categorize),
          ~w(finance:read banking:read banking:write),
          ~w(finance:read banking:*)
        ] do
      limited = api_client_fixture(%{tenant: ctx.tenant, scopes: scopes})
      request(limited, path, %{"transactions" => [row]}) |> json_response(403)
    end

    for invalid <- [
          %{row | "action" => "exclude"},
          %{row | "expense_account_id" => ctx.chart["cash"]},
          Map.put(row, "transfer_account_id", ctx.chart["cash"])
        ] do
      request(client, path, %{"transactions" => [row, invalid]}) |> json_response(403)
    end

    deposit = %{row | "id" => txn.("50").id}

    assert %{"data" => %{"succeeded" => 1, "failed" => 1}} =
             request(client, path, %{"transactions" => [row, deposit]}) |> json_response(200)

    assert %{"data" => %{"succeeded" => 0, "failed" => 1}} =
             request(client, path, %{"transactions" => [row]}) |> json_response(200)
  end

  defp invoice(ctx) do
    %{
      "invoice_id" => Ecto.UUID.generate(),
      "customer_id" => ctx.customer,
      "status" => "draft",
      "document_date" => "2026-01-01",
      "issued_at" => "2026-01-01T12:00:00Z",
      "currency" => "USD",
      "total_amount" => "100.00",
      "lines" => [
        %{
          "line_ref" => "test",
          "description" => "Sales",
          "line_type" => "service",
          "amount" => "100.00",
          "account_id" => ctx.chart["revenue"]
        }
      ]
    }
  end

  defp payment(ctx, id) do
    %{
      "status" => "completed",
      "amount" => "100.00",
      "currency" => "USD",
      "customer_id" => ctx.customer,
      "deposit_to_account_id" => ctx.chart["cash"],
      "occurred_at" => "2026-01-20T12:00:00Z",
      "allocations" => [
        %{"invoice_id" => id, "amount" => "100", "allocated_at" => "2026-01-20T12:00:00Z"}
      ]
    }
  end

  defp operator(ctx, scope),
    do: api_client_fixture(%{tenant: ctx.tenant, scopes: ["finance:read", scope]})

  defp auth(client) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end

  defp request(client, path, body, key \\ Ecto.UUID.generate()) do
    auth(client) |> put_req_header("idempotency-key", key) |> post(path, body)
  end
end

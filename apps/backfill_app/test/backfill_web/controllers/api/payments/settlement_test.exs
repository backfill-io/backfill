# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Payments.SettlementTest do
  use BackfillWeb.ConnCase, async: false

  import Ecto.Query

  alias Backfill.ApiClients.IdempotencyRecord
  alias Backfill.ApiClientsFixtures
  alias Backfill.Domains.{Finance, Platform}
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, DocumentEdge}
  alias Backfill.Resources.Finance.{Account, Invoice, Payment}
  alias Backfill.Tenants
  alias Backfill.TenantsFixtures

  setup %{conn: conn} do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    client =
      ApiClientsFixtures.api_client_fixture(%{
        tenant: tenant,
        scopes: ["finance:read", "finance:write"]
      })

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

    connection =
      Platform.create_connection!(
        %{
          connector: "test",
          connection_id: Ecto.UUID.generate(),
          label: "Synthetic API settlement",
          enabled: true,
          config: %{}
        },
        tenant: tenant.id,
        authorize?: false
      )

    accounts =
      Repo.with_tenant(tenant.id, fn ->
        Repo.all(from(account in Account, where: account.tenant_id == ^tenant.id))
        |> Map.new(&{&1.slot, &1})
      end)

    source_id = Ecto.UUID.generate()

    assert {:ok, %{document_id: invoice_id}} =
             InvoiceWorkflow.process(
               tenant,
               %{
                 "invoice_id" => source_id,
                 "source_id" => source_id,
                 "source_system" => "api",
                 "connection_id" => connection.id,
                 "customer_id" => customer.id,
                 "document_number" => source_id,
                 "status" => "approved",
                 "approval_status" => "approved",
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

    payload = %{
      "connection_id" => connection.id,
      "amount" => "100",
      "currency" => "USD",
      "status" => "completed",
      "customer_id" => customer.id,
      "deposit_to_account_id" => accounts["cash"].id,
      "occurred_at" => "2026-01-20T00:00:00Z",
      "allocations" => [
        %{
          "invoice_id" => invoice_id,
          "amount" => "100",
          "allocated_at" => "2026-01-20T00:00:00Z"
        }
      ]
    }

    {:ok, conn: conn, client: client, tenant: tenant, payload: payload, invoice_id: invoice_id}
  end

  test "a payment on the closing date cannot settle an invoice", ctx do
    close_books(ctx)

    response = create_payment(ctx, ctx.payload, Ecto.UUID.generate())
    assert %{"code" => "period_closed"} = json_response(response, 422)
    assert_invoice_balance(ctx, "0", "100", :unpaid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      refute Repo.exists?(from(p in Payment, where: p.tenant_id == ^ctx.tenant.id))
      refute Repo.exists?(from(e in DocumentEdge, where: e.tenant_id == ^ctx.tenant.id))
    end)
  end

  test "a payment on the first open day can settle an older invoice", ctx do
    close_books(ctx, ~D[2026-01-19])

    response = create_payment(ctx, ctx.payload, Ecto.UUID.generate())
    assert %{"data" => %{"status" => "completed"}} = json_response(response, 201)
    assert_invoice_balance(ctx, "100", "0", :paid)
  end

  test "a pending payment cannot be confirmed after its period closes", ctx do
    created = create_payment(ctx, Map.put(ctx.payload, "status", "pending"), Ecto.UUID.generate())
    %{"id" => id} = json_response(created, 201)
    close_books(ctx)

    response = confirm_payment(ctx, id, Ecto.UUID.generate())
    assert %{"code" => "period_closed"} = json_response(response, 422)
    assert_invoice_balance(ctx, "0", "100", :unpaid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      assert Repo.get!(Payment, id).status == :pending
      refute Repo.exists?(from(e in DocumentEdge, where: e.tenant_id == ^ctx.tenant.id))
    end)
  end

  test "completed REST payment applies the invoice exactly once after response loss", ctx do
    key = Ecto.UUID.generate()
    first = create_payment(ctx, ctx.payload, key)
    response = json_response(first, 201)
    assert response["data"]["status"] == "completed"
    assert_invoice_balance(ctx, "100", "0", :paid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      assert [%{"invoice_id" => invoice_id}] =
               Repo.one!(
                 from(v in CanonicalVersion,
                   where: v.document_id == ^response["id"] and v.latest == true
                 )
               ).payload["allocations"]

      assert invoice_id == ctx.invoice_id

      assert Repo.aggregate(
               from(edge in DocumentEdge, where: edge.tenant_id == ^ctx.tenant.id),
               :count
             ) == 1

      Repo.delete_all(
        from(record in IdempotencyRecord, where: record.tenant_id == ^ctx.tenant.id)
      )
    end)

    close_books(ctx)
    retry = create_payment(ctx, ctx.payload, key)
    assert json_response(retry, 201) == response
    assert_invoice_balance(ctx, "100", "0", :paid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      assert Repo.aggregate(
               from(edge in DocumentEdge, where: edge.tenant_id == ^ctx.tenant.id),
               :count
             ) == 1

      assert Repo.aggregate(
               from(payment in Payment, where: payment.tenant_id == ^ctx.tenant.id),
               :count
             ) == 1
    end)
  end

  test "pending payment applies its allocation only when confirmed, including retries", ctx do
    created = create_payment(ctx, Map.put(ctx.payload, "status", "pending"), Ecto.UUID.generate())
    response = json_response(created, 201)
    assert_invoice_balance(ctx, "0", "100", :unpaid)
    key = Ecto.UUID.generate()

    confirmed = json_response(confirm_payment(ctx, response["id"], key), 200)
    assert confirmed["data"]["status"] == "completed"
    assert_invoice_balance(ctx, "100", "0", :paid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.delete_all(
        from(record in IdempotencyRecord, where: record.tenant_id == ^ctx.tenant.id)
      )
    end)

    close_books(ctx)
    assert json_response(confirm_payment(ctx, response["id"], key), 200) == confirmed
    assert_invoice_balance(ctx, "100", "0", :paid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      assert Repo.aggregate(
               from(edge in DocumentEdge, where: edge.tenant_id == ^ctx.tenant.id),
               :count
             ) == 1
    end)
  end

  test "allocation currency mismatch returns 422 and rolls back payment and invoice effects",
       ctx do
    [allocation] = ctx.payload["allocations"]

    payload =
      Map.put(ctx.payload, "allocations", [Map.put(allocation, "document_currency", "EUR")])

    response = create_payment(ctx, payload, Ecto.UUID.generate())
    assert %{"code" => "validation_error"} = json_response(response, 422)
    assert response.resp_body =~ "currencies must match"
    assert_invoice_balance(ctx, "0", "100", :unpaid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      assert Repo.aggregate(
               from(payment in Payment, where: payment.tenant_id == ^ctx.tenant.id),
               :count
             ) == 0

      assert Repo.aggregate(
               from(edge in DocumentEdge, where: edge.tenant_id == ^ctx.tenant.id),
               :count
             ) == 0
    end)
  end

  test "caller valuation snapshots return a clear 422 without applying the invoice", ctx do
    [allocation] = ctx.payload["allocations"]

    payload =
      Map.put(ctx.payload, "allocations", [
        Map.put(allocation, "original_functional_carrying_amount", "100")
      ])

    response = create_payment(ctx, payload, Ecto.UUID.generate())
    assert %{"code" => "validation_error"} = json_response(response, 422)
    assert response.resp_body =~ "without valuation snapshots"
    assert_invoice_balance(ctx, "0", "100", :unpaid)

    Repo.with_tenant(ctx.tenant.id, fn ->
      assert Repo.aggregate(
               from(payment in Payment, where: payment.tenant_id == ^ctx.tenant.id),
               :count
             ) == 0

      assert Repo.aggregate(
               from(edge in DocumentEdge, where: edge.tenant_id == ^ctx.tenant.id),
               :count
             ) == 0
    end)
  end

  defp close_books(ctx, date \\ ~D[2026-01-20]) do
    assert {:ok, _} = Tenants.set_closing_date(ctx.tenant, %{books_closed_through: date})
  end

  defp confirm_payment(ctx, id, key) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{ctx.client.token}")
    |> put_req_header("idempotency-key", key)
    |> post("/v1/payments/#{id}/confirm")
  end

  defp create_payment(ctx, payload, key) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{ctx.client.token}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", key)
    |> post("/v1/payments", Jason.encode!(payload))
  end

  defp assert_invoice_balance(ctx, paid, due, status) do
    Repo.with_tenant(ctx.tenant.id, fn ->
      invoice = Repo.get!(Invoice, ctx.invoice_id)
      assert Decimal.eq?(invoice.amount_paid, paid)
      assert Decimal.eq?(invoice.balance_due, due)
      assert invoice.payment_status == status
    end)
  end
end

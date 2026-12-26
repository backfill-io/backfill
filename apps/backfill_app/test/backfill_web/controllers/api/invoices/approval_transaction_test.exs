# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Invoices.ApprovalTransactionTest do
  use ExUnit.Case, async: false

  import Backfill.ApiClientsFixtures
  import Backfill.Test.LockContention, only: [blocked_task: 1]
  import Ecto.Query, only: [from: 2]
  import Phoenix.ConnTest
  import Plug.Conn

  alias Backfill.{DataCase, Repo, TenantsFixtures}
  alias Backfill.Domains.{Finance, Ledger}
  alias Ecto.Adapters.SQL.Sandbox

  @endpoint BackfillWeb.OpenAPIContract

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> TenantsFixtures.delete_committed_tenant!(tenant.id) end)
    end)

    writer = api_client_fixture(%{tenant: tenant})

    %{"id" => id} =
      request(writer)
      |> post("/v1/invoices", %{
        "invoice_id" => Ecto.UUID.generate(),
        "status" => "draft",
        "currency" => "USD",
        "total_amount" => "100.00",
        "document_date" => "2026-07-23",
        "issued_at" => "2026-07-23T12:00:00Z",
        "lines" => [%{"line_ref" => "1", "description" => "Service", "amount" => "100.00"}]
      })
      |> json_response(201)

    %{tenant: tenant, writer: writer, path: "/v1/invoices/" <> id}
  end

  test "reviewed approval commits its canonical links under the restricted database role", ctx do
    approver =
      api_client_fixture(%{
        tenant: ctx.tenant,
        profile: "operator",
        scopes: ~w(finance:read receivables:approve)
      })

    request(ctx.writer) |> post(ctx.path <> "/submit", %{}) |> json_response(200)

    DataCase.with_rls_role(fn ->
      refute Repo.in_transaction?()
      %{"approval_revision" => revision} = read(approver, ctx.path)

      # The deferred link constraints must still see this tenant at COMMIT.
      request(approver)
      |> post(ctx.path <> "/approve", %{"expected_revision" => revision})
      |> json_response(200)

      assert read(approver, ctx.path)["status"] == "approved"
    end)
  end

  test "concurrent restricted drafts with different source IDs cannot claim one number", ctx do
    opts = [tenant: ctx.tenant.id, authorize?: false]
    [account] = Ledger.get_account_by_slot!("revenue", opts)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: ctx.tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Example customer",
            "currency" => "USD"
          }
        },
        opts
      )

    client = api_client_fixture(%{tenant: ctx.tenant, scopes: ~w(finance:read receivables:write)})

    create = fn ->
      request(client)
      |> post("/v1/invoices", %{
        "invoice_id" => Ecto.UUID.generate(),
        "document_number" => "INV-42",
        "customer_id" => customer.id,
        "status" => "draft",
        "currency" => "USD",
        "total_amount" => "100.00",
        "document_date" => "2026-01-01",
        "issued_at" => "2026-01-01T12:00:00Z",
        "lines" => [
          %{
            "line_ref" => "1",
            "description" => "Service",
            "amount" => "100.00",
            "account_id" => account.id
          }
        ]
      })
    end

    # Both requests must reach the same number lock before either can commit.
    tasks =
      Repo.with_tenant(ctx.tenant.id, fn ->
        :ok = Repo.advisory_xact_lock(ctx.tenant.id, "invoice-import:inv-42")
        [blocked_task(create), blocked_task(create)]
      end)

    [created, rejected] = tasks |> Task.await_many(10_000) |> Enum.sort_by(& &1.status)
    assert %{"data" => %{"document_number" => "INV-42"}} = json_response(created, 201)
    assert %{"code" => "conflict"} = json_response(rejected, 409)
  end

  test "a direct post waits for the committed policy and cannot bypass separate approval", ctx do
    poster =
      api_client_fixture(%{
        tenant: ctx.tenant,
        profile: "operator",
        scopes: ~w(finance:read receivables:write)
      })

    body = %{"expected_updated_at" => read(poster, ctx.path)["updated_at"]}

    response =
      during_change(ctx.tenant, %{approval_settings: %{"invoice" => true}}, fn ->
        request(poster) |> post(ctx.path <> "/post", body)
      end)

    assert %{"code" => "conflict"} = json_response(response, 409)
    assert read(poster, ctx.path)["status"] == "draft"
  end

  test "a direct post waits for a period close before submitting the draft", ctx do
    body = %{"expected_updated_at" => read(ctx.writer, ctx.path)["updated_at"]}

    response =
      during_change(ctx.tenant, %{books_closed_through: ~D[2026-07-23]}, fn ->
        request(ctx.writer) |> post(ctx.path <> "/post", body)
      end)

    assert %{"code" => "period_closed"} = json_response(response, 422)
    assert read(ctx.writer, ctx.path)["status"] == "draft"
  end

  test "an independent approval waits for a period close before approving", ctx do
    request(ctx.writer) |> post(ctx.path <> "/submit", %{}) |> json_response(200)

    response =
      during_change(ctx.tenant, %{books_closed_through: ~D[2026-07-23]}, fn ->
        request(ctx.writer) |> post(ctx.path <> "/approve", %{})
      end)

    assert %{"code" => "period_closed"} = json_response(response, 422)
    assert read(ctx.writer, ctx.path)["status"] == "pending_approval"
  end

  defp during_change(tenant, attrs, operation) do
    task =
      Repo.with_tenant(tenant.id, fn ->
        query = from(t in Backfill.Resources.Tenant, where: t.id == ^tenant.id)
        {1, nil} = Repo.update_all(query, set: Map.to_list(attrs))
        blocked_task(operation)
      end)

    Task.await(task, 10_000)
  end

  defp read(client, path),
    do: request(client) |> get(path) |> json_response(200) |> Map.fetch!("data")

  defp request(client) do
    build_conn()
    |> Map.put(:host, "api.localhost")
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", Ecto.UUID.generate())
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Invoices.ApprovalTransactionTest do
  use ExUnit.Case, async: false

  import Backfill.ApiClientsFixtures
  import Phoenix.ConnTest
  import Plug.Conn

  alias Backfill.{DataCase, Repo, TenantsFixtures}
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

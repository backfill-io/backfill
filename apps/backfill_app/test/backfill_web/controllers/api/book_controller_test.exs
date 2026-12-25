# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BookControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures

  test "returns only the authenticated company's public book fields", %{conn: conn} do
    tenant =
      tenant_fixture(%{
        functional_currency: "CAD",
        approval_settings: %{"invoice" => true, "expense" => true}
      })

    client = api_client_fixture(%{tenant: tenant, scopes: ["finance:read"]})
    other = tenant_fixture()

    book =
      conn
      |> put_req_header("authorization", "Bearer #{client.token}")
      |> get(~p"/v1/book", %{"tenant_id" => other.id})
      |> json_response(200)

    assert book == %{
             "object" => "book",
             "id" => tenant.id,
             "data" => %{
               "name" => tenant.name,
               "functional_currency" => "CAD",
               "invoice_approval_required" => true,
               "scopes" => ["finance:read"],
               "capabilities" => [
                 "invoice_post",
                 "invoice_settlement",
                 "apply_invoice_deposit",
                 "invoice_approve",
                 "batch_files_optional",
                 "invoice_line_items"
               ]
             }
           }
  end

  test "requires finance read even when the client can generate reports", %{conn: conn} do
    client = api_client_fixture(%{scopes: ["reports:read"]})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{client.token}")
      |> get(~p"/v1/book")

    assert %{"code" => "forbidden"} = json_response(conn, 403)
  end

  test "requires a bearer token", %{conn: conn} do
    assert %{"code" => "unauthorized"} = conn |> get(~p"/v1/book") |> json_response(401)
  end
end

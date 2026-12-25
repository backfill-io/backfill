# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.AccessControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures
  alias Backfill.{ApiClients, Repo}
  alias Backfill.ApiClients.{ApiClient, Profile}

  test "access discloses only capabilities and authorized settings" do
    tenant = tenant_fixture(%{name: "Sensitive company"})

    client =
      api_client_fixture(%{
        tenant: tenant,
        name: "Private key",
        profile: "private_agent",
        scopes: ["reports:summary", "finance:activity", "proposals:write"]
      })

    response = get(auth(client), "/v1/access")
    assert get_resp_header(response, "cache-control") == ["no-store"]
    body = json_response(response, 200)

    assert body == %{
             "object" => "access",
             "schema_version" => 1,
             "profile" => "private_agent",
             "functional_currency" => tenant.functional_currency,
             "invoice_approval_required" =>
               Backfill.ApprovalSettings.requires_approval?(tenant, "invoice"),
             "capabilities" => %{
               "summary_reports" => true,
               "activity" => true,
               "submit_proposals" => true,
               "finance_read" => false,
               "report_read" => false
             }
           }

    for path <-
          ~w(/v1/book /v1/customers /v1/accounts /v1/invoices /v1/bank/transactions /v1/reports/cash_flow /v1/datasets) do
      assert json_response(get(auth(client), path), 403)["code"] == "forbidden"
    end

    only =
      api_client_fixture(%{tenant: tenant, profile: "submission", scopes: ["proposals:write"]})

    access = json_response(get(auth(only), "/v1/access"), 200)
    assert access["capabilities"]["submit_proposals"]
    refute Map.has_key?(access, "functional_currency")
    refute Map.has_key?(access, "invoice_approval_required")
    assert json_response(get(auth(only), "/v1/summary/reports/trial_balance"), 403)
    assert json_response(get(auth(only), "/v1/proposals/" <> Ecto.UUID.generate()), 404)
  end

  test "new endpoints stay outside a private key's explicit route inventory" do
    allowed =
      Phoenix.Router.routes(BackfillWeb.Router)
      |> Enum.filter(fn
        %{path: "/v1/" <> _} = route ->
          path = Regex.replace(~r/:[a-z_]+/, route.path, Ecto.UUID.generate())
          conn = build_conn(route.verb, path) |> bypass_through() |> BackfillWeb.Router.call([])
          Profile.allows?("private_agent", conn.private[:api_surface])

        _ ->
          false
      end)
      |> Enum.map(&{&1.verb, &1.path})
      |> Enum.sort()

    assert allowed ==
             Enum.sort([
               {:get, "/v1/access"},
               {:get, "/v1/proposals/:id"},
               {:post, "/v1/proposals"},
               {:get, "/v1/summary/reports/trial_balance"},
               {:get, "/v1/summary/reports/balance_sheet"},
               {:get, "/v1/summary/reports/income_statement"},
               {:get, "/v1/summary/reports/cash_flow"},
               {:get, "/v1/summary/activity/invoices"},
               {:get, "/v1/summary/activity/payments"},
               {:get, "/v1/summary/activity/bank"},
               {:get, "/v1/summary/activity/journals"}
             ])
  end

  test "stale administrator forms cannot restore grants or change the credential purpose" do
    client =
      api_client_fixture(%{
        profile: "private_agent",
        scopes: ~w(reports:summary finance:activity proposals:write)
      })

    assert {:ok, _} = ApiClients.update_api_client(client, %{scopes: ["reports:summary"]})
    assert {:error, _} = ApiClients.update_api_client(client, %{scopes: client.scopes})
    assert {:error, _} = ApiClients.update_api_client(client, %{profile: "legacy", scopes: ["*"]})
    assert {:ok, renamed} = ApiClients.update_api_client(client, %{name: "Narrower"})
    assert renamed.scopes == ["reports:summary"]

    assert get_in(json_response(get(auth(client), "/v1/access"), 200), [
             "capabilities",
             "activity"
           ]) == false

    assert {:ok, _} = ApiClients.revoke_api_client(renamed)
    assert json_response(get(auth(client), "/v1/access"), 401)
  end

  test "issuance and authentication both reject incompatible combinations" do
    tenant = tenant_fixture()

    for {profile, scopes} <- [
          {"private_agent", ~w(reports:summary finance:read)},
          {"private_agent", ~w(reports:summary *)},
          {"private_agent", ~w(reports:summary reports:read)},
          {"private_agent", ~w(reports:summary bogus)},
          {"operator", ~w(finance:read banking:apply_payment)},
          {"operator", ~w(finance:read finance:write)},
          {"detailed_agent", ~w(finance:read journals:create)},
          {"submission", ~w(proposals:write finance:read)},
          {"legacy", ~w(finance:activity)},
          {"unknown", ~w(finance:read)}
        ] do
      token = ApiClients.generate_token()

      attrs =
        Map.merge(token, %{profile: profile, tenant_id: tenant.id, name: "Test", scopes: scopes})

      assert {:error, _} = ApiClients.create_api_client(attrs)
    end

    client =
      api_client_fixture(%{tenant: tenant, profile: "private_agent", scopes: ["reports:summary"]})

    Repo.with_tenant(tenant.id, fn ->
      Repo.update!(Ecto.Changeset.change(Repo.get!(ApiClient, client.id), scopes: ["*"]))
    end)

    assert json_response(get(auth(client), "/v1/access"), 401)
    assert json_response(get(auth(client), "/v1/invoices"), 401)
  end

  defp auth(client), do: put_req_header(build_conn(), "authorization", "Bearer " <> client.token)
end

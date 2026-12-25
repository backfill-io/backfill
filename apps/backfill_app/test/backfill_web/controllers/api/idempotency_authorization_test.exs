# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.IdempotencyAuthorizationTest do
  use BackfillWeb.ConnCase, async: false

  alias Backfill.ApiClients
  alias Backfill.ApiClientsFixtures
  alias BackfillWeb.Api
  alias BackfillWeb.Router

  @finance_controllers [
    Api.Accounts.Controller,
    Api.BankTransactions.Controller,
    Api.BankTransfers.Controller,
    Api.BillPayments.Controller,
    Api.CreditMemos.Controller,
    Api.Customers.Controller,
    Api.Deposits.Controller,
    Api.Expenses.Controller,
    Api.Invoices.Controller,
    Api.Items.Controller,
    Api.Payments.Controller,
    Api.PurchaseOrders.Controller,
    Api.Quotes.Controller,
    Api.RecurringTemplates.Controller,
    Api.RefundReceipts.Controller,
    Api.SalesOrders.Controller,
    Api.SalesReceipts.Controller,
    Api.VendorBills.Controller,
    Api.VendorCredits.Controller,
    Api.Vendors.Controller
  ]

  @write_routes Phoenix.Router.routes(Router)
                |> Enum.filter(
                  &(&1.verb in [:post, :put, :patch, :delete] and
                      String.starts_with?(&1.path, "/v1/"))
                )

  for route <- @write_routes do
    @route route
    test "current authorization precedes replay for #{route.verb} #{route.path}" do
      assert_route_authorization(@route)
    end
  end

  test "bank-transfer attachment replay requires its banking scope" do
    route = Enum.find(@write_routes, &(&1.path == "/v1/attachments" and &1.verb == :post))
    assert_route_authorization(route, "bank_transfer")
  end

  test "an unparsed body is rejected before claiming the key" do
    for {path, scopes} <- [
          {"/v1/invoices/#{Ecto.UUID.generate()}/post", ["finance:write"]},
          {"/v1/proposals", ["proposals:write"]}
        ] do
      client = ApiClientsFixtures.api_client_fixture(%{scopes: scopes})
      key = Ecto.UUID.generate()

      rejected =
        build_conn()
        |> put_req_header("authorization", "Bearer #{client.token}")
        |> put_req_header("content-type", "text/plain")
        |> put_req_header("idempotency-key", key)
        |> post(path, "{}")

      assert json_response(rejected, 400)["code"] == "invalid_request_body"
      assert get_resp_header(rejected, "idempotency-replayed") == []

      corrected = request(client, :post, path, key, "{}")
      assert get_resp_header(corrected, "idempotency-replayed") == ["false"]
      assert corrected.status == 422
    end
  end

  test "scope restoration preserves a real response without reexecuting and revocation still denies" do
    client = ApiClientsFixtures.api_client_fixture(%{scopes: ["connectors:write"]})
    key = "webhook-#{Ecto.UUID.generate()}"
    path = "/v1/webhook_endpoints"

    body =
      Jason.encode!(%{
        "url" => "https://example.com/synthetic",
        "event_types" => ["journal_entry.posted"]
      })

    original = request(client, :post, path, key, body)
    original_body = json_response(original, 201)
    assert original_body["data"]["secret"] =~ "whsec_"

    assert {:ok, restricted} = ApiClients.update_api_client(client, %{scopes: ["reports:read"]})
    assert json_response(request(client, :post, path, key, body), 403)["code"] == "forbidden"

    assert json_response(request(client, :post, path, "new-#{key}", body), 403)["code"] ==
             "forbidden"

    assert {:ok, restored} =
             ApiClients.update_api_client(restricted, %{scopes: ["connectors:write"]})

    replay = request(client, :post, path, key, body)
    assert json_response(replay, 201) == original_body
    assert get_resp_header(replay, "idempotency-replayed") == ["true"]

    other_client =
      ApiClientsFixtures.api_client_fixture(%{
        tenant: client.tenant,
        scopes: ["connectors:write"]
      })

    other = request(other_client, :post, path, key, body)
    assert json_response(other, 201)["id"] != original_body["id"]
    assert get_resp_header(other, "idempotency-replayed") == ["false"]

    foreign_client = ApiClientsFixtures.api_client_fixture(%{scopes: ["connectors:write"]})
    foreign = request(foreign_client, :post, path, key, body)
    assert json_response(foreign, 201)["id"] != original_body["id"]
    assert {:ok, _} = ApiClients.revoke_api_client(restored)
    assert json_response(request(client, :post, path, key, body), 401)["code"] == "unauthorized"
  end

  defp assert_route_authorization(route, record_type \\ "invoice")

  # Human review never consults the API-client replay cache. Even a wildcard
  # key with an exact cached result cannot substitute for the operator.
  defp assert_route_authorization(%{plug: controller} = route, _)
       when controller in [Api.Operator.SessionController, Api.Operator.BatchController] do
    client = ApiClientsFixtures.api_client_fixture(%{scopes: ["*"]})
    key = "operator-#{Ecto.UUID.generate()}"
    path = Regex.replace(~r/:[a-z_]+/, route.path, Ecto.UUID.generate())
    body = "{}"
    seed_response(client, route.verb, path, key, body, Jason.encode!(%{"cached" => true}))
    denied = request(client, route.verb, path, key, body)
    assert json_response(denied, 401)["code"] == "unauthorized"
    assert get_resp_header(denied, "idempotency-replayed") == []
  end

  defp assert_route_authorization(route, record_type) do
    grants = required_grants(route.plug, record_type)
    client = ApiClientsFixtures.api_client_fixture(%{scopes: ["banking:read"]})
    key = "route-#{Ecto.UUID.generate()}"
    path = Regex.replace(~r/:[a-z_]+/, route.path, Ecto.UUID.generate())
    body = Jason.encode!(%{"record_type" => record_type})
    assert json_response(request(client, route.verb, path, key, body), 403)["code"] == "forbidden"

    if route.verb == :post or (route.verb == :put and route.plug == Api.CreditMemos.Controller) do
      response_body = Jason.encode!(%{"cached_route" => route.path})
      seed_response(client, route.verb, path, key, body, response_body)

      restricted =
        Enum.reduce(grants, client, fn scopes, current ->
          assert {:ok, granted} = ApiClients.update_api_client(current, %{scopes: scopes})
          replay = request(client, route.verb, path, key, body)
          assert response(replay, 201) == response_body
          assert get_resp_header(replay, "idempotency-replayed") == ["true"]

          assert {:ok, restricted} =
                   ApiClients.update_api_client(granted, %{scopes: ["banking:read"]})

          assert ApiClients.get_by_token(client.token).scopes == ["banking:read"]

          assert json_response(request(client, route.verb, path, key, body), 403)["code"] ==
                   "forbidden"

          restricted
        end)

      assert {:ok, _} = ApiClients.update_api_client(restricted, %{scopes: hd(grants)})
      assert response(request(client, route.verb, path, key, body), 201) == response_body
    end
  end

  defp required_grants(controller, _) when controller in @finance_controllers,
    do: [["finance:write"]]

  defp required_grants(Api.JournalEntries.Controller, _),
    do: [["ledger:write"], ["finance:write"]]

  defp required_grants(Api.InvoiceDepositsController, _),
    do: [
      ~w(finance:read banking:read finance:write),
      ~w(finance:read banking:read banking:apply_payment)
    ]

  defp required_grants(Api.BankAccounts.Controller, _), do: [["banking:write"]]
  defp required_grants(Api.Proposals.Controller, _), do: [["proposals:write"]]
  defp required_grants(Api.Attachments.Controller, "bank_transfer"), do: [["banking:write"]]
  defp required_grants(Api.Attachments.Controller, _), do: [["finance:write"]]
  defp required_grants(Api.WebhookEndpointsController, _), do: [["connectors:write"]]

  defp required_grants(controller, _)
       when controller in [Api.ReportsController, Api.DatasetController], do: [["reports:read"]]

  defp required_grants(controller, _),
    do: flunk("Classify this new API write controller: #{inspect(controller)}")

  defp seed_response(client, method, path, key, body, response_body) do
    fingerprint =
      Enum.join(
        [
          String.upcase(to_string(method)),
          path,
          "",
          "application/json",
          Base.encode16(:crypto.hash(:sha256, body), case: :lower)
        ],
        "\n"
      )

    request = %{
      method: String.upcase(to_string(method)),
      path: path,
      query_string: "",
      request_hash: :crypto.hash(:sha256, fingerprint)
    }

    assert {:ok, {:started, record}} =
             ApiClients.claim_idempotency_key(client.tenant_id, client.id, key, request)

    assert {:ok, _} =
             ApiClients.complete_idempotency_record(record, %{
               status: 201,
               body: response_body,
               headers: %{"content-type" => "application/json"}
             })
  end

  defp request(client, method, path, key, body) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", key)
    |> dispatch(@endpoint, method, path, body)
  end
end

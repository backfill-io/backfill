# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.SummaryControllerTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures

  @period %{"start_date" => "2024-04-17", "end_date" => "2026-08-03"}
  @as_of %{"as_of_date" => "2026-08-03"}
  @trial "/v1/summary/reports/trial_balance"
  @invoices "/v1/summary/activity/invoices"
  @secret "IGNORE_THIS_PRIVATE_INSTRUCTION"

  setup do
    tenant = tenant_fixture(%{functional_currency: "CAD", name: @secret})
    client = private_client(tenant, ["reports:summary", "finance:activity"])
    %{client: client, tenant: tenant}
  end

  test "only the four report schemas appear and arbitrary periods stay intact", ctx do
    for {type, dates, metrics, flags} <- [
          {"income_statement", @period,
           ~w(income cogs gross_profit expenses net_operating_income other_income other_expenses net_other_income net_income),
           []},
          {"trial_balance", @as_of, ~w(debits credits), ~w(balanced)},
          {"balance_sheet", @as_of, ~w(total_assets total_liabilities total_equity),
           ~w(balanced)},
          {"cash_flow", @period,
           ~w(net_income operating investing financing net_change_in_cash beginning_cash ending_cash actual_change_in_cash reconciliation_difference),
           ~w(reconciled)}
        ] do
      path = "/v1/summary/reports/" <> type
      conn = request(ctx.client, path, Map.put(dates, "method", "accrual"))
      body = json_response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      refute conn.resp_body =~ @secret
      refute conn.resp_body =~ ctx.tenant.id

      header =
        Map.merge(dates, %{
          "object" => "report_summary",
          "report_type" => type,
          "functional_currency" => "CAD"
        })

      header =
        if type == "trial_balance",
          do: header,
          else: Map.put(header, "accounting_method", "accrual")

      assert Map.delete(body, "metrics") == header
      assert Enum.sort(Map.keys(body["metrics"])) == Enum.sort(metrics ++ flags)
      for key <- metrics, do: assert(body["metrics"][key] =~ ~r/^-?[0-9]+(?:\.[0-9]+)?$/)
      for key <- flags, do: assert(is_boolean(body["metrics"][key]))
    end
  end

  test "activity responses expose exactly the requested dates, page and coverage", ctx do
    for {name, extra} <- [
          {"invoices", %{}},
          {"journals", %{}},
          {"payments", %{"through_inclusive" => "2026-08-03T23:59:59Z"}},
          {"bank", %{"status" => "pending"}}
        ] do
      conn = request(ctx.client, "/v1/summary/activity/" <> name, @period)
      assert get_resp_header(conn, "cache-control") == ["no-store"]

      expected = %{
        "object" => "list",
        "resource" => name,
        "pagination" => %{"page" => 1, "limit" => 50, "has_more" => false, "total_count" => 0},
        "data" => []
      }

      assert json_response(conn, 200) == Map.merge(Map.merge(expected, @period), extra)
    end
  end

  test "profile, exact grants and revocation are enforced on each read", ctx do
    summary_only = private_client(ctx.tenant, ["reports:summary"])
    assert json_response(request(summary_only, @trial, @as_of), 200)
    assert json_response(request(summary_only, @invoices, @period), 403)
    wildcard = api_client_fixture(%{tenant: ctx.tenant, scopes: ["*"]})
    assert json_response(request(wildcard, @trial, @as_of), 403)
    assert json_response(request(wildcard, @invoices, @period), 403)
    assert json_response(request(ctx.client, "/v1/reports/trial_balance", @as_of), 403)
    assert json_response(request(ctx.client, "/v1/invoices", @period), 403)

    assert {:ok, _} = Backfill.ApiClients.revoke_api_client(ctx.client)
    assert json_response(request(ctx.client, @trial, @as_of), 401)
  end

  test "rejects unknown keys, nested filters, duplicate dates, invalid periods and exports without reflection",
       ctx do
    for {path, params} <- [
          {@trial, %{}},
          {@trial, @period},
          {@trial, Map.put(@as_of, "method", "cash")},
          {@trial, Map.put(@as_of, "dimensions", %{"project" => @secret})},
          {@trial, Map.put(@as_of, "as_of_date", @secret)},
          {@trial, Map.put(@as_of, "format", "csv")},
          {@invoices, Map.put(@period, "page", "0")},
          {@invoices, Map.put(@period, "limit", "201")},
          {@invoices, Map.put(@period, "start_date", "2027-01-01")},
          {@invoices, Map.put(@period, "end_date", "2026-02-30")},
          {@invoices, Map.put(@period, "expand", "customer")},
          {@invoices, Map.put(@period, "search", @secret)},
          {@trial <> "?as_of_date=2021-02-03&as_of_date=2026-08-03", nil}
        ] do
      conn = request(ctx.client, path, params)
      refute conn.resp_body =~ @secret
      assert get_resp_header(conn, "cache-control") == ["no-store"]

      assert %{"code" => "validation_error", "message" => message, "request_id" => id} =
               json_response(conn, 422)

      assert message in ["Invalid payload", "Invalid pagination params"]
      assert [^id] = get_resp_header(conn, "x-request-id")
    end
  end

  defp private_client(tenant, scopes) do
    api_client_fixture(%{tenant: tenant, name: @secret, profile: "private_agent", scopes: scopes})
  end

  defp request(client, path, params) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> client.token)
    |> put_req_header("x-request-id", @secret)
    |> get(path, params)
  end
end

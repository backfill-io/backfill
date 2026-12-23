# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.ReportsControllerTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.ApiClientsFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Domains.Ledger

  setup %{conn: conn} do
    # Create tenant and API client
    tenant =
      tenant_fixture(%{
        id: Ecto.UUID.generate(),
        name: "Reports API Test Tenant",
        slug: "reports-api-test-#{System.unique_integer([:positive])}"
      })

    token_data = Backfill.ApiClients.generate_token()

    {:ok, client} =
      Backfill.ApiClients.create_api_client(%{
        name: "Test Client",
        token_hash: token_data.token_hash,
        token_prefix: token_data.token_prefix,
        tenant_id: tenant.id,
        scopes: ["reports:read"]
      })

    client =
      client
      |> Map.put(:tenant, tenant)
      |> Map.put(:token, token_data.token)

    # Create chart of accounts
    create_accounts(tenant.id)

    {:ok,
     conn: put_req_header(conn, "content-type", "application/json"),
     client: client,
     tenant: tenant}
  end

  test "report and export endpoints reject unsupported methods", %{conn: conn, client: client} do
    params = %{
      "as_of_date" => "2026-01-31",
      "start_date" => "2026-01-01",
      "end_date" => "2026-01-31",
      "method" => "cash"
    }

    for report <- ["income_statement", "balance_sheet", "cash_flow"],
        suffix <- ["", "/export", "/export_pdf"] do
      authenticated_conn = put_signature(conn, client, "")
      path = "/v1/reports/#{report}#{suffix}"

      response =
        if suffix == "" do
          get(authenticated_conn, path, params)
        else
          post(authenticated_conn, path, params)
        end

      assert %{"status" => "error", "message" => "Invalid payload"} = json_response(response, 422)
      assert response.resp_body =~ "Only accrual-basis"
    end
  end

  test "the proposal trial operator can read all four statements without write access", %{
    conn: conn,
    tenant: tenant
  } do
    client = trial_operator_reader(tenant)
    assert client.profile == "operator"
    assert Enum.sort(client.scopes) == ["finance:read", "reports:read"]

    date = %{"as_of_date" => "2026-01-31"}
    range = %{"start_date" => "2026-01-01", "end_date" => "2026-01-31"}

    for {name, params} <- [
          {"trial_balance", date},
          {"balance_sheet", date},
          {"income_statement", range},
          {"cash_flow", range}
        ] do
      response = conn |> put_signature(client, "") |> get("/v1/reports/#{name}", params)
      assert %{"report_type" => ^name} = json_response(response, 200)
    end
  end

  test "reports:read includes the company's functional currency in both periods", %{conn: conn} do
    tenant = tenant_fixture(%{functional_currency: "CAD"})
    client = api_client_fixture(%{tenant: tenant, scopes: ["reports:read"]})

    dates = %{"as_of_date" => "2025-01-31", "comparative_as_of_date" => "2024-01-31"}

    ranges = %{
      "start_date" => "2025-01-01",
      "end_date" => "2025-01-31",
      "comparative_start_date" => "2024-01-01",
      "comparative_end_date" => "2024-01-31"
    }

    for {name, params} <- [
          {"trial_balance", dates},
          {"balance_sheet", dates},
          {"income_statement", ranges},
          {"cash_flow", ranges}
        ] do
      response = conn |> put_signature(client, "") |> get("/v1/reports/#{name}", params)

      assert %{
               "functional_currency" => "CAD",
               "comparison" => %{"functional_currency" => "CAD"}
             } = json_response(response, 200)
    end
  end

  test "reports and exports explain entries without a resolved currency", ctx do
    accounts = Ledger.list_canonical_accounts!(tenant: ctx.tenant.id, authorize?: false)
    cash = Enum.find(accounts, &(&1.slot == "cash"))
    revenue = Enum.find(accounts, &(&1.type == "revenue"))

    entry =
      create_posted_entry(ctx.tenant.id, ~D[2026-01-15], [
        %{account_id: cash.id, debit_amount: Decimal.new("100")},
        %{account_id: revenue.id, credit_amount: Decimal.new("100")}
      ])

    %{num_rows: 1} =
      Backfill.Repo.with_tenant(ctx.tenant.id, fn ->
        Backfill.Repo.query!(
          "UPDATE finance_journal_entries SET currency_conversion_status = 'legacy_unresolved' WHERE id = $1",
          [Ecto.UUID.dump!(entry.id)]
        )
      end)

    # The prior year is clean, so the comparison is what fails there.
    current = %{
      "as_of_date" => "2026-01-31",
      "start_date" => "2026-01-01",
      "end_date" => "2026-01-31"
    }

    prior = %{
      "as_of_date" => "2025-01-31",
      "start_date" => "2025-01-01",
      "end_date" => "2025-01-31"
    }

    comparison = Map.new(current, fn {key, date} -> {"comparative_" <> key, date} end)

    for report <- ~w(trial_balance income_statement balance_sheet cash_flow),
        params <- [current, Map.merge(prior, comparison)] do
      path = "/v1/reports/#{report}"

      for {method, suffix} <- [get: "", post: "/export"] do
        response =
          build_conn()
          |> put_signature(ctx.client, "")
          |> dispatch(@endpoint, method, path <> suffix, params)

        assert %{"code" => "validation_error"} = json_response(response, 422)
        assert response.resp_body =~ "unresolved currency"
        refute response.resp_body =~ entry.id
      end

      clean = build_conn() |> put_signature(ctx.client, "") |> get(path, prior)
      assert json_response(clean, 200)
    end
  end

  describe "GET /v1/reports/trial_balance" do
    test "requires reports read scope", %{conn: conn, tenant: tenant} do
      client = api_client_fixture(%{tenant: tenant, scopes: ["finance:read"]})

      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/trial_balance?as_of_date=2025-12-31")

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'reports:read' scope"
             } = json_response(conn, 403)
    end

    test "returns trial balance with as_of_date", %{conn: conn, client: client, tenant: tenant} do
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "4000", credit_amount: Decimal.new("100.00")}
      ])

      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/trial_balance?as_of_date=2025-12-31")

      assert %{
               "object" => "report",
               "report_type" => "trial_balance",
               "tenant_id" => _,
               "as_of_date" => "2025-12-31",
               "rows" => rows,
               "totals" => %{"debits" => debits, "credits" => credits},
               "balanced" => true
             } = json_response(conn, 200)

      assert length(rows) == 2
      assert Enum.all?(rows, & &1["account_id"])
      assert debits == "100.00"
      assert credits == "100.00"

      cash_row = Enum.find(rows, &(&1["account_code"] == "1000"))
      assert cash_row["account_name"] == "Cash"
      assert cash_row["debit_total"] == "100.00"
    end

    test "requires as_of_date", %{conn: conn, client: client} do
      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/trial_balance")

      assert %{"status" => "error", "message" => "Invalid payload"} = json_response(conn, 422)
    end

    test "rejects missing signature", %{conn: conn} do
      conn = get(conn, ~p"/v1/reports/trial_balance?as_of_date=2025-12-31")
      assert %{"status" => "error", "message" => "Unauthorized"} = json_response(conn, 401)
    end

    test "returns trial balance filtered by dimension", %{
      conn: conn,
      client: client,
      tenant: tenant
    } do
      # Create entry with location dimension
      create_posted_entry_with_dimensions(tenant.id, ~D[2025-01-15], [
        %{
          account_code: "1000",
          debit_amount: Decimal.new("100.00"),
          dimensions: %{"location" => "us_west"}
        },
        %{
          account_code: "4000",
          credit_amount: Decimal.new("100.00"),
          dimensions: %{"location" => "us_west"}
        }
      ])

      # Create entry without the dimension
      create_posted_entry(tenant.id, ~D[2025-01-16], [
        %{account_code: "1000", debit_amount: Decimal.new("50.00")},
        %{account_code: "4000", credit_amount: Decimal.new("50.00")}
      ])

      # Filter by location=us_west
      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/trial_balance?as_of_date=2025-12-31&dimensions[location]=us_west")

      assert %{
               "object" => "report",
               "report_type" => "trial_balance",
               "totals" => %{"debits" => "100.00", "credits" => "100.00"},
               "dimensions" => %{"location" => "us_west"}
             } = json_response(conn, 200)
    end

    test "returns comparative trial balance when comparison date is provided", %{
      conn: conn,
      client: client
    } do
      conn =
        conn
        |> put_signature(client, "")
        |> get(
          ~p"/v1/reports/trial_balance?as_of_date=2025-12-31&comparative_as_of_date=2024-12-31"
        )

      assert %{
               "report_type" => "trial_balance",
               "comparison" => %{
                 "report_type" => "trial_balance",
                 "as_of_date" => "2024-12-31"
               }
             } = json_response(conn, 200)
    end
  end

  describe "GET /v1/reports/income_statement" do
    test "returns income statement with date range", %{conn: conn, client: client, tenant: tenant} do
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "4000", credit_amount: Decimal.new("100.00")}
      ])

      create_posted_entry(tenant.id, ~D[2025-01-20], [
        %{account_code: "5000", debit_amount: Decimal.new("30.00")},
        %{account_code: "1000", credit_amount: Decimal.new("30.00")}
      ])

      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/income_statement?start_date=2025-01-01&end_date=2025-01-31")

      assert %{
               "object" => "report",
               "report_type" => "income_statement",
               "start_date" => "2025-01-01",
               "end_date" => "2025-01-31",
               "income" => %{"rows" => income_rows, "total" => income_total},
               "expenses" => %{"rows" => expense_rows, "total" => expense_total},
               "net_income" => "70.00"
             } = json_response(conn, 200)

      assert length(income_rows) == 1
      assert length(expense_rows) == 1
      assert income_total == "100.00"
      assert expense_total == "30.00"
    end

    test "requires date range", %{conn: conn, client: client} do
      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/income_statement")

      assert %{"status" => "error", "message" => "Invalid payload"} = json_response(conn, 422)
    end

    test "requires end_date when start_date provided", %{conn: conn, client: client} do
      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/income_statement?start_date=2025-01-01")

      assert %{
               "status" => "error",
               "message" => "Invalid payload",
               "details" => %{"end_date" => _}
             } =
               json_response(conn, 422)
    end

    test "returns comparative income statement when comparison range is provided", %{
      conn: conn,
      client: client,
      tenant: tenant
    } do
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "4000", credit_amount: Decimal.new("100.00")}
      ])

      create_posted_entry(tenant.id, ~D[2024-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("40.00")},
        %{account_code: "4000", credit_amount: Decimal.new("40.00")}
      ])

      conn =
        conn
        |> put_signature(client, "")
        |> get(
          ~p"/v1/reports/income_statement?start_date=2025-01-01&end_date=2025-01-31&comparative_start_date=2024-01-01&comparative_end_date=2024-01-31"
        )

      assert %{
               "report_type" => "income_statement",
               "net_income" => "100.00",
               "comparison" => %{
                 "report_type" => "income_statement",
                 "start_date" => "2024-01-01",
                 "end_date" => "2024-01-31",
                 "net_income" => "40.00"
               }
             } = json_response(conn, 200)
    end
  end

  describe "GET /v1/reports/balance_sheet" do
    test "returns balance sheet with as_of_date", %{conn: conn, client: client, tenant: tenant} do
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "ap",
          name: "Accounts Payable",
          code: "2000",
          type: "liability",
          active: true
        },
        tenant: tenant.id
      )

      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "equity",
          name: "Retained Earnings",
          code: "3000",
          type: "equity",
          active: true
        },
        tenant: tenant.id
      )

      # Cash debit, AP credit (asset = liability)
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "2000", credit_amount: Decimal.new("100.00")}
      ])

      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/balance_sheet?as_of_date=2025-12-31")

      assert %{
               "object" => "report",
               "report_type" => "balance_sheet",
               "as_of_date" => "2025-12-31",
               "asset_sections" => asset_sections,
               "liability_sections" => liability_sections,
               "equity_sections" => _equity_sections,
               "total_assets" => "100.00",
               "total_liabilities" => "100.00",
               "balanced" => true
             } = json_response(conn, 200)

      # asset_sections and liability_sections are maps of section_key => %{rows: [...], total: "..."}
      # Verify we have at least one asset and one liability account in the sections
      all_asset_rows = Enum.flat_map(asset_sections, fn {_key, section} -> section["rows"] end)

      all_liability_rows =
        Enum.flat_map(liability_sections, fn {_key, section} -> section["rows"] end)

      assert all_asset_rows != []
      assert all_liability_rows != []
    end

    test "returns comparative balance sheet when comparison date is provided", %{
      conn: conn,
      client: client
    } do
      conn =
        conn
        |> put_signature(client, "")
        |> get(
          ~p"/v1/reports/balance_sheet?as_of_date=2025-12-31&comparative_as_of_date=2024-12-31"
        )

      assert %{
               "report_type" => "balance_sheet",
               "comparison" => %{
                 "report_type" => "balance_sheet",
                 "as_of_date" => "2024-12-31"
               }
             } = json_response(conn, 200)
    end

    test "requires as_of_date", %{conn: conn, client: client} do
      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/balance_sheet")

      assert %{"status" => "error", "message" => "Invalid payload"} = json_response(conn, 422)
    end
  end

  describe "GET /v1/reports/cash_flow" do
    test "returns cash-flow statement with date range", %{
      conn: conn,
      client: client,
      tenant: tenant
    } do
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "4000", credit_amount: Decimal.new("100.00")}
      ])

      create_posted_entry(tenant.id, ~D[2025-01-20], [
        %{account_code: "5000", debit_amount: Decimal.new("30.00")},
        %{account_code: "1000", credit_amount: Decimal.new("30.00")}
      ])

      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/cash_flow?start_date=2025-01-01&end_date=2025-01-31")

      assert %{
               "object" => "report",
               "report_type" => "cash_flow",
               "start_date" => "2025-01-01",
               "end_date" => "2025-01-31",
               "net_income" => "70.00",
               "operating" => %{"total" => "70.00"},
               "investing" => %{"total" => "0"},
               "financing" => %{"total" => "0"},
               "net_change_in_cash" => "70.00",
               "beginning_cash" => "0",
               "ending_cash" => "70.00",
               "reconciled" => true
             } = json_response(conn, 200)
    end

    test "requires date range", %{conn: conn, client: client} do
      conn =
        conn
        |> put_signature(client, "")
        |> get(~p"/v1/reports/cash_flow")

      assert %{"status" => "error", "message" => "Invalid payload"} = json_response(conn, 422)
    end

    test "returns comparative cash flow when comparison range is provided", %{
      conn: conn,
      client: client
    } do
      conn =
        conn
        |> put_signature(client, "")
        |> get(
          ~p"/v1/reports/cash_flow?start_date=2025-01-01&end_date=2025-01-31&comparative_start_date=2024-01-01&comparative_end_date=2024-01-31"
        )

      assert %{
               "report_type" => "cash_flow",
               "comparison" => %{
                 "report_type" => "cash_flow",
                 "start_date" => "2024-01-01",
                 "end_date" => "2024-01-31"
               }
             } = json_response(conn, 200)
    end
  end

  test "signed financial statement downloads use the reporting cutoff and printed title", ctx do
    period = %{"start_date" => "2025-02-01", "end_date" => "2025-02-28"}

    for {route, params, title} <- [
          {"balance_sheet", %{"as_of_date" => "2025-02-28"}, "Balance Sheet"},
          {"income_statement", period, "Profit & Loss"},
          {"cash_flow", period, "Statement of Cash Flows"}
        ] do
      assert %{"download_url" => url} =
               ctx.conn
               |> put_signature(ctx.client, "")
               |> post("/v1/reports/#{route}/export_pdf", params)
               |> json_response(201)

      download = get(build_conn(), url)
      assert "%PDF-" <> _ = response(download, 200)
      assert response_content_type(download, :pdf) =~ "application/pdf"
      name = "2025-02-28 - #{ctx.tenant.name} - #{title}.pdf"

      assert get_resp_header(download, "content-disposition") ==
               [BackfillWeb.DownloadHeaders.content_disposition("attachment", name)]
    end
  end

  describe "POST /v1/reports/trial_balance/export" do
    test "exports trial balance to CSV", %{conn: conn, client: client, tenant: tenant} do
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "4000", credit_amount: Decimal.new("100.00")}
      ])

      body = Jason.encode!(%{})

      conn =
        conn
        |> put_signature(client, body)
        |> post(~p"/v1/reports/trial_balance/export?as_of_date=2025-12-31", body)

      assert %{
               "id" => export_id,
               "object" => "export",
               "download_url" => download_url,
               "report_type" => "trial_balance"
             } = json_response(conn, 201)

      assert is_binary(export_id)
      assert String.contains?(download_url, "/downloads/csv_exports/#{export_id}")
    end
  end

  describe "POST /v1/reports/income_statement/export" do
    test "the comparison CSV includes prior-only sections and reconciles both totals", %{
      conn: conn,
      client: client,
      tenant: tenant
    } do
      create_posted_entry(tenant.id, ~D[2026-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new(4)},
        %{account_code: "4000", credit_amount: Decimal.new(4)}
      ])

      params = %{
        "start_date" => "2026-02-01",
        "end_date" => "2026-02-28",
        "comparative_start_date" => "2026-01-01",
        "comparative_end_date" => "2026-01-31"
      }

      assert %{"download_url" => url} =
               conn
               |> put_signature(client, "")
               |> post(~p"/v1/reports/income_statement/export", params)
               |> json_response(201)

      csv = build_conn() |> get(url) |> response(200)
      assert csv =~ "Income,4000,Sales Revenue,0,4,-4,-100.0%"
      assert csv =~ "Total Income,,,0,4,-4,-100.0%"
      assert csv =~ "Net Income,,,0,4,-4,-100.0%"
    end

    test "exports income statement to CSV", %{conn: conn, client: client, tenant: tenant} do
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "4000", credit_amount: Decimal.new("100.00")}
      ])

      body = Jason.encode!(%{})

      conn =
        conn
        |> put_signature(client, body)
        |> post(
          ~p"/v1/reports/income_statement/export?start_date=2025-01-01&end_date=2025-01-31",
          body
        )

      assert %{
               "id" => export_id,
               "object" => "export",
               "download_url" => download_url,
               "report_type" => "income_statement"
             } = json_response(conn, 201)

      assert is_binary(export_id)
      assert String.contains?(download_url, "/downloads/csv_exports/#{export_id}")
    end
  end

  describe "POST /v1/reports/balance_sheet/export" do
    test "exports balance sheet to CSV", %{conn: conn, client: client, tenant: tenant} do
      # Create liability account for balanced sheet
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "ap",
          name: "Accounts Payable",
          code: "2000",
          type: "liability",
          active: true
        },
        tenant: tenant.id
      )

      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "2000", credit_amount: Decimal.new("100.00")}
      ])

      body = Jason.encode!(%{})

      conn =
        conn
        |> put_signature(client, body)
        |> post(~p"/v1/reports/balance_sheet/export?as_of_date=2025-12-31", body)

      assert %{
               "id" => export_id,
               "object" => "export",
               "download_url" => download_url,
               "report_type" => "balance_sheet"
             } = json_response(conn, 201)

      assert is_binary(export_id)
      assert String.contains?(download_url, "/downloads/csv_exports/#{export_id}")
    end
  end

  describe "POST /v1/reports/cash_flow/export" do
    test "exports cash-flow statement to CSV", %{
      conn: conn,
      client: client,
      tenant: tenant
    } do
      create_posted_entry(tenant.id, ~D[2025-01-15], [
        %{account_code: "1000", debit_amount: Decimal.new("100.00")},
        %{account_code: "4000", credit_amount: Decimal.new("100.00")}
      ])

      body = Jason.encode!(%{})

      conn =
        conn
        |> put_signature(client, body)
        |> post(
          ~p"/v1/reports/cash_flow/export?start_date=2025-01-01&end_date=2025-01-31",
          body
        )

      assert %{
               "id" => export_id,
               "object" => "export",
               "download_url" => download_url,
               "report_type" => "cash_flow"
             } = json_response(conn, 201)

      assert is_binary(export_id)
      assert String.contains?(download_url, "/downloads/csv_exports/#{export_id}")
    end
  end

  # Helpers

  test "ambiguous current and comparative cash flows cannot be downloaded in any format", c do
    accounts =
      Map.new(
        [
          cash: {"asset", "bank"},
          equipment: {"asset", "fixed"},
          loan: {"liability", "long_term"}
        ],
        fn {key, {type, subtype}} ->
          account =
            Ledger.create_canonical_account!(
              %{
                tenant_id: c.tenant.id,
                source_system: "manual",
                source_id: "classification-#{key}",
                name: "Classification #{key}",
                type: type,
                sub_type: subtype,
                active: true
              },
              tenant: c.tenant.id
            )

          {key, account}
        end
      )

    entry =
      create_posted_entry(c.tenant.id, ~D[2025-01-15], [
        %{account_id: accounts.equipment.id, debit_amount: Decimal.new(100)},
        %{account_id: accounts.loan.id, credit_amount: Decimal.new(70)},
        %{account_id: accounts.cash.id, credit_amount: Decimal.new(30)}
      ])

    ranges = [
      %{"start_date" => "2025-01-01", "end_date" => "2025-01-31"},
      %{
        "start_date" => "2026-01-01",
        "end_date" => "2026-01-31",
        "comparative_start_date" => "2025-01-01",
        "comparative_end_date" => "2025-01-31"
      }
    ]

    for params <- ranges, suffix <- ["", "/export", "/export_pdf"] do
      conn = put_signature(c.conn, c.client, "")

      response =
        if suffix == "" do
          get(conn, "/v1/reports/cash_flow", params)
        else
          post(conn, "/v1/reports/cash_flow#{suffix}", params)
        end

      assert %{"status" => "error", "message" => "Invalid payload"} = json_response(response, 422)
      assert response.resp_body =~ entry.id
      refute response.resp_body =~ "export_id"
    end
  end

  defp create_accounts(tenant_id) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant_id,
        source_system: "manual",
        source_id: "cash",
        name: "Cash",
        code: "1000",
        type: "asset",
        sub_type: "bank",
        slot: "cash",
        active: true
      },
      tenant: tenant_id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant_id,
        source_system: "manual",
        source_id: "revenue",
        name: "Sales Revenue",
        code: "4000",
        type: "revenue",
        active: true
      },
      tenant: tenant_id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant_id,
        source_system: "manual",
        source_id: "expense",
        name: "Operating Expenses",
        code: "5000",
        type: "expense",
        active: true
      },
      tenant: tenant_id
    )
  end

  defp create_posted_entry(tenant_id, entry_date, lines) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        entry_date: entry_date,
        status: :posted,
        lines:
          lines
          |> Enum.with_index(1)
          |> Enum.map(fn {line, idx} ->
            Map.merge(line, %{tenant_id: tenant_id, line_number: idx})
          end)
      },
      tenant: tenant_id
    )
  end

  defp create_posted_entry_with_dimensions(tenant_id, entry_date, lines) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        entry_date: entry_date,
        status: :posted,
        lines:
          lines
          |> Enum.with_index(1)
          |> Enum.map(fn {line, idx} ->
            base = %{tenant_id: tenant_id, line_number: idx}
            dimensions = Map.get(line, :dimensions, %{})

            line
            |> Map.delete(:dimensions)
            |> Map.merge(base)
            |> Map.put(:dimensions, dimensions)
          end)
      },
      tenant: tenant_id
    )
  end

  defp put_signature(conn, client, _body) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

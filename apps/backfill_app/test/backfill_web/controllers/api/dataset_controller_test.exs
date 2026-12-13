# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.DatasetControllerTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures
  import BackfillWeb.ReconciliationFixtures, only: [gl_account!: 2]

  alias Backfill.Domains.{Ledger, Platform}
  alias Backfill.Repo
  alias BackfillWeb.ExportPath

  describe "GET /v1/datasets" do
    test "returns empty list when no saved views", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/datasets")

      assert %{"object" => "list", "data" => []} = json_response(conn, 200)
    end

    test "returns datasets list", %{conn: conn} do
      client = api_client_fixture()
      _view = saved_view_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/datasets")

      assert %{"object" => "list", "data" => [dataset]} = json_response(conn, 200)
      assert dataset["object"] == "dataset"
      assert dataset["data"]["name"] == "Test Dataset"
      assert dataset["data"]["scope"] == "invoices"
      assert dataset["data"]["schema_version"] == "v1"
    end

    test "filters by scope", %{conn: conn} do
      client = api_client_fixture()
      _inv_view = saved_view_fixture(client.tenant, %{scope: :invoices, name: "Invoices View"})

      _pay_view =
        saved_view_fixture(client.tenant, %{scope: :payments, name: "Payments View"})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/datasets?scope=invoices")

      assert %{"data" => datasets} = json_response(conn, 200)
      assert length(datasets) == 1
      assert hd(datasets)["data"]["scope"] == "invoices"
    end

    test "returns 401 without valid auth", %{conn: conn} do
      conn = get(conn, "/v1/datasets")
      assert json_response(conn, 401)
    end

    test "requires reports read scope", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/datasets")

      assert %{
               "status" => "error",
               "code" => "forbidden",
               "message" => "This endpoint requires the 'reports:read' scope"
             } = json_response(conn, 403)
    end
  end

  describe "GET /v1/datasets/:id" do
    test "returns dataset with metadata", %{conn: conn} do
      client = api_client_fixture()
      view = saved_view_fixture(client.tenant)

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/datasets/#{view.id}")

      response = json_response(conn, 200)
      assert response["object"] == "dataset"
      assert response["id"] == view.id
      assert response["data"]["name"] == "Test Dataset"
      assert response["data"]["scope"] == "invoices"
      assert response["data"]["schema_version"] == "v1"
      assert response["data"]["sort"] == %{}
      assert Map.has_key?(response["data"], "json_schema")
    end

    test "returns 404 for non-existent dataset", %{conn: conn} do
      client = api_client_fixture()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/datasets/#{Ecto.UUID.generate()}")

      assert %{"status" => "error", "code" => "not_found"} = json_response(conn, 404)
    end
  end

  test "an empty dataset export returns a created receipt and a download URL", %{conn: conn} do
    client = api_client_fixture(%{scopes: ["reports:read"]})
    view = saved_view_fixture(client.tenant)

    receipt =
      conn
      |> bearer_auth(client)
      |> post("/v1/datasets/#{view.id}/export")
      |> json_response(201)

    id = receipt["id"]

    path =
      Path.join([
        BackfillWeb.ExportPath.base_dir(),
        view.tenant_id,
        "dataset_test-dataset_#{id}.csv"
      ])

    on_exit(fn -> File.rm(path) end)

    assert receipt["object"] == "export"
    assert receipt["data"]["row_count"] == 0
    assert receipt["data"]["dataset_id"] == view.id
    assert receipt["data"]["dataset_name"] == view.name
    assert receipt["data"]["download_url"] =~ id
  end

  test "a missing dataset returns JSON 404 errors for both CSV queries and exports", %{conn: conn} do
    client = api_client_fixture(%{scopes: ["reports:read"]})
    path = "/v1/datasets/#{Ecto.UUID.generate()}"

    query =
      conn
      |> bearer_auth(client)
      |> put_req_header("accept", "text/csv, application/json")
      |> get("#{path}/data?format=csv")

    export = build_conn() |> bearer_auth(client) |> post("#{path}/export")

    for result <- [query, export] do
      assert %{"status" => "error", "code" => "not_found"} = json_response(result, 404)
    end
  end

  describe "GET /v1/datasets/:id/data" do
    test "paginates balance sheet detail and summary rows with the full count", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["reports:read"]})
      view = balance_sheet_with_earnings(client.tenant)

      for {offset, limit, names, more?} <- [
            {2, 1, ["Prior Period Earnings"], true},
            {4, 2, ["Total Assets", "Total Liabilities"], true},
            {6, 2, ["Total Equity"], false},
            {7, 1, [], false},
            {8, 1, [], false}
          ] do
        page =
          conn
          |> bearer_auth(client)
          |> get("/v1/datasets/#{view.id}/data?limit=#{limit}&offset=#{offset}")
          |> json_response(200)

        assert page["pagination"] == %{
                 "total_count" => 7,
                 "limit" => limit,
                 "offset" => offset,
                 "has_more" => more?
               }

        assert page["meta"] == page["pagination"]
        assert Enum.map(page["data"], & &1["account_name"]) == names
      end
    end

    test "paginates balance sheet CSV rows and keeps the header on empty pages", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["reports:read"]})
      view = balance_sheet_with_earnings(client.tenant)
      path = "/v1/datasets/#{view.id}/data?format=csv&limit=1"
      header = "section,account_code,account_name,balance"

      csv = conn |> bearer_auth(client) |> get("#{path}&offset=2") |> response(200)
      assert csv == header <> "\nEquity,,Prior Period Earnings,20"
      assert conn |> bearer_auth(client) |> get("#{path}&offset=8") |> response(200) == header
    end

    test "income statement pages include summaries in report order", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["reports:read"]})
      seed_statement(client.tenant.id)

      view =
        saved_view_fixture(client.tenant, %{
          scope: :ledger_income_statement,
          filters: %{"start_date" => "2026-01-01", "end_date" => "2026-01-31"}
        })

      assert %{
               "data" => [
                 %{"account_name" => "Total Expenses"},
                 %{"account_name" => "Net Income"}
               ],
               "pagination" => %{"total_count" => 4, "has_more" => false}
             } =
               conn
               |> bearer_auth(client)
               |> get("/v1/datasets/#{view.id}/data?offset=2&limit=2")
               |> json_response(200)
    end

    test "rejects invalid pagination and format params", %{conn: conn} do
      client = api_client_fixture()
      id = Ecto.UUID.generate()

      conn =
        conn
        |> bearer_auth(client)
        |> get("/v1/datasets/#{id}/data?limit=abc")

      assert %{"status" => "error", "code" => "validation_error"} = json_response(conn, 422)

      conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/datasets/#{id}/data?offset=-1")

      assert %{"status" => "error", "code" => "validation_error"} = json_response(conn, 422)

      conn =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/datasets/#{id}/data?format=xml")

      assert %{"status" => "error", "code" => "validation_error"} = json_response(conn, 422)
    end

    test "an empty invoices view returns JSON pagination and a header-only CSV page", %{
      conn: conn
    } do
      client = api_client_fixture(%{scopes: ["reports:read"]})
      view = saved_view_fixture(client.tenant, %{scope: :invoices})
      path = "/v1/datasets/#{view.id}/data?limit=1&offset=2"

      page = conn |> bearer_auth(client) |> get(path) |> json_response(200)

      assert %{"object" => "dataset_query", "data" => []} = page

      assert page["pagination"] == %{
               "limit" => 1,
               "offset" => 2,
               "total_count" => 0,
               "has_more" => false
             }

      assert page["meta"] == page["pagination"]

      csv =
        build_conn()
        |> bearer_auth(client)
        |> put_req_header("accept", "text/csv, application/json")
        |> get("#{path}&format=csv")

      assert response_content_type(csv, :csv) =~ "text/csv"

      assert get_resp_header(csv, "content-disposition") == [
               ~s(attachment; filename="test-dataset.csv")
             ]

      assert [header] = String.split(response(csv, 200), "\n")
      assert String.starts_with?(header, "id,document_date,document_number,")
    end
  end

  describe "POST /v1/datasets/:id/export" do
    test "reports-only credentials download all 10,001 filtered records in stable order", %{
      conn: conn
    } do
      client = api_client_fixture(%{scopes: ["reports:read"]})

      view =
        saved_view_fixture(client.tenant, %{
          scope: :customers,
          filters: %{"q" => "sample", "source" => "api"},
          sort: %{"by" => "name", "order" => "desc"}
        })

      Repo.with_tenant(view.tenant_id, fn ->
        Repo.query!(
          """
          INSERT INTO finance_customers (tenant_id, source_system, source_id, name)
          SELECT $1, CASE WHEN n = 0 THEN 'manual' ELSE 'api' END,
                 n::text, CASE WHEN n = 1 THEN 'Sample Customer Z'
                               WHEN n = 10002 THEN 'Excluded Customer'
                               ELSE 'Sample Customer A' END
          FROM generate_series(0, 10002) n
          """,
          [Ecto.UUID.dump!(view.tenant_id)]
        )
      end)

      assert %{"id" => id, "data" => %{"download_url" => url, "row_count" => 10_001}} =
               conn
               |> bearer_auth(client)
               |> post("/v1/datasets/#{view.id}/export")
               |> json_response(201)

      cleanup_export(view, id)
      csv = build_conn() |> get(url) |> response(200)
      [header, first | rest] = String.split(csv, "\n")
      assert String.starts_with?(header, "id,name,")
      assert first =~ ",Sample Customer Z,"
      ids = Enum.map(rest, &hd(String.split(&1, ",", parts: 2)))
      assert length(ids) == 10_000
      assert ids == Enum.sort(Enum.uniq(ids))

      page =
        build_conn()
        |> bearer_auth(client)
        |> get("/v1/datasets/#{view.id}/data?format=csv&limit=2")
        |> response(200)

      assert page == Enum.join([header, first, hd(rest)], "\n")
      assert build_conn() |> get(String.replace(url, id, Ecto.UUID.generate())) |> response(403)
    end

    test "exports a statement once with each summary and an accurate count", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["reports:read"]})

      seed_statement(client.tenant.id)

      view =
        saved_view_fixture(client.tenant, %{
          scope: :ledger_income_statement,
          filters: %{"start_date" => "2026-01-01", "end_date" => "2026-01-31"}
        })

      assert %{"id" => id, "data" => %{"download_url" => url, "row_count" => count}} =
               conn
               |> bearer_auth(client)
               |> post("/v1/datasets/#{view.id}/export")
               |> json_response(201)

      cleanup_export(view, id)
      csv = build_conn() |> get(url) |> response(200)
      assert ["section,account_code,account_name,amount" | rows] = String.split(csv, "\n")
      assert length(rows) == count
      assert Enum.count(rows, &String.starts_with?(&1, "Summary,")) == 3
      assert csv =~ "Revenue,,Sales,25"
      assert csv =~ "Summary,,Net Income,25"
    end

    test "trial balance keeps report metadata on pages and exports beyond the default limit", %{
      conn: conn
    } do
      client = api_client_fixture(%{scopes: ["reports:read"]})
      tenant = client.tenant

      lines =
        for n <- 1..101 do
          account = gl_account!(tenant, %{code: to_string(1000 + n), name: "Account #{n}"})
          line = %{tenant_id: tenant.id, line_number: n, account_id: account.id}

          if n == 101,
            do: Map.put(line, :credit_amount, Decimal.new(100)),
            else: Map.put(line, :debit_amount, Decimal.new(1))
        end

      Ledger.create_journal_entry!(
        %{tenant_id: tenant.id, entry_date: ~D[2026-01-01], status: :posted, lines: lines},
        tenant: tenant.id
      )

      view =
        saved_view_fixture(tenant, %{
          scope: :ledger_trial_balance,
          filters: %{"as_of_date" => "2026-02-28"}
        })

      path = "/v1/datasets/#{view.id}"
      page = conn |> bearer_auth(client) |> get("#{path}/data") |> json_response(200)
      assert length(page["data"]) == 100
      assert %{"total_count" => 101, "has_more" => true} = page["pagination"]
      assert %{"balanced" => true, "as_of_date" => "2026-02-28"} = page["meta"]

      assert %{"id" => id, "data" => %{"download_url" => url, "row_count" => 101}} =
               conn |> bearer_auth(client) |> post("#{path}/export") |> json_response(201)

      cleanup_export(view, id)
      [_header | rows] = build_conn() |> get(url) |> response(200) |> String.split("\n")
      assert length(rows) == 101
      assert List.last(rows) =~ "1101,Account 101,"
    end

    test "trial balance and balance sheet keep their report columns", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["reports:read"]})

      seed_statement(client.tenant.id)

      for {scope, header} <- [
            {:ledger_trial_balance,
             "account_code,account_name,account_type,debit_balance,credit_balance"},
            {:ledger_balance_sheet, "section,account_code,account_name,balance"}
          ] do
        view =
          saved_view_fixture(client.tenant, %{
            scope: scope,
            filters: %{"as_of_date" => "2026-02-28"}
          })

        assert %{"id" => id, "data" => %{"download_url" => url, "row_count" => count}} =
                 conn
                 |> bearer_auth(client)
                 |> post("/v1/datasets/#{view.id}/export")
                 |> json_response(201)

        cleanup_export(view, id)
        csv = build_conn() |> get(url) |> response(200)
        assert [^header | rows] = String.split(csv, "\n")
        assert length(rows) == count
        assert csv =~ ",Cash,"

        if scope == :ledger_trial_balance do
          assert csv =~ ",Cash,asset,25"
          assert csv =~ ",Sales,revenue,0,25"
        else
          assert csv =~ "Assets,,Cash,25"
          assert csv =~ "Summary,,Total Equity,25"
        end
      end
    end

    test "balance sheet data and export reconcile posted equity and both years of earnings", %{
      conn: conn
    } do
      client = api_client_fixture(%{scopes: ["reports:read"]})
      view = balance_sheet_with_earnings(client.tenant)
      path = "/v1/datasets/#{view.id}"
      page = conn |> bearer_auth(client) |> get("#{path}/data?format=csv") |> response(200)

      assert %{"id" => id, "data" => %{"download_url" => url, "row_count" => 7}} =
               build_conn() |> bearer_auth(client) |> post("#{path}/export") |> json_response(201)

      cleanup_export(view, id)
      assert build_conn() |> get(url) |> response(200) == page

      amounts =
        for line <- String.split(page, "\n"),
            [section, _, name, amount] = String.split(line, ","),
            section == "Equity" or name == "Total Equity" do
          {name, Decimal.to_integer(Decimal.new(amount))}
        end

      assert amounts == [
               {"Retained Earnings", 10},
               {"Prior Period Earnings", 20},
               {"Net Income", 30},
               {"Total Equity", 60}
             ]
    end

    test "invalid statement filters return validation errors and leave no file", %{conn: conn} do
      client = api_client_fixture(%{scopes: ["reports:read"]})

      for {scope, filters} <- [
            {:ledger_trial_balance, %{}},
            {:ledger_balance_sheet, %{"as_of_date" => 123}},
            {:ledger_income_statement,
             %{"start_date" => "2026-12-31", "end_date" => "2026-01-01"}}
          ] do
        view = saved_view_fixture(client.tenant, %{scope: scope, filters: filters})
        response = conn |> bearer_auth(client) |> post("/v1/datasets/#{view.id}/export")
        assert %{"code" => "validation_error"} = json_response(response, 422)
        assert File.ls!(Path.join(ExportPath.base_dir(), view.tenant_id)) == []
      end
    end

    test "requires reports access, scopes the view to the tenant and rejects unsupported scopes",
         %{conn: conn} do
      client = api_client_fixture(%{scopes: ["finance:read"]})
      view = saved_view_fixture(client.tenant, %{scope: :account_register})
      path = "/v1/datasets/#{view.id}/export"
      assert conn |> bearer_auth(client) |> post(path) |> json_response(403)
      assert build_conn() |> bearer_auth(api_client_fixture()) |> post(path) |> json_response(404)

      allowed = api_client_fixture(%{tenant: client.tenant, scopes: ["reports:read"]})
      assert build_conn() |> bearer_auth(allowed) |> post(path) |> json_response(422)
      assert File.ls!(Path.join(ExportPath.base_dir(), view.tenant_id)) == []
    end
  end

  defp balance_sheet_with_earnings(tenant) do
    gl_account!(tenant, %{code: "1000", name: "Cash"})
    gl_account!(tenant, %{code: "4000", name: "Sales", type: "revenue", sub_type: "income"})

    gl_account!(tenant, %{
      code: "3000",
      name: "Retained Earnings",
      type: "equity",
      sub_type: "retained_earnings"
    })

    for {date, credit, amount} <- [
          {~D[2025-01-01], "3000", 10},
          {~D[2025-11-01], "4000", 20},
          {~D[2026-02-01], "4000", 30}
        ] do
      amount = Decimal.new(amount)

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: date,
          status: :posted,
          lines: [
            %{tenant_id: tenant.id, line_number: 1, account_code: "1000", debit_amount: amount},
            %{tenant_id: tenant.id, line_number: 2, account_code: credit, credit_amount: amount}
          ]
        },
        tenant: tenant.id
      )
    end

    saved_view_fixture(tenant, %{
      scope: :ledger_balance_sheet,
      filters: %{"as_of_date" => "2026-02-28"}
    })
  end

  defp seed_statement(tenant_id) do
    [cash, sales] =
      for {name, type} <- [{"Cash", "asset"}, {"Sales", "revenue"}] do
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant_id,
            source_system: "manual",
            source_id: name,
            type: type,
            name: name
          },
          tenant: tenant_id
        )
        |> Ledger.update_canonical_account!(%{code: nil}, tenant: tenant_id)
      end

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        entry_date: ~D[2026-01-01],
        status: :posted,
        lines: [
          %{
            tenant_id: tenant_id,
            line_number: 1,
            account_id: cash.id,
            debit_amount: Decimal.new("25")
          },
          %{
            tenant_id: tenant_id,
            line_number: 2,
            account_id: sales.id,
            credit_amount: Decimal.new("25")
          }
        ]
      },
      tenant: tenant_id
    )
  end

  defp cleanup_export(view, id) do
    path = Path.join([ExportPath.base_dir(), view.tenant_id, "dataset_test-dataset_#{id}.csv"])
    on_exit(fn -> File.rm(path) end)
  end

  defp saved_view_fixture(tenant, attrs \\ %{}) do
    {:ok, view} =
      Platform.create_saved_view(
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Test Dataset",
            scope: :invoices,
            filters: %{},
            sort: %{},
            columns: %{}
          },
          attrs
        ),
        tenant: tenant.id
      )

    view
  end

  defp bearer_auth(conn, client) do
    conn
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end
end

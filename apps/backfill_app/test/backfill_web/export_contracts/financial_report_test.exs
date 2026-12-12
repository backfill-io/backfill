# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ExportContracts.FinancialReportTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.SavedViewsFixtures
  import Backfill.TenantsFixtures
  import BackfillWeb.ExportAssertions
  import BackfillWeb.ReconciliationFixtures, only: [gl_account!: 2]

  alias Backfill.Domains.Ledger

  @as_of %{"as_of_date" => "2026-01-31"}
  @period %{"start_date" => "2026-01-01", "end_date" => "2026-01-31"}
  @statement_headers ["Section", "Account Code", "Account Name", "Amount"]
  @period_metadata [
    ["Period Start", "2026-01-01"],
    ["Period End", "2026-01-31"],
    ["Accounting Method", "Accrual"]
  ]
  @sales_name ~s(=Sales, "Retail")
  @safe_sales_name ~s('=Sales, "Retail")

  setup do
    tenant = tenant_fixture()
    cleanup_exports(tenant)
    seed_ledger(tenant)
    %{tenant: tenant, api: reports_conn(tenant)}
  end

  test "trial balance gross totals and dataset net balances reconcile by account", %{
    api: api,
    tenant: tenant
  } do
    headers = [
      "Account Code",
      "Account Name",
      "Account Type",
      "Debit",
      "Credit",
      "Net Debit",
      "Net Credit"
    ]

    metadata = [
      ["Report Type", "Trial Balance"],
      ["As of Date", "2026-01-31"],
      ["Balanced", "true"]
    ]

    rows = api |> report_csv("trial_balance", @as_of) |> assert_csv(headers, metadata)

    expected = [
      {"1000", "Cash", "asset", "162.75", "80.50"},
      {"1100", "Receivables", "asset", "10", "0"},
      {"3000", "Capital", "equity", "0", "102.50"},
      {"4000", @safe_sales_name, "revenue", "0", "70.25"},
      {"5000", "Delivery", "expense", "50.40", "0"},
      {"5100", "Supplies", "expense", "30.10", "0"}
    ]

    codes = Enum.map(expected, &elem(&1, 0))
    assert_ordered_ids(rows, "Account Code", codes ++ ["TOTAL"])
    {detail, [total]} = Enum.split(rows, -1)
    assert total["Net Debit"] == ""
    assert total["Net Credit"] == ""

    for side <- ["Debit", "Credit"] do
      assert Decimal.eq?(sum(detail, side), amount(total[side]))
      assert Decimal.eq?(amount(total[side]), "253.25")
      assert Decimal.eq?(sum(detail, "Net " <> side), "172.75")
    end

    view =
      saved_view_fixture(%{tenant_id: tenant.id, scope: :ledger_trial_balance, filters: @as_of})

    dataset =
      assert_dataset_export(
        api,
        view,
        ~w(account_code account_name account_type debit_balance credit_balance)
      )

    assert_ordered_ids(dataset, "account_code", codes)

    for {row, saved, {_, name, type, debit, credit}} <- Enum.zip([detail, dataset, expected]) do
      assert row["Account Name"] == name
      assert row["Account Type"] == type
      assert Decimal.eq?(amount(row["Debit"]), debit)
      assert Decimal.eq?(amount(row["Credit"]), credit)
      assert saved["account_name"] == name
      assert saved["account_type"] == type

      net = Decimal.sub(amount(row["Debit"]), amount(row["Credit"]))
      assert Decimal.eq?(amount(row["Net Debit"]), Decimal.max(net, 0))
      assert Decimal.eq?(amount(row["Net Credit"]), Decimal.max(Decimal.negate(net), 0))
      assert Decimal.eq?(amount(saved["debit_balance"]), amount(row["Net Debit"]))
      assert Decimal.eq?(amount(saved["credit_balance"]), amount(row["Net Credit"]))
    end
  end

  test "the period loss flows through working capital and financing to ending cash", %{api: api} do
    income =
      api
      |> report_csv("income_statement", @period)
      |> assert_csv(@statement_headers, [["Report Type", "Profit & Loss"] | @period_metadata])

    assert [
             {"Income", "4000", @safe_sales_name, sales},
             {"Total Income", "", "", revenue},
             {"Gross Profit", "", "", gross},
             {"Expenses", "5000", "Delivery", delivery},
             {"Expenses", "5100", "Supplies", supplies},
             {"Total Expenses", "", "", expenses},
             {"Net Operating Income", "", "", operating},
             {"Net Income", "", "", loss}
           ] = statement_lines(income)

    assert Decimal.eq?(sales, "60.25")
    assert Decimal.eq?(sales, revenue)
    assert Decimal.eq?(gross, revenue)
    assert Decimal.eq?(delivery, "50.40")
    assert Decimal.eq?(supplies, "30.10")
    assert Decimal.eq?(Decimal.add(delivery, supplies), expenses)
    assert Decimal.eq?(Decimal.sub(gross, expenses), operating)
    assert Decimal.eq?(operating, loss)
    assert Decimal.eq?(loss, "-20.25")

    cash =
      api
      |> report_csv("cash_flow", @period)
      |> assert_csv(
        @statement_headers,
        [["Report Type", "Statement of Cash Flows"] | @period_metadata] ++
          [["Reconciled", "true"]]
      )

    assert [
             {"Net Income", "", "", net},
             {"Operating Activities - Working Capital", "1100", "Receivables", receivables},
             {"Net Cash Provided by Operating Activities", "", "", operations},
             {"Net Cash Provided by Investing Activities", "", "", investing},
             {"Financing Activities", "3000", "Capital", capital},
             {"Net Cash Provided by Financing Activities", "", "", financing},
             {"Net Change in Cash", "", "", change},
             {"Beginning Cash", "", "", opening},
             {"Ending Cash", "", "", closing},
             {"Reconciliation Difference", "", "", difference}
           ] = statement_lines(cash)

    assert Decimal.eq?(net, loss)
    assert Decimal.eq?(receivables, -10)
    assert Decimal.eq?(operations, Decimal.add(net, receivables))
    assert Decimal.eq?(investing, 0)
    assert Decimal.eq?(capital, "12.50")
    assert Decimal.eq?(financing, capital)
    assert Decimal.eq?(change, Decimal.add(operations, Decimal.add(investing, financing)))
    assert Decimal.eq?(opening, 100)
    assert Decimal.eq?(closing, Decimal.add(opening, change))
    assert Decimal.eq?(closing, "82.25")
    assert Decimal.eq?(difference, 0)
  end

  defp report_csv(api, report, params) do
    assert %{"report_type" => ^report, "download_url" => url} =
             api |> post("/v1/reports/#{report}/export", params) |> json_response(201)

    build_conn() |> get(url) |> response(200)
  end

  defp statement_lines(rows) do
    Enum.map(rows, fn row ->
      {row["Section"], row["Account Code"], row["Account Name"], amount(row["Amount"])}
    end)
  end

  defp sum(rows, key), do: Enum.reduce(rows, Decimal.new(0), &Decimal.add(amount(&1[key]), &2))

  defp seed_ledger(tenant) do
    for {code, name, type, sub_type} <- [
          {"1000", "Cash", "asset", "bank"},
          {"1100", "Receivables", "asset", "accounts_receivable"},
          {"3000", "Capital", "equity", "owner_equity"},
          {"4000", @sales_name, "revenue", "income"},
          {"5000", "Delivery", "expense", "expense"},
          {"5100", "Supplies", "expense", "expense"}
        ] do
      gl_account!(tenant, %{code: code, name: name, type: type, sub_type: sub_type})
    end

    for {date, debit, credit, value} <- [
          {~D[2025-12-30], "1000", "3000", "90.00"},
          {~D[2025-12-31], "1000", "4000", "10.00"},
          {~D[2026-01-01], "1000", "4000", "50.25"},
          {~D[2026-01-10], "1100", "4000", "10.00"},
          {~D[2026-01-15], "5000", "1000", "50.40"},
          {~D[2026-01-20], "1000", "3000", "12.50"},
          {~D[2026-01-31], "5100", "1000", "30.10"},
          {~D[2026-02-01], "1000", "4000", "900.00"}
        ] do
      amount = Decimal.new(value)

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: date,
          status: :posted,
          lines: [
            %{tenant_id: tenant.id, line_number: 1, account_code: debit, debit_amount: amount},
            %{tenant_id: tenant.id, line_number: 2, account_code: credit, credit_amount: amount}
          ]
        },
        tenant: tenant.id
      )
    end
  end
end

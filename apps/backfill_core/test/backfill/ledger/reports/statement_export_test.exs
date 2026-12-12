# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.StatementExportTest do
  use Backfill.DataCase, async: true

  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.Reports.{BalanceSheet, Export, IncomeStatement}
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    cash = account(tenant, "1000", "Cash", "asset", "bank")
    sales = account(tenant, "4000", "Sales", "revenue", "income")
    %{tenant: tenant, cash: cash, sales: sales}
  end

  describe "balance sheet equity detail" do
    setup %{tenant: tenant} do
      account(tenant, "3000", "Retained Earnings", "equity", "retained_earnings")
      :ok
    end

    test "CSV includes posted equity and each period's earnings exactly once", %{tenant: tenant} do
      report = equity_report(tenant)

      assert equity_csv(tenant, report) == [
               "Equity,3000,Retained Earnings,10",
               "Equity,,Prior Period Earnings,20",
               "Equity,,Net Income,30",
               "Total Equity,,,60"
             ]
    end

    test "PDF itemizes prior earnings within the retained earnings subtotal", %{tenant: tenant} do
      report = equity_report(tenant)

      assert_pdf_rows(tenant, Export.export_balance_sheet_pdf(tenant, report), "EQUITY", [
        "Net Income $30.00 USD",
        "Retained Earnings $10.00 USD",
        "Prior Period Earnings $20.00 USD",
        "Total Retained Earnings $30.00 USD",
        "Total Equity $60.00 USD"
      ])
    end

    test "losses without posted equity stay signed and zero earnings are omitted", %{
      tenant: tenant
    } do
      post(tenant, ~D[2025-12-01], "4000", "1000", 20)
      post(tenant, ~D[2026-02-01], "4000", "1000", 30)

      assert equity_csv(tenant, BalanceSheet.generate(tenant.id, ~D[2026-01-31])) == [
               "Equity,,Prior Period Earnings,-20",
               "Total Equity,,,-20"
             ]

      report = BalanceSheet.generate(tenant.id, ~D[2026-02-28])

      assert equity_csv(tenant, report) == [
               "Equity,,Prior Period Earnings,-20",
               "Equity,,Net Income,-30",
               "Total Equity,,,-50"
             ]

      assert_pdf_rows(tenant, Export.export_balance_sheet_pdf(tenant, report), "EQUITY", [
        "Net Income $-30.00 USD",
        "Prior Period Earnings $-20.00 USD",
        "Total Retained Earnings $-20.00 USD",
        "Total Equity $-50.00 USD"
      ])
    end

    test "no synthetic detail is added when both earnings amounts are zero", %{tenant: tenant} do
      post(tenant, ~D[2026-02-01], "1000", "3000", 10)
      report = BalanceSheet.generate(tenant.id, ~D[2026-02-28])

      assert equity_csv(tenant, report) == [
               "Equity,3000,Retained Earnings,10",
               "Total Equity,,,10"
             ]
    end

    test "a prior loss can offset posted retained earnings completely", %{tenant: tenant} do
      post(tenant, ~D[2025-01-01], "1000", "3000", 10)
      post(tenant, ~D[2025-12-01], "4000", "1000", 10)
      report = BalanceSheet.generate(tenant.id, ~D[2026-02-28])

      assert equity_csv(tenant, report) == [
               "Equity,3000,Retained Earnings,10",
               "Equity,,Prior Period Earnings,-10",
               "Total Equity,,,0"
             ]
    end
  end

  describe "account hierarchies" do
    setup %{tenant: tenant, cash: cash, sales: sales} do
      bank = account(tenant, "1100", "Cash:Bank", "asset", "bank", cash.id)
      account(tenant, "1110", "Cash:Bank:Checking", "asset", "bank", bank.id)
      goods = account(tenant, "4100", "Sales:Goods", "revenue", "income", sales.id)
      account(tenant, "4110", "Sales:Goods:Retail", "revenue", "income", goods.id)

      post(tenant, ~D[2026-02-01], "1000", "4000", 1)
      post(tenant, ~D[2026-02-01], "1100", "4100", 2)
      post(tenant, ~D[2026-02-01], "1110", "4110", 3)

      %{report: IncomeStatement.generate(tenant.id, ~D[2026-02-01], ~D[2026-02-28])}
    end

    test "P&L CSV lists each account's own amount once", %{tenant: tenant, report: report} do
      lines = csv_lines(tenant, Export.export_income_statement(tenant, report))

      assert Enum.filter(
               lines,
               &String.starts_with?(&1, ["Income,", "Total Income,", "Net Income,"])
             ) == [
               "Income,4000,Sales,1",
               "Income,4100,  Goods,2",
               "Income,4110,    Retail,3",
               "Total Income,,,6",
               "Net Income,,,6"
             ]
    end

    test "comparison CSV matches prior amounts at every level", %{tenant: tenant, report: report} do
      post(tenant, ~D[2026-01-01], "1000", "4000", 1)
      post(tenant, ~D[2026-01-01], "1100", "4100", 1)
      post(tenant, ~D[2026-01-01], "1110", "4110", 2)
      prior = IncomeStatement.generate(tenant.id, ~D[2026-01-01], ~D[2026-01-31])
      lines = csv_lines(tenant, Export.export_income_statement(tenant, report, comparison: prior))

      assert Enum.filter(
               lines,
               &String.starts_with?(&1, ["Income,", "Total Income,", "Net Income,"])
             ) == [
               "Income,4000,Sales,1,1,0,0.0%",
               "Income,4100,  Goods,2,1,1,100.0%",
               "Income,4110,    Retail,3,2,1,50.0%",
               "Total Income,,,6,4,2,50.0%",
               "Net Income,,,6,4,2,50.0%"
             ]
    end

    test "P&L PDF separates postings from subtotals at each level", %{
      tenant: tenant,
      report: report
    } do
      assert_pdf_rows(tenant, Export.export_income_statement_pdf(tenant, report), "Income", [
        "Sales $1.00 USD",
        "Goods $2.00 USD",
        "Retail $3.00 USD",
        "Total for Goods $5.00 USD",
        "Total for Sales $6.00 USD",
        "Total Income $6.00 USD"
      ])
    end

    test "balance sheet PDF separates postings from subtotals at each level", %{tenant: tenant} do
      report = BalanceSheet.generate(tenant.id, ~D[2026-02-28])

      assert_pdf_rows(tenant, Export.export_balance_sheet_pdf(tenant, report), "ASSETS", [
        "Cash $1.00 USD",
        "Bank $2.00 USD",
        "Checking $3.00 USD",
        "Total for Bank $5.00 USD",
        "Total for Cash $6.00 USD",
        "Total Bank $6.00 USD",
        "Total Assets $6.00 USD"
      ])
    end
  end

  defp equity_report(tenant) do
    post(tenant, ~D[2025-01-01], "1000", "3000", 10)
    post(tenant, ~D[2025-12-01], "1000", "4000", 20)
    post(tenant, ~D[2026-02-01], "1000", "4000", 30)
    BalanceSheet.generate(tenant.id, ~D[2026-02-28])
  end

  defp equity_csv(tenant, report) do
    tenant
    |> csv_lines(Export.export_balance_sheet(tenant, report))
    |> Enum.filter(&String.starts_with?(&1, ["Equity,", "Total Equity,"]))
  end

  defp csv_lines(tenant, {:ok, id, name}) do
    path = Export.file_path_for_export(tenant.id, id, file_name: name)
    on_exit(fn -> File.rm(path) end)
    path |> File.read!() |> String.split("\n")
  end

  defp assert_pdf_rows(tenant, {:ok, id, name, _download_name}, section, expected) do
    path = Export.pdf_file_path_for_export(tenant.id, id, file_name: name)
    on_exit(fn -> File.rm(path) end)
    assert "%PDF-" <> _ = File.read!(path)

    if pdftotext = System.find_executable("pdftotext") do
      assert {text, 0} = System.cmd(pdftotext, ["-layout", path, "-"])

      rows =
        text
        |> String.replace("−", "-")
        |> String.split("\n")
        |> Enum.map(&String.replace(String.trim(&1), ~r/\s+/, " "))
        |> Enum.drop_while(&(&1 != section))
        |> Enum.filter(&String.ends_with?(&1, " USD"))
        |> Enum.take(length(expected))

      assert rows == expected, text
    end
  end

  defp account(tenant, code, name, type, sub_type, parent_id \\ nil) do
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: code,
        code: code,
        name: name,
        type: type,
        sub_type: sub_type,
        parent_account_id: parent_id,
        active: true
      },
      tenant: tenant.id
    )
  end

  defp post(tenant, date, debit, credit, amount) do
    amount = Decimal.new(amount)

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

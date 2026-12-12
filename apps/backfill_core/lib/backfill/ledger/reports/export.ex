# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Export do
  @moduledoc """
  Export functionality for ledger reports.

  Generates CSV and PDF files for Trial Balance, Income Statement, and Balance Sheet reports.
  Files are written synchronously and a signed download URL is returned.
  """

  alias Backfill.Ledger.Reports.BalanceSheet
  alias Backfill.PDF.BalanceSheetPDF
  alias Backfill.PDF.CashFlowStatementPDF
  alias Backfill.PDF.Filename
  alias Backfill.PDF.Form1099PDF
  alias Backfill.PDF.IncomeStatementPDF
  alias Backfill.PDF.ReconciliationReportPDF

  @default_base_dir "/tmp/exports"

  @doc """
  Exports a trial balance report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_trial_balance(tenant, report) do
    write_report(tenant, "trial_balance", "csv", trial_balance_to_csv(report))
  end

  @doc """
  Exports an income statement report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_income_statement(tenant, report, opts \\ []) do
    write_report(
      tenant,
      "income_statement",
      "csv",
      income_statement_to_csv(report, Keyword.get(opts, :comparison))
    )
  end

  @doc """
  Exports a balance sheet report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_balance_sheet(tenant, report) do
    write_report(tenant, "balance_sheet", "csv", balance_sheet_to_csv(report))
  end

  @doc """
  Exports a cash-flow statement report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_cash_flow_statement(tenant, report) do
    write_report(tenant, "cash_flow_statement", "csv", cash_flow_statement_to_csv(report))
  end

  @doc """
  Exports an AR aging report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_ar_aging(tenant, report) do
    write_report(
      tenant,
      "ar_aging",
      "csv",
      aging_to_csv(report, "AR Aging", "Customer", :customer_name, report.customer_count)
    )
  end

  @doc """
  Exports a revenue collection report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_revenue_collection(tenant, report) do
    write_report(tenant, "revenue_collection", "csv", revenue_collection_to_csv(report))
  end

  @doc """
  Exports an AP aging report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_ap_aging(tenant, report) do
    write_report(
      tenant,
      "ap_aging",
      "csv",
      aging_to_csv(report, "AP Aging", "Vendor", :vendor_name, report.vendor_count)
    )
  end

  @doc """
  Exports a sales tax liability report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_sales_tax_liability(tenant, report) do
    write_report(tenant, "sales_tax_liability", "csv", sales_tax_liability_to_csv(report))
  end

  @doc """
  Exports a Form 1099 report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_form_1099(tenant, report) do
    write_report(tenant, "form_1099", "csv", form_1099_to_csv(report))
  end

  @doc """
  Exports a revenue by customer report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_revenue_by_customer(tenant, report) do
    write_report(tenant, "revenue_by_customer", "csv", revenue_by_customer_to_csv(report))
  end

  @doc """
  Exports a revenue by product report to CSV.

  Returns `{:ok, export_id, file_name}` on success.

  The Phoenix app is responsible for signing and constructing download URLs.
  """
  def export_revenue_by_product(tenant, report) do
    write_report(tenant, "revenue_by_product", "csv", revenue_by_product_to_csv(report))
  end

  @doc """
  Returns the export file path for a given export_id.

  Used by the download controller to locate export files.
  """
  def file_path_for_export(tenant_id, export_id, opts \\ []) do
    file_name = Keyword.get(opts, :file_name)
    file_name = if file_name, do: Path.basename(file_name)
    base_dir = get_base_dir()

    # Try report-specific filenames if no explicit file_name provided
    file_names =
      if file_name do
        [file_name]
      else
        [
          "trial_balance_#{export_id}.csv",
          "income_statement_#{export_id}.csv",
          "balance_sheet_#{export_id}.csv",
          "cash_flow_statement_#{export_id}.csv",
          "ar_aging_#{export_id}.csv",
          "ap_aging_#{export_id}.csv",
          "sales_tax_liability_#{export_id}.csv",
          "form_1099_#{export_id}.csv",
          "revenue_collection_#{export_id}.csv",
          "revenue_by_customer_#{export_id}.csv",
          "revenue_by_product_#{export_id}.csv"
        ]
      end

    file_names
    |> Enum.map(&Path.join([base_dir, tenant_id, &1]))
    |> Enum.find(&File.exists?/1)
  end

  # PDF Exports

  @doc """
  Exports a balance sheet report to PDF.

  Returns `{:ok, export_id, file_name, download_name}` on success.

  ## Options
    * `:company_name` - Company name to display on the report header
  """
  def export_balance_sheet_pdf(tenant, report, opts \\ []) do
    with {:ok, pdf} <- BalanceSheetPDF.generate(report, opts) do
      download_name =
        Filename.build(report.as_of_date, company_name(tenant, opts), "Balance Sheet")

      write_pdf(tenant, "balance_sheet", pdf, download_name)
    end
  end

  @doc """
  Exports an income statement report to PDF.

  Returns `{:ok, export_id, file_name, download_name}` on success.

  ## Options
    * `:company_name` - Company name to display on the report header
  """
  def export_income_statement_pdf(tenant, report, opts \\ []) do
    with {:ok, pdf} <- IncomeStatementPDF.generate(report, opts) do
      download_name = Filename.build(report.end_date, company_name(tenant, opts), "Profit & Loss")
      write_pdf(tenant, "income_statement", pdf, download_name)
    end
  end

  @doc """
  Exports a cash-flow statement report to PDF.

  Returns `{:ok, export_id, file_name, download_name}` on success.

  ## Options
    * `:company_name` - Company name to display on the report header
  """
  def export_cash_flow_statement_pdf(tenant, report, opts \\ []) do
    with {:ok, pdf} <- CashFlowStatementPDF.generate(report, opts) do
      download_name =
        Filename.build(report.end_date, company_name(tenant, opts), "Statement of Cash Flows")

      write_pdf(tenant, "cash_flow_statement", pdf, download_name)
    end
  end

  @doc """
  Exports a reconciliation report to PDF.

  Returns `{:ok, export_id, file_name, download_name}` on success.

  ## Options
    * `:company_name` - Company name to display on the report header
  """
  def export_reconciliation_pdf(tenant, report_data, opts \\ []) do
    with {:ok, pdf} <- ReconciliationReportPDF.generate(report_data, opts) do
      download_name =
        Filename.build(
          report_data.statement_end_date,
          company_name(tenant, opts),
          "Reconciliation",
          report_data.account_name
        )

      write_pdf(tenant, "reconciliation", pdf, download_name)
    end
  end

  @doc """
  Exports a Form 1099 report summary to PDF.

  Returns `{:ok, export_id, file_name, download_name}` on success.

  ## Options
    * `:company_name` - Company name to display on the report header
  """
  def export_form_1099_pdf(tenant, report, opts \\ []) do
    with {:ok, pdf} <- Form1099PDF.generate(report, opts) do
      download_name =
        Filename.build(
          Date.new!(report.year, 12, 31),
          company_name(tenant, opts),
          "Form 1099 Summary"
        )

      write_pdf(tenant, "form_1099", pdf, download_name)
    end
  end

  @doc """
  Returns the export file path for a given export_id (supports both CSV and PDF).

  Used by the download controller to locate export files.
  """
  def pdf_file_path_for_export(tenant_id, export_id, opts \\ []) do
    file_name = Keyword.get(opts, :file_name)
    file_name = if file_name, do: Path.basename(file_name)
    base_dir = get_base_dir()

    # Try PDF filenames
    file_names =
      if file_name do
        [file_name]
      else
        [
          "balance_sheet_#{export_id}.pdf",
          "income_statement_#{export_id}.pdf",
          "cash_flow_statement_#{export_id}.pdf",
          "reconciliation_#{export_id}.pdf",
          "form_1099_#{export_id}.pdf"
        ]
      end

    file_names
    |> Enum.map(&Path.join([base_dir, tenant_id, &1]))
    |> Enum.find(&File.exists?/1)
  end

  # CSV generation

  defp trial_balance_to_csv(report) do
    header = [
      "Account Code",
      "Account Name",
      "Account Type",
      "Debit",
      "Credit",
      "Net Debit",
      "Net Credit"
    ]

    rows =
      Enum.map(report.rows, fn row ->
        [
          row.account_code,
          row.account_name || "",
          row.account_type || "",
          decimal_to_string(row.debit_total),
          decimal_to_string(row.credit_total),
          decimal_to_string(row.net_debit),
          decimal_to_string(row.net_credit)
        ]
      end)

    totals_row = [
      "TOTAL",
      "",
      "",
      decimal_to_string(report.totals.debits),
      decimal_to_string(report.totals.credits),
      "",
      ""
    ]

    metadata_rows = [
      [],
      ["Report Type", "Trial Balance"],
      ["As of Date", Date.to_iso8601(report.as_of_date)],
      ["Balanced", to_string(report.balanced?)]
    ]

    build_csv([header | rows] ++ [totals_row] ++ metadata_rows)
  end

  defp income_statement_to_csv(report, nil) do
    header = ["Section", "Account Code", "Account Name", "Amount"]

    income_rows = flatten_section_rows("Income", report.income.rows)
    income_total = [["Total Income", "", "", decimal_to_string(report.income.total)]]

    cogs_rows = flatten_section_rows("Cost of Goods Sold", report.cogs.rows)

    cogs_total =
      if Enum.empty?(report.cogs.rows),
        do: [],
        else: [["Total COGS", "", "", decimal_to_string(report.cogs.total)]]

    gross_profit = [[], ["Gross Profit", "", "", decimal_to_string(report.gross_profit)]]

    expense_rows = flatten_section_rows("Expenses", report.expenses.rows)
    expense_total = [["Total Expenses", "", "", decimal_to_string(report.expenses.total)]]

    net_operating = [
      [],
      ["Net Operating Income", "", "", decimal_to_string(report.net_operating_income)]
    ]

    other_income_rows = flatten_section_rows("Other Income", report.other_income.rows)

    other_income_total =
      if Enum.empty?(report.other_income.rows),
        do: [],
        else: [["Total Other Income", "", "", decimal_to_string(report.other_income.total)]]

    other_expense_rows = flatten_section_rows("Other Expenses", report.other_expenses.rows)

    other_expense_total =
      if Enum.empty?(report.other_expenses.rows),
        do: [],
        else: [["Total Other Expenses", "", "", decimal_to_string(report.other_expenses.total)]]

    net_other =
      if Enum.empty?(report.other_income.rows) and Enum.empty?(report.other_expenses.rows),
        do: [],
        else: [[], ["Net Other Income", "", "", decimal_to_string(report.net_other_income)]]

    net_income = [[], ["Net Income", "", "", decimal_to_string(report.net_income)]]

    method_label = if report.accounting_method == :cash, do: "Cash", else: "Accrual"

    metadata_rows = [
      [],
      ["Report Type", "Profit & Loss"],
      ["Period Start", Date.to_iso8601(report.start_date)],
      ["Period End", Date.to_iso8601(report.end_date)],
      ["Accounting Method", method_label]
    ]

    all_rows =
      [header] ++
        income_rows ++
        income_total ++
        [[]] ++
        cogs_rows ++
        cogs_total ++
        gross_profit ++
        [[]] ++
        expense_rows ++
        expense_total ++
        net_operating ++
        [[]] ++
        other_income_rows ++
        other_income_total ++
        other_expense_rows ++
        other_expense_total ++
        net_other ++
        net_income ++
        metadata_rows

    build_csv(all_rows)
  end

  defp income_statement_to_csv(report, comparison) do
    comp_map = flatten_report_to_map(comparison)

    header = [
      "Section",
      "Account Code",
      "Account Name",
      "Amount",
      "Prior Period",
      "$ Change",
      "% Change"
    ]

    income_rows = flatten_section_rows_with_comparison("Income", report.income.rows, comp_map)

    income_total = [
      comparison_summary_row(
        "Total Income",
        report.income.total,
        comparison.income.total
      )
    ]

    cogs_rows =
      flatten_section_rows_with_comparison("Cost of Goods Sold", report.cogs.rows, comp_map)

    cogs_total =
      if Enum.empty?(report.cogs.rows),
        do: [],
        else: [comparison_summary_row("Total COGS", report.cogs.total, comparison.cogs.total)]

    gross_profit = [
      [],
      comparison_summary_row("Gross Profit", report.gross_profit, comparison.gross_profit)
    ]

    expense_rows =
      flatten_section_rows_with_comparison("Expenses", report.expenses.rows, comp_map)

    expense_total = [
      comparison_summary_row("Total Expenses", report.expenses.total, comparison.expenses.total)
    ]

    net_operating = [
      [],
      comparison_summary_row(
        "Net Operating Income",
        report.net_operating_income,
        comparison.net_operating_income
      )
    ]

    other_income_rows =
      flatten_section_rows_with_comparison("Other Income", report.other_income.rows, comp_map)

    other_income_total =
      if Enum.empty?(report.other_income.rows),
        do: [],
        else: [
          comparison_summary_row(
            "Total Other Income",
            report.other_income.total,
            comparison.other_income.total
          )
        ]

    other_expense_rows =
      flatten_section_rows_with_comparison("Other Expenses", report.other_expenses.rows, comp_map)

    other_expense_total =
      if Enum.empty?(report.other_expenses.rows),
        do: [],
        else: [
          comparison_summary_row(
            "Total Other Expenses",
            report.other_expenses.total,
            comparison.other_expenses.total
          )
        ]

    net_other =
      if Enum.empty?(report.other_income.rows) and Enum.empty?(report.other_expenses.rows),
        do: [],
        else: [
          [],
          comparison_summary_row(
            "Net Other Income",
            report.net_other_income,
            comparison.net_other_income
          )
        ]

    net_income = [
      [],
      comparison_summary_row("Net Income", report.net_income, comparison.net_income)
    ]

    method_label = if report.accounting_method == :cash, do: "Cash", else: "Accrual"

    metadata_rows = [
      [],
      ["Report Type", "Profit & Loss (Comparison)"],
      ["Period Start", Date.to_iso8601(report.start_date)],
      ["Period End", Date.to_iso8601(report.end_date)],
      ["Comparison Period Start", Date.to_iso8601(comparison.start_date)],
      ["Comparison Period End", Date.to_iso8601(comparison.end_date)],
      ["Accounting Method", method_label]
    ]

    all_rows =
      [header] ++
        income_rows ++
        income_total ++
        [[]] ++
        cogs_rows ++
        cogs_total ++
        gross_profit ++
        [[]] ++
        expense_rows ++
        expense_total ++
        net_operating ++
        [[]] ++
        other_income_rows ++
        other_income_total ++
        other_expense_rows ++
        other_expense_total ++
        net_other ++
        net_income ++
        metadata_rows

    build_csv(all_rows)
  end

  defp flatten_section_rows(_section, []), do: []

  defp flatten_section_rows(section, rows) do
    Enum.flat_map(rows, fn row ->
      parent = [section, row.account_code, row.account_name || "", decimal_to_string(row.amount)]

      children =
        Map.get(row, :children, [])
        |> Enum.map(fn child ->
          name = Map.get(child, :display_name, child.account_name) || ""
          [section, child.account_code, "  " <> name, decimal_to_string(child.amount)]
        end)

      [parent | children]
    end)
  end

  defp balance_sheet_to_csv(report) do
    header = ["Section", "Account Code", "Account Name", "Balance"]

    asset_rows =
      Enum.map(report.assets, fn row ->
        ["Assets", row.account_code, row.account_name || "", decimal_to_string(row.balance)]
      end)

    asset_total = [["Total Assets", "", "", decimal_to_string(report.total_assets)]]

    liability_rows =
      Enum.map(report.liabilities, fn row ->
        ["Liabilities", row.account_code, row.account_name || "", decimal_to_string(row.balance)]
      end)

    liability_total = [["Total Liabilities", "", "", decimal_to_string(report.total_liabilities)]]

    equity_rows =
      Enum.map(report.equity ++ BalanceSheet.earnings_rows(report), fn row ->
        ["Equity", row.account_code, row.account_name || "", decimal_to_string(row.balance)]
      end)

    equity_total = [["Total Equity", "", "", decimal_to_string(report.total_equity)]]

    liabilities_plus_equity = Decimal.add(report.total_liabilities, report.total_equity)

    totals = [
      [],
      ["Total Liabilities + Equity", "", "", decimal_to_string(liabilities_plus_equity)]
    ]

    metadata_rows = [
      [],
      ["Report Type", "Balance Sheet"],
      ["As of Date", Date.to_iso8601(report.as_of_date)],
      ["Balanced (A = L + E)", to_string(report.balanced?)]
    ]

    all_rows =
      [header] ++
        asset_rows ++
        asset_total ++
        [[]] ++
        liability_rows ++
        liability_total ++
        [[]] ++
        equity_rows ++
        equity_total ++
        totals ++
        metadata_rows

    build_csv(all_rows)
  end

  defp cash_flow_statement_to_csv(report) do
    header = ["Section", "Account Code", "Account Name", "Amount"]

    net_income = [["Net Income", "", "", decimal_to_string(report.net_income)]]

    adjustments =
      flatten_cash_flow_rows(
        "Operating Activities - Non-Cash Adjustments",
        report.operating.adjustments
      )

    working_capital =
      flatten_cash_flow_rows(
        "Operating Activities - Working Capital",
        report.operating.working_capital
      )

    operating_total = [
      [],
      [
        "Net Cash Provided by Operating Activities",
        "",
        "",
        decimal_to_string(report.operating.total)
      ]
    ]

    investing_rows = flatten_cash_flow_rows("Investing Activities", report.investing.rows)

    investing_total = [
      [],
      [
        "Net Cash Provided by Investing Activities",
        "",
        "",
        decimal_to_string(report.investing.total)
      ]
    ]

    financing_rows = flatten_cash_flow_rows("Financing Activities", report.financing.rows)

    financing_total = [
      [],
      [
        "Net Cash Provided by Financing Activities",
        "",
        "",
        decimal_to_string(report.financing.total)
      ]
    ]

    reconciliation_rows = [
      [],
      ["Net Change in Cash", "", "", decimal_to_string(report.net_change_in_cash)],
      ["Beginning Cash", "", "", decimal_to_string(report.beginning_cash)],
      ["Ending Cash", "", "", decimal_to_string(report.ending_cash)],
      [
        "Reconciliation Difference",
        "",
        "",
        decimal_to_string(report.reconciliation_difference)
      ]
    ]

    method_label = if report.accounting_method == :cash, do: "Cash", else: "Accrual"

    metadata_rows = [
      [],
      ["Report Type", "Statement of Cash Flows"],
      ["Period Start", Date.to_iso8601(report.start_date)],
      ["Period End", Date.to_iso8601(report.end_date)],
      ["Accounting Method", method_label],
      ["Reconciled", to_string(report.reconciled?)]
    ]

    all_rows =
      [header] ++
        net_income ++
        adjustments ++
        working_capital ++
        operating_total ++
        investing_rows ++
        investing_total ++
        financing_rows ++
        financing_total ++
        reconciliation_rows ++
        metadata_rows

    build_csv(all_rows)
  end

  defp flatten_cash_flow_rows(_section, []), do: []

  defp flatten_cash_flow_rows(section, rows) do
    Enum.map(rows, fn row ->
      [
        section,
        row.account_code,
        row.account_name || "",
        decimal_to_string(row.amount)
      ]
    end)
  end

  defp aging_to_csv(report, title, party, name_field, count) do
    header = [
      party,
      "Currency",
      "Current",
      "1-30 Days",
      "31-60 Days",
      "61-90 Days",
      "90+ Days",
      "Total"
    ]

    rows =
      Enum.map(report.rows, fn row ->
        [
          Map.fetch!(row, name_field),
          row.currency,
          decimal_to_string(row.current),
          decimal_to_string(row.days_1_30),
          decimal_to_string(row.days_31_60),
          decimal_to_string(row.days_61_90),
          decimal_to_string(row.days_90_plus),
          decimal_to_string(row.total)
        ]
      end)

    totals_rows =
      report.totals_by_currency
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {currency, totals} ->
        [
          "TOTAL",
          currency,
          decimal_to_string(totals.total_current),
          decimal_to_string(totals.total_1_30),
          decimal_to_string(totals.total_31_60),
          decimal_to_string(totals.total_61_90),
          decimal_to_string(totals.total_90_plus),
          decimal_to_string(totals.total_outstanding)
        ]
      end)

    metadata_rows = [
      [],
      ["Report Type", title],
      ["As of Date", Date.to_iso8601(report.as_of_date)],
      ["Historical Balances Complete", to_string(Map.get(report, :historical_complete?, false))],
      [
        "Documents Without Complete History",
        to_string(Map.get(report, :legacy_document_count, 0))
      ],
      [
        "Historical Balance Note",
        if(Map.get(report, :historical_complete?, false),
          do: "Balances reconstructed at the selected date",
          else:
            "Documents without complete history use current balances and may omit amounts outstanding on the selected date"
        )
      ],
      ["Functional Currency", report.functional_currency],
      [
        "Functional Total Outstanding",
        decimal_to_string_or_blank(report.functional_total_outstanding)
      ],
      ["Functional Total Complete", to_string(report.functional_totals_complete?)],
      ["#{party} Count", to_string(count)]
    ]

    build_csv([header | rows] ++ totals_rows ++ metadata_rows)
  end

  defp revenue_collection_to_csv(report) do
    header = [
      "Customer",
      "Invoiced",
      "Received",
      "Outstanding",
      "Collection Rate %",
      "Avg Days to Pay",
      "On-Time %"
    ]

    rows =
      Enum.map(report.rows, fn row ->
        [
          row.customer_name,
          decimal_to_string(row.total_invoiced),
          decimal_to_string(row.total_received),
          decimal_to_string(row.outstanding),
          format_pct(row.collection_rate),
          format_days(row.avg_days_to_pay),
          format_pct(row.on_time_pct)
        ]
      end)

    totals_row = [
      "TOTAL",
      decimal_to_string(report.total_expected),
      decimal_to_string(report.total_received),
      decimal_to_string(report.total_outstanding),
      format_pct(report.collection_rate),
      format_days(report.avg_days_to_pay),
      format_pct(report.on_time_pct)
    ]

    metadata_rows = [
      [],
      ["Report Type", "Revenue Collection"],
      ["Reporting Currency", report.reporting_currency],
      ["Period Start", Date.to_iso8601(report.start_date)],
      ["Period End", Date.to_iso8601(report.end_date)],
      ["Total Expected", decimal_to_string(report.total_expected)],
      ["Total Received", decimal_to_string(report.total_received)],
      ["Customer Count", to_string(report.customer_count)]
    ]

    build_csv([header | rows] ++ [totals_row] ++ metadata_rows)
  end

  defp revenue_by_customer_to_csv(report) do
    header = [
      "Customer",
      "Email",
      "Invoice Count",
      "Total Revenue",
      "% of Total"
    ]

    rows =
      Enum.map(report.rows, fn row ->
        [
          row.customer_name,
          row.customer_email || "",
          to_string(row.invoice_count),
          decimal_to_string(row.total_revenue),
          format_pct(row.pct_of_total)
        ]
      end)

    totals_row = [
      "TOTAL",
      "",
      to_string(Enum.reduce(report.rows, 0, &(&1.invoice_count + &2))),
      decimal_to_string(report.total_revenue),
      "100.0"
    ]

    metadata_rows = [
      [],
      ["Report Type", "Revenue by Customer"],
      ["Reporting Currency", report.reporting_currency],
      ["Period Start", Date.to_iso8601(report.start_date)],
      ["Period End", Date.to_iso8601(report.end_date)],
      ["Total Revenue", decimal_to_string(report.total_revenue)],
      ["Customer Count", to_string(report.customer_count)]
    ]

    build_csv([header | rows] ++ [totals_row] ++ metadata_rows)
  end

  defp revenue_by_product_to_csv(report) do
    header = [
      "Product/Service",
      "Qty Sold",
      "Total Revenue",
      "Avg Unit Price",
      "% of Total"
    ]

    rows =
      Enum.map(report.rows, fn row ->
        [
          row.product_name,
          decimal_to_string(row.total_quantity),
          decimal_to_string(row.total_revenue),
          decimal_to_string(row.avg_unit_price),
          format_pct(row.pct_of_total)
        ]
      end)

    totals_row = [
      "TOTAL",
      decimal_to_string(
        Enum.reduce(
          report.rows,
          Decimal.new(0),
          &Decimal.add(ensure_decimal(&1.total_quantity), &2)
        )
      ),
      decimal_to_string(report.total_revenue),
      "",
      "100.0"
    ]

    metadata_rows = [
      [],
      ["Report Type", "Revenue by Product"],
      ["Reporting Currency", report.reporting_currency],
      ["Period Start", Date.to_iso8601(report.start_date)],
      ["Period End", Date.to_iso8601(report.end_date)],
      ["Total Revenue", decimal_to_string(report.total_revenue)],
      ["Product Count", to_string(report.product_count)]
    ]

    build_csv([header | rows] ++ [totals_row] ++ metadata_rows)
  end

  defp ensure_decimal(%Decimal{} = d), do: d
  defp ensure_decimal(nil), do: Decimal.new(0)
  defp ensure_decimal(other), do: Decimal.new(other)

  defp format_pct(nil), do: ""
  defp format_pct(val) when is_float(val), do: :erlang.float_to_binary(val, decimals: 1)
  defp format_pct(val), do: to_string(val)

  defp format_days(nil), do: ""
  defp format_days(val) when is_float(val), do: :erlang.float_to_binary(val, decimals: 1)
  defp format_days(val), do: to_string(val)

  defp sales_tax_liability_to_csv(report) do
    header = ["Jurisdiction", "Agency", "Taxable Sales", "Tax Collected", "Documents"]

    rows =
      Enum.map(report.rows, fn row ->
        [
          row.jurisdiction,
          row.agency,
          decimal_to_string_or_blank(row.taxable_sales),
          decimal_to_string(row.tax_collected),
          to_string(row.document_count)
        ]
      end)

    totals_row = [
      "TOTAL",
      "",
      decimal_to_string_or_blank(report.total_taxable_sales),
      decimal_to_string(report.total_tax_collected),
      ""
    ]

    metadata_rows = [
      [],
      ["Report Type", "Sales Tax Liability"],
      ["Period Start", Date.to_iso8601(report.start_date)],
      ["Period End", Date.to_iso8601(report.end_date)],
      ["Group Count", to_string(report.group_count)]
    ]

    build_csv([header | rows] ++ [totals_row] ++ metadata_rows)
  end

  defp form_1099_to_csv(report) do
    header = [
      "Vendor",
      "TIN",
      "TIN Type",
      "1099-NEC",
      "1099-MISC",
      "Total",
      "Meets Threshold?",
      "W-9 On File?",
      "Exceptions"
    ]

    rows =
      Enum.map(report.rows, fn row ->
        [
          row.vendor_name,
          tin_for_export(row),
          tin_type_for_export(row.tin_type),
          decimal_to_string(row.nec_total),
          decimal_to_string(row.misc_total),
          decimal_to_string(row.total),
          yes_no(row.meets_threshold?),
          yes_no(row.has_w9?),
          row.exceptions |> Enum.map_join("; ", &form_1099_exception_label/1)
        ]
      end)

    totals_row = [
      "TOTAL",
      "",
      "",
      decimal_to_string(report.totals.nec),
      decimal_to_string(report.totals.misc),
      decimal_to_string(report.totals.grand),
      "",
      "",
      ""
    ]

    metadata_rows = [
      [],
      ["Report Type", "Form 1099"],
      ["Reporting Currency", report.reporting_currency],
      ["Year", to_string(report.year)],
      ["Threshold", decimal_to_string(report.threshold)],
      ["Filable Vendors", to_string(report.totals.filable_vendor_count)],
      ["Below Threshold Vendors", to_string(report.totals.below_threshold_count)],
      ["Exception Vendors", to_string(report.totals.exception_count)]
    ]

    exception_rows =
      if report.exceptions == [] do
        [["No exceptions"]]
      else
        [
          ["Vendor", "Total", "Reasons"]
          | Enum.map(report.exceptions, fn row ->
              [
                row.vendor_name,
                decimal_to_string(row.total),
                row.exceptions |> Enum.map_join("; ", &form_1099_exception_label/1)
              ]
            end)
        ]
      end

    build_csv(
      [header | rows] ++ [totals_row] ++ metadata_rows ++ [[], ["Exceptions"]] ++ exception_rows
    )
  end

  defp tin_for_export(row) do
    case row.tax_id_number do
      value when is_binary(value) and value != "" -> value
      _ -> row.tin || ""
    end
  end

  defp tin_type_for_export(:ssn), do: "SSN"
  defp tin_type_for_export(:ein), do: "EIN"
  defp tin_type_for_export(type) when is_binary(type), do: String.upcase(type)
  defp tin_type_for_export(_), do: ""

  defp yes_no(true), do: "Yes"
  defp yes_no(false), do: "No"
  defp yes_no(_), do: ""

  defp form_1099_exception_label(:missing_tin), do: "Missing TIN"
  defp form_1099_exception_label(:ambiguous_tin_type), do: "Ambiguous TIN type"
  defp form_1099_exception_label(:missing_recipient_name), do: "Missing recipient name"
  defp form_1099_exception_label(:missing_address), do: "Missing address"
  defp form_1099_exception_label(:missing_w9), do: "Missing W-9"

  defp form_1099_exception_label(reason) do
    reason |> to_string() |> String.replace("_", " ")
  end

  defp flatten_section_rows_with_comparison(_section, [], _comp_map), do: []

  defp flatten_section_rows_with_comparison(section, rows, comp_map) do
    Enum.flat_map(rows, fn row ->
      comp_amount = get_comp_amount(comp_map, row.account_id)

      parent =
        comparison_row(section, row.account_code, row.account_name || "", row.amount, comp_amount)

      children =
        Map.get(row, :children, [])
        |> Enum.map(fn child ->
          child_comp = get_comp_amount(comp_map, child.account_id)
          name = Map.get(child, :display_name, child.account_name) || ""
          comparison_row(section, child.account_code, "  " <> name, child.amount, child_comp)
        end)

      [parent | children]
    end)
  end

  defp comparison_row(section, code, name, current, comp) do
    current = current || Decimal.new(0)
    comp = comp || Decimal.new(0)
    change = Decimal.sub(current, comp)

    pct =
      if Decimal.eq?(comp, 0) do
        ""
      else
        comp
        |> then(&Decimal.div(change, &1))
        |> Decimal.mult(100)
        |> Decimal.round(1)
        |> Decimal.to_string()
        |> Kernel.<>("%")
      end

    [
      section,
      code,
      name,
      decimal_to_string(current),
      decimal_to_string(comp),
      decimal_to_string(change),
      pct
    ]
  end

  defp comparison_summary_row(label, current, comp) do
    current = current || Decimal.new(0)
    comp = comp || Decimal.new(0)
    change = Decimal.sub(current, comp)

    pct =
      if Decimal.eq?(comp, 0) do
        ""
      else
        comp
        |> then(&Decimal.div(change, &1))
        |> Decimal.mult(100)
        |> Decimal.round(1)
        |> Decimal.to_string()
        |> Kernel.<>("%")
      end

    [
      label,
      "",
      "",
      decimal_to_string(current),
      decimal_to_string(comp),
      decimal_to_string(change),
      pct
    ]
  end

  defp flatten_report_to_map(report) do
    sections = [
      report.income.rows,
      report.cogs.rows,
      report.expenses.rows,
      report.other_income.rows,
      report.other_expenses.rows
    ]

    Enum.reduce(sections, %{}, fn rows, acc ->
      flatten_rows_to_map(rows, acc)
    end)
  end

  defp flatten_rows_to_map(rows, acc) do
    Enum.reduce(rows, acc, fn row, inner_acc ->
      inner_acc = Map.put(inner_acc, row.account_id, row)
      flatten_rows_to_map(Map.get(row, :children, []), inner_acc)
    end)
  end

  defp get_comp_amount(comp_map, account_id) do
    case Map.get(comp_map, account_id) do
      nil -> Decimal.new(0)
      node -> Map.get(node, :amount, Map.get(node, :balance, Decimal.new(0)))
    end
  end

  # Helpers

  defp resolve_tenant_id(%{id: id}) when is_binary(id), do: id
  defp resolve_tenant_id(id) when is_binary(id), do: id

  defp get_base_dir do
    Application.get_env(:backfill_core, :csv_export_base_dir) || @default_base_dir
  end

  defp company_name(%{name: name}, opts), do: Keyword.get(opts, :company_name, name)
  defp company_name(_tenant_id, opts), do: Keyword.get(opts, :company_name)

  defp write_pdf(tenant, report_name, pdf, download_name) do
    {:ok, export_id, file_name} = write_report(tenant, report_name, "pdf", pdf)
    {:ok, export_id, file_name, download_name}
  end

  defp write_report(tenant, report_name, extension, content) do
    export_id = Ecto.UUID.generate()
    file_name = "#{report_name}_#{export_id}.#{extension}"
    path = Path.join([get_base_dir(), resolve_tenant_id(tenant), file_name])
    write_export_file!(path, content)
    {:ok, export_id, file_name}
  end

  defp write_export_file!(file_path, content) do
    dir = Path.dirname(file_path)
    File.mkdir_p!(dir)
    File.write!(file_path, content)
  end

  defp build_csv(rows) do
    Enum.map_join(rows, "\n", &Backfill.Csv.encode_row/1)
  end

  defp decimal_to_string(nil), do: "0"
  defp decimal_to_string(%Decimal{} = d), do: d
  defp decimal_to_string(other), do: to_string(other)

  defp decimal_to_string_or_blank(nil), do: ""
  defp decimal_to_string_or_blank(value), do: decimal_to_string(value)
end

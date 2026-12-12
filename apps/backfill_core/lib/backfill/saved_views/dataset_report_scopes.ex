# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetReportScopes do
  @moduledoc false

  alias Backfill.Ledger.Reports.BalanceSheet
  alias Backfill.Ledger.Reports.DimensionFilter
  alias Backfill.Ledger.Reports.IncomeStatement
  alias Backfill.Ledger.Reports.TrialBalance

  def execute_trial_balance(filters, tenant_id) do
    filters = Map.put_new(filters, "as_of_date", filters["as_of"])

    with {:ok, as_of_date} <- parse_required_date(filters, "as_of_date", :as_of_date_required) do
      dimensions = DimensionFilter.extract_dimension_params(filters)

      # A dimension can select just one side of a balanced entry.
      report =
        TrialBalance.generate(tenant_id, as_of_date,
          dimensions: dimensions,
          assert_balanced?: map_size(dimensions) == 0
        )

      rows =
        Enum.map(report.rows, fn acct ->
          %{
            account_code: acct.account_code,
            account_name: acct.account_name,
            account_type: to_string(acct.account_type),
            debit_balance: decimal_to_string(acct.net_debit),
            credit_balance: decimal_to_string(acct.net_credit)
          }
        end)

      {:ok,
       %{
         rows: rows,
         total_count: length(rows),
         as_of_date: report.as_of_date,
         balanced: report.balanced?
       }}
    end
  end

  def execute_income_statement(filters, tenant_id) do
    with {:ok, start_date, end_date} <- parse_required_date_range(filters) do
      report = IncomeStatement.generate(tenant_id, start_date, end_date)
      rows = flatten_income_statement_report(report)
      {:ok, %{rows: rows, total_count: length(rows)}}
    end
  end

  def execute_balance_sheet(filters, tenant_id) do
    with {:ok, as_of_date} <- parse_required_date(filters, "as_of_date", :as_of_date_required) do
      report = BalanceSheet.generate(tenant_id, as_of_date)
      rows = flatten_balance_sheet_report(report)
      {:ok, %{rows: rows, total_count: length(rows)}}
    end
  end

  defp parse_required_date(filters, key, missing_error) do
    case Map.get(filters, key) do
      nil -> {:error, missing_error}
      value when is_binary(value) -> parse_date(value)
      _ -> {:error, :invalid_date}
    end
  end

  defp parse_date(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      {:error, _} -> {:error, :invalid_date}
    end
  end

  defp parse_required_date_range(filters) do
    with {:ok, start_date} <- parse_required_date(filters, "start_date", :date_range_required),
         {:ok, end_date} <- parse_required_date(filters, "end_date", :date_range_required) do
      case IncomeStatement.validate_range(start_date, end_date) do
        :ok -> {:ok, start_date, end_date}
        {:error, _} -> {:error, :invalid_date_range}
      end
    end
  end

  defp flatten_income_statement_report(report) do
    rows =
      [
        {"Revenue", report.income},
        {"Cost of Goods Sold", report.cogs},
        {"Expenses", report.expenses},
        {"Other Income", report.other_income},
        {"Other Expenses", report.other_expenses}
      ]
      |> Enum.flat_map(fn {section, group} -> income_rows(section, group.rows) end)

    revenue = Decimal.add(report.income.total, report.other_income.total)

    expenses =
      report.expenses.total
      |> Decimal.add(report.cogs.total)
      |> Decimal.add(report.other_expenses.total)

    summary_rows = [
      income_row("Summary", "", "Total Revenue", revenue),
      income_row("Summary", "", "Total Expenses", expenses),
      income_row("Summary", "", "Net Income", report.net_income)
    ]

    rows ++ summary_rows
  end

  defp income_rows(section, accounts) do
    Enum.flat_map(accounts, fn account ->
      row = income_row(section, account.account_code, account.account_name, account.amount)
      [row | income_rows(section, account.children)]
    end)
  end

  defp income_row(section, code, name, amount) do
    %{section: section, account_code: code, account_name: name, amount: decimal_to_string(amount)}
  end

  defp flatten_balance_sheet_report(report) do
    asset_rows =
      Enum.map(report.assets, fn acct ->
        %{
          section: "Assets",
          account_code: acct.account_code,
          account_name: acct.account_name,
          balance: decimal_to_string(acct.balance)
        }
      end)

    liability_rows =
      Enum.map(report.liabilities, fn acct ->
        %{
          section: "Liabilities",
          account_code: acct.account_code,
          account_name: acct.account_name,
          balance: decimal_to_string(acct.balance)
        }
      end)

    equity_rows =
      Enum.map(report.equity, fn acct ->
        %{
          section: "Equity",
          account_code: acct.account_code,
          account_name: acct.account_name,
          balance: decimal_to_string(acct.balance)
        }
      end)

    # The retained earnings section also includes posted balances already in equity_rows.
    earnings_rows =
      for {name, amount} <- [
            {"Prior Period Earnings", report.prior_earnings},
            {"Net Income", report.net_income}
          ],
          not Decimal.eq?(amount, Decimal.new(0)) do
        %{
          section: "Equity",
          account_code: "",
          account_name: name,
          balance: decimal_to_string(amount)
        }
      end

    summary_rows = [
      %{
        section: "Summary",
        account_code: "",
        account_name: "Total Assets",
        balance: decimal_to_string(report.total_assets)
      },
      %{
        section: "Summary",
        account_code: "",
        account_name: "Total Liabilities",
        balance: decimal_to_string(report.total_liabilities)
      },
      %{
        section: "Summary",
        account_code: "",
        account_name: "Total Equity",
        balance: decimal_to_string(report.total_equity)
      }
    ]

    asset_rows ++ liability_rows ++ equity_rows ++ earnings_rows ++ summary_rows
  end

  defp decimal_to_string(nil), do: ""
  defp decimal_to_string(%Decimal{} = d), do: Decimal.to_string(d)
  defp decimal_to_string(value), do: to_string(value)
end

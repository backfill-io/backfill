# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PrivateSummary.Reports do
  @moduledoc "Aggregate metrics from the same ledger calculations as detailed reports."

  alias Backfill.Ledger.Reports.{
    BalanceSheet,
    CashFlowClassificationError,
    CashFlowStatement,
    IncomeStatement,
    TrialBalance
  }

  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.PrivateSummary, as: Summary

  def fetch(actor, client, report, params) do
    with :ok <- Summary.authorize(actor, client, "reports:summary"),
         "accrual" <- Map.get(params, "method", "accrual"),
         {:ok, data} <- generate(actor.tenant.id, report, params) do
      {:ok,
       Map.merge(data, %{
         object: "report_summary",
         report_type: Atom.to_string(report),
         functional_currency: Summary.currency(actor.tenant.functional_currency)
       })}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid}
    end
  rescue
    # These errors can contain record IDs and imported account labels.
    _ in [ArgumentError, CashFlowClassificationError, UnresolvedCurrencyError] ->
      {:error, :unavailable}
  end

  defp generate(tenant, report, params) when report in [:trial_balance, :balance_sheet] do
    with :ok <- Summary.only(params, ~w(as_of_date method)),
         {:ok, date} <- Summary.date(params["as_of_date"]) do
      {:ok, Map.put(balance(tenant, report, date), :as_of_date, Date.to_iso8601(date))}
    end
  end

  defp generate(tenant, report, params) when report in [:cash_flow, :income_statement] do
    with :ok <- Summary.only(params, ~w(start_date end_date method)),
         {:ok, first, last} <- Summary.range(params) do
      {:ok,
       %{
         start_date: Date.to_iso8601(first),
         end_date: Date.to_iso8601(last),
         accounting_method: "accrual",
         metrics: flows(tenant, report, first, last)
       }}
    end
  end

  defp generate(_, _, _), do: {:error, :invalid}

  defp balance(tenant, :trial_balance, date) do
    report = TrialBalance.generate(tenant, date, assert_balanced?: false)

    %{
      metrics: %{
        debits: Summary.amount(report.totals.debits),
        credits: Summary.amount(report.totals.credits),
        balanced: report.balanced?
      }
    }
  end

  defp balance(tenant, :balance_sheet, date) do
    report = BalanceSheet.generate(tenant, date, assert_balanced?: false)

    %{
      accounting_method: "accrual",
      metrics: %{
        total_assets: Summary.amount(report.total_assets),
        total_liabilities: Summary.amount(report.total_liabilities),
        total_equity: Summary.amount(report.total_equity),
        balanced: report.balanced?
      }
    }
  end

  defp flows(tenant, :income_statement, first, last) do
    report = IncomeStatement.generate(tenant, first, last)

    %{
      income: Summary.amount(report.income.total),
      cogs: Summary.amount(report.cogs.total),
      gross_profit: Summary.amount(report.gross_profit),
      expenses: Summary.amount(report.expenses.total),
      net_operating_income: Summary.amount(report.net_operating_income),
      other_income: Summary.amount(report.other_income.total),
      other_expenses: Summary.amount(report.other_expenses.total),
      net_other_income: Summary.amount(report.net_other_income),
      net_income: Summary.amount(report.net_income)
    }
  end

  defp flows(tenant, :cash_flow, first, last) do
    report = CashFlowStatement.generate(tenant, first, last, assert_reconciled?: false)

    %{
      net_income: Summary.amount(report.net_income),
      operating: Summary.amount(report.operating.total),
      investing: Summary.amount(report.investing.total),
      financing: Summary.amount(report.financing.total),
      net_change_in_cash: Summary.amount(report.net_change_in_cash),
      beginning_cash: Summary.amount(report.beginning_cash),
      ending_cash: Summary.amount(report.ending_cash),
      actual_change_in_cash: Summary.amount(report.actual_change_in_cash),
      reconciliation_difference: Summary.amount(report.reconciliation_difference),
      reconciled: report.reconciled?
    }
  end
end

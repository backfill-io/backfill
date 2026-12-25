# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.ControllerHelperProliferation

defmodule BackfillWeb.Api.ReportsController do
  @moduledoc """
  API controller for ledger reports.

  Provides JSON API endpoints for Trial Balance, Income Statement, Balance Sheet,
  and Statement of Cash Flows reports.
  All endpoints require API authentication via a Bearer API token.

  ## Dimension Filtering

  All report endpoints support dimension filtering via query parameters:

    - `dimensions[class]=value` - Filter by class dimension
    - `dimensions[location]=value` - Filter by location dimension
    - Any custom dimension key-value pairs

  Example: `/v1/reports/income_statement?start_date=2026-01-01&end_date=2026-01-31&dimensions[location]=us-west`
  """
  use BackfillWeb, :controller

  plug(BackfillWeb.Plugs.RequireScope, scope: "reports:read")
  plug(:require_accrual_method)

  plug(BackfillWeb.Plugs.Idempotency)

  alias Backfill.Ledger.Reports.{
    BalanceSheet,
    CashFlowClassificationError,
    CashFlowStatement,
    DimensionFilter,
    Export,
    IncomeStatement,
    TrialBalance
  }

  alias Backfill.Ledger.UnresolvedCurrencyError
  alias BackfillWeb.Api.FallbackController
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads

  action_fallback(BackfillWeb.Api.FallbackController)

  # Every report, comparison and export refuses a total that would leave entries out.
  def action(conn, _opts) do
    apply(__MODULE__, action_name(conn), [conn, conn.params])
  rescue
    error in UnresolvedCurrencyError ->
      {:error, {:invalid_payload, %{currency: Exception.message(error)}}}
  end

  @doc """
  GET /v1/reports/trial_balance

  Query params:
    - as_of_date (required): Date in ISO format (YYYY-MM-DD)
    - comparative_as_of_date (optional): Comparison date
    - dimensions[key]=value (optional): Filter by dimension key-value pairs

  Returns trial balance with account rows, totals, and balanced status.
  """
  def trial_balance(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_trial_balance(tenant.id, params) do
      conn
      |> put_status(:ok)
      |> json(serialize_trial_balance(report, tenant.functional_currency))
    end
  end

  @doc """
  GET /v1/reports/income_statement

  Query params:
    - start_date (required): Start date in ISO format
    - end_date (required): End date in ISO format
    - comparative_start_date (optional): Comparison start date
    - comparative_end_date (optional): Comparison end date

  Returns income statement with revenue, expenses, and net income.
  """
  def income_statement(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_income_statement(tenant.id, params) do
      conn
      |> put_status(:ok)
      |> json(serialize_income_statement(report))
    end
  end

  @doc """
  GET /v1/reports/balance_sheet

  Query params:
    - as_of_date (required): Date in ISO format
    - comparative_as_of_date (optional): Comparison date

  Returns balance sheet with assets, liabilities, equity, and balanced status.
  """
  def balance_sheet(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_balance_sheet(tenant.id, params) do
      conn
      |> put_status(:ok)
      |> json(serialize_balance_sheet(report))
    end
  end

  @doc """
  GET /v1/reports/cash_flow

  Query params:
    - start_date: Start date in ISO format
    - end_date: End date in ISO format
    - comparative_start_date (optional): Comparison start date
    - comparative_end_date (optional): Comparison end date

  Returns an indirect-method statement of cash flows with reconciliation status.
  """
  def cash_flow(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_cash_flow(tenant.id, params) do
      conn
      |> put_status(:ok)
      |> json(serialize_cash_flow(report))
    end
  end

  @doc """
  POST /v1/reports/trial_balance/export

  Enqueues a CSV export for the trial balance report.
  Same query params as trial_balance endpoint.

  Returns export_id and download_url.
  """
  def export_trial_balance(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_trial_balance(tenant.id, params),
         {:ok, export_id, file_name} <- Export.export_trial_balance(tenant, report) do
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "download_url" => download_url,
        "report_type" => "trial_balance"
      })
    end
  end

  @doc """
  POST /v1/reports/income_statement/export

  Enqueues a CSV export for the income statement report.
  Same query params as income_statement endpoint.

  Returns export_id and download_url.
  """
  def export_income_statement(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_income_statement(tenant.id, params),
         {:ok, export_id, file_name} <- Export.export_income_statement(tenant, report) do
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "download_url" => download_url,
        "report_type" => "income_statement"
      })
    end
  end

  @doc """
  POST /v1/reports/balance_sheet/export

  Enqueues a CSV export for the balance sheet report.
  Same query params as balance_sheet endpoint.

  Returns export_id and download_url.
  """
  def export_balance_sheet(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_balance_sheet(tenant.id, params),
         {:ok, export_id, file_name} <- Export.export_balance_sheet(tenant, report) do
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "download_url" => download_url,
        "report_type" => "balance_sheet"
      })
    end
  end

  @doc """
  POST /v1/reports/cash_flow/export

  Enqueues a CSV export for the cash-flow statement report.
  Same query params as cash_flow endpoint.

  Returns export_id and download_url.
  """
  def export_cash_flow(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_cash_flow(tenant.id, params),
         {:ok, export_id, file_name} <- Export.export_cash_flow_statement(tenant, report) do
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "download_url" => download_url,
        "report_type" => "cash_flow"
      })
    end
  end

  # PDF Export Endpoints

  @doc """
  POST /v1/reports/income_statement/export_pdf

  Generates a PDF export for the income statement report.
  Same query params as income_statement endpoint.

  Returns export_id and download_url for PDF.
  """
  def export_income_statement_pdf(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_income_statement(tenant.id, params),
         {:ok, export_id, file_name, download_name} <-
           Export.export_income_statement_pdf(tenant, report, company_name: tenant.name || "") do
      download_url =
        ExportDownloads.pdf_download_url(tenant.id, export_id, file_name, download_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "download_url" => download_url,
        "report_type" => "income_statement",
        "format" => "pdf"
      })
    end
  end

  @doc """
  POST /v1/reports/balance_sheet/export_pdf

  Generates a PDF export for the balance sheet report.
  Same query params as balance_sheet endpoint.

  Returns export_id and download_url for PDF.
  """
  def export_balance_sheet_pdf(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_balance_sheet(tenant.id, params),
         {:ok, export_id, file_name, download_name} <-
           Export.export_balance_sheet_pdf(tenant, report, company_name: tenant.name || "") do
      download_url =
        ExportDownloads.pdf_download_url(tenant.id, export_id, file_name, download_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "download_url" => download_url,
        "report_type" => "balance_sheet",
        "format" => "pdf"
      })
    end
  end

  @doc """
  POST /v1/reports/cash_flow/export_pdf

  Generates a PDF export for the cash-flow statement report.
  Same query params as cash_flow endpoint.

  Returns export_id and download_url for PDF.
  """
  def export_cash_flow_pdf(conn, params) do
    tenant = conn.assigns.current_tenant

    with {:ok, report} <- generate_cash_flow(tenant.id, params),
         {:ok, export_id, file_name, download_name} <-
           Export.export_cash_flow_statement_pdf(tenant, report, company_name: tenant.name || "") do
      download_url =
        ExportDownloads.pdf_download_url(tenant.id, export_id, file_name, download_name)

      conn
      |> put_status(:created)
      |> json(%{
        "id" => export_id,
        "object" => "export",
        "download_url" => download_url,
        "report_type" => "cash_flow",
        "format" => "pdf"
      })
    end
  end

  # Private helpers

  defp require_accrual_method(%{params: %{"method" => method}} = conn, _opts)
       when method != "accrual" do
    conn
    |> FallbackController.call(
      {:error,
       {:invalid_payload, %{method: "Only accrual-basis financial statements are supported."}}}
    )
    |> halt()
  end

  defp require_accrual_method(conn, _opts), do: conn

  defp generate_trial_balance(tenant_id, params) do
    dim_opts = build_dimension_opts(params)

    case params do
      %{"as_of_date" => as_of_date_str} ->
        with {:ok, as_of_date} <- parse_date(as_of_date_str) do
          opts = [assert_balanced?: false] ++ dim_opts
          report = TrialBalance.generate(tenant_id, as_of_date, opts)
          add_as_of_comparison(report, tenant_id, params, opts, &TrialBalance.generate/3)
        end

      _ ->
        {:error, {:invalid_payload, %{as_of_date: "as_of_date is required"}}}
    end
  end

  defp generate_income_statement(tenant_id, params) do
    dim_opts = build_dimension_opts(params)

    case params do
      %{"start_date" => start_str, "end_date" => end_str} ->
        with {:ok, start_date} <- parse_date(start_str),
             {:ok, end_date} <- parse_date(end_str),
             :ok <- IncomeStatement.validate_range(start_date, end_date) do
          opts = dim_opts
          report = IncomeStatement.generate(tenant_id, start_date, end_date, opts)
          add_range_comparison(report, tenant_id, params, opts, &IncomeStatement.generate/4)
        else
          {:error, message} when is_binary(message) ->
            {:error, {:invalid_payload, %{dates: message}}}

          {:error, _} = error ->
            error
        end

      %{"start_date" => _} ->
        {:error, {:invalid_payload, %{end_date: "end_date is required when using start_date"}}}

      %{"end_date" => _} ->
        {:error, {:invalid_payload, %{start_date: "start_date is required when using end_date"}}}

      _ ->
        {:error, {:invalid_payload, %{dates: "start_date and end_date are required"}}}
    end
  end

  defp generate_balance_sheet(tenant_id, params) do
    dim_opts = build_dimension_opts(params)

    case params do
      %{"as_of_date" => as_of_date_str} ->
        with {:ok, as_of_date} <- parse_date(as_of_date_str) do
          opts = [assert_balanced?: false] ++ dim_opts
          report = BalanceSheet.generate(tenant_id, as_of_date, opts)
          add_as_of_comparison(report, tenant_id, params, opts, &BalanceSheet.generate/3)
        end

      _ ->
        {:error, {:invalid_payload, %{as_of_date: "as_of_date is required"}}}
    end
  end

  defp generate_cash_flow(tenant_id, params) do
    dim_opts = build_dimension_opts(params)

    case params do
      %{"start_date" => start_str, "end_date" => end_str} ->
        with {:ok, start_date} <- parse_date(start_str),
             {:ok, end_date} <- parse_date(end_str),
             :ok <- IncomeStatement.validate_range(start_date, end_date) do
          opts = [assert_reconciled?: false] ++ dim_opts
          report = CashFlowStatement.generate(tenant_id, start_date, end_date, opts)
          add_range_comparison(report, tenant_id, params, opts, &CashFlowStatement.generate/4)
        else
          {:error, message} when is_binary(message) ->
            {:error, {:invalid_payload, %{dates: message}}}

          {:error, _} = error ->
            error
        end

      %{"start_date" => _} ->
        {:error, {:invalid_payload, %{end_date: "end_date is required when using start_date"}}}

      %{"end_date" => _} ->
        {:error, {:invalid_payload, %{start_date: "start_date is required when using end_date"}}}

      _ ->
        {:error, {:invalid_payload, %{dates: "start_date and end_date are required"}}}
    end
  rescue
    error in CashFlowClassificationError ->
      {:error,
       {:invalid_payload, %{cash_flow: Exception.message(error), entry_id: error.entry_id}}}
  end

  defp add_as_of_comparison(report, tenant_id, %{"comparative_as_of_date" => date_str}, opts, fun) do
    with {:ok, as_of_date} <- parse_date(date_str) do
      {:ok, Map.put(report, :comparison, fun.(tenant_id, as_of_date, opts))}
    end
  end

  defp add_as_of_comparison(report, _tenant_id, _params, _opts, _fun), do: {:ok, report}

  defp add_range_comparison(
         report,
         tenant_id,
         %{"comparative_start_date" => start_str, "comparative_end_date" => end_str},
         opts,
         fun
       ) do
    with {:ok, start_date} <- parse_date(start_str),
         {:ok, end_date} <- parse_date(end_str),
         :ok <- IncomeStatement.validate_range(start_date, end_date) do
      {:ok, Map.put(report, :comparison, fun.(tenant_id, start_date, end_date, opts))}
    else
      {:error, message} when is_binary(message) ->
        {:error, {:invalid_payload, %{comparative_dates: message}}}

      {:error, _} = error ->
        error
    end
  end

  defp add_range_comparison(
         _report,
         _tenant_id,
         %{"comparative_start_date" => _start_str},
         _opts,
         _fun
       ) do
    {:error,
     {:invalid_payload,
      %{
        comparative_end_date: "comparative_end_date is required when using comparative_start_date"
      }}}
  end

  defp add_range_comparison(
         _report,
         _tenant_id,
         %{"comparative_end_date" => _end_str},
         _opts,
         _fun
       ) do
    {:error,
     {:invalid_payload,
      %{
        comparative_start_date:
          "comparative_start_date is required when using comparative_end_date"
      }}}
  end

  defp add_range_comparison(report, _tenant_id, _params, _opts, _fun), do: {:ok, report}

  defp parse_date(date_str) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} ->
        {:ok, date}

      {:error, _} ->
        {:error, {:invalid_payload, %{date: "invalid date format, expected YYYY-MM-DD"}}}
    end
  end

  defp parse_date(_), do: {:error, {:invalid_payload, %{date: "date must be a string"}}}

  defp build_dimension_opts(params) do
    dimensions = DimensionFilter.extract_dimension_params(params)

    if map_size(dimensions) > 0 do
      [dimensions: dimensions]
    else
      []
    end
  end

  # Serialization helpers

  defp serialize_trial_balance(report, functional_currency) do
    base = %{
      "object" => "report",
      "report_type" => "trial_balance",
      tenant_id: report.tenant_id,
      functional_currency: functional_currency,
      as_of_date: Date.to_iso8601(report.as_of_date),
      rows: Enum.map(report.rows, &serialize_trial_balance_row/1),
      totals: %{
        debits: Decimal.to_string(report.totals.debits),
        credits: Decimal.to_string(report.totals.credits)
      },
      balanced: report.balanced?
    }

    base
    |> maybe_add_dimensions(report)
    |> maybe_add_comparison(report, &serialize_trial_balance(&1, functional_currency))
  end

  defp serialize_trial_balance_row(row) do
    %{
      account_id: row.account_id,
      account_code: row.account_code,
      account_name: row.account_name,
      account_type: row.account_type,
      debit_total: Decimal.to_string(row.debit_total),
      credit_total: Decimal.to_string(row.credit_total),
      net_debit: Decimal.to_string(row.net_debit),
      net_credit: Decimal.to_string(row.net_credit)
    }
  end

  defp serialize_income_statement(report) do
    base = %{
      "object" => "report",
      "report_type" => "income_statement",
      tenant_id: report.tenant_id,
      functional_currency: report.functional_currency,
      start_date: Date.to_iso8601(report.start_date),
      end_date: Date.to_iso8601(report.end_date),
      accounting_method: Atom.to_string(report.accounting_method),
      income: serialize_report_section(report.income),
      cogs: serialize_report_section(report.cogs),
      gross_profit: Decimal.to_string(report.gross_profit),
      expenses: serialize_report_section(report.expenses),
      net_operating_income: Decimal.to_string(report.net_operating_income),
      other_income: serialize_report_section(report.other_income),
      other_expenses: serialize_report_section(report.other_expenses),
      net_other_income: Decimal.to_string(report.net_other_income),
      net_income: Decimal.to_string(report.net_income)
    }

    base
    |> maybe_add_dimensions(report)
    |> maybe_add_comparison(report, &serialize_income_statement/1)
  end

  defp serialize_report_section(%{rows: rows, total: total}) do
    %{
      rows: Enum.map(rows, &serialize_hierarchical_row/1),
      total: Decimal.to_string(total)
    }
  end

  defp serialize_hierarchical_row(row) do
    base = %{
      account_id: row.account_id,
      account_code: row.account_code,
      account_name: row.account_name,
      account_type: row.account_type,
      account_sub_type: row.account_sub_type,
      debit_total: Decimal.to_string(row.debit_total),
      credit_total: Decimal.to_string(row.credit_total),
      amount: Decimal.to_string(Map.get(row, :amount, Map.get(row, :balance, Decimal.new(0))))
    }

    children = Map.get(row, :children, [])

    if Enum.empty?(children) do
      base
    else
      Map.put(base, :children, Enum.map(children, &serialize_hierarchical_row/1))
    end
  end

  defp serialize_balance_sheet(report) do
    base = %{
      "object" => "report",
      "report_type" => "balance_sheet",
      tenant_id: report.tenant_id,
      functional_currency: report.functional_currency,
      as_of_date: Date.to_iso8601(report.as_of_date),
      accounting_method: Atom.to_string(report.accounting_method),
      asset_sections: serialize_bs_sections(report.asset_sections),
      liability_sections: serialize_bs_sections(report.liability_sections),
      equity_sections: serialize_bs_sections(report.equity_sections),
      total_assets: Decimal.to_string(report.total_assets),
      total_liabilities: Decimal.to_string(report.total_liabilities),
      total_equity: Decimal.to_string(report.total_equity),
      balanced: report.balanced?
    }

    base
    |> maybe_add_dimensions(report)
    |> maybe_add_comparison(report, &serialize_balance_sheet/1)
  end

  defp serialize_cash_flow(report) do
    base = %{
      "object" => "report",
      "report_type" => "cash_flow",
      tenant_id: report.tenant_id,
      functional_currency: report.functional_currency,
      start_date: Date.to_iso8601(report.start_date),
      end_date: Date.to_iso8601(report.end_date),
      accounting_method: Atom.to_string(report.accounting_method),
      net_income: Decimal.to_string(report.net_income),
      operating: %{
        adjustments: Enum.map(report.operating.adjustments, &serialize_cash_flow_row/1),
        working_capital: Enum.map(report.operating.working_capital, &serialize_cash_flow_row/1),
        total: Decimal.to_string(report.operating.total)
      },
      investing: serialize_cash_flow_section(report.investing),
      financing: serialize_cash_flow_section(report.financing),
      net_change_in_cash: Decimal.to_string(report.net_change_in_cash),
      beginning_cash: Decimal.to_string(report.beginning_cash),
      ending_cash: Decimal.to_string(report.ending_cash),
      actual_change_in_cash: Decimal.to_string(report.actual_change_in_cash),
      reconciled: report.reconciled?,
      reconciliation_difference: Decimal.to_string(report.reconciliation_difference)
    }

    base
    |> maybe_add_dimensions(report)
    |> maybe_add_comparison(report, &serialize_cash_flow/1)
  end

  defp serialize_cash_flow_section(%{rows: rows, total: total}) do
    %{
      rows: Enum.map(rows, &serialize_cash_flow_row/1),
      total: Decimal.to_string(total)
    }
  end

  defp serialize_cash_flow_row(row) do
    %{
      account_id: row.account_id,
      account_code: row.account_code,
      account_name: row.account_name,
      account_type: row.account_type,
      account_sub_type: row.account_sub_type,
      section: Atom.to_string(row.section),
      opening_balance: Decimal.to_string(row.opening_balance),
      closing_balance: Decimal.to_string(row.closing_balance),
      delta: Decimal.to_string(row.delta),
      amount: Decimal.to_string(row.amount)
    }
  end

  defp serialize_bs_sections(sections) do
    Map.new(sections, fn {key, section} ->
      {key, serialize_report_section(section)}
    end)
  end

  defp maybe_add_dimensions(base, report) do
    case Map.get(report, :dimensions) do
      nil -> base
      dims when dims == %{} -> base
      dims -> Map.put(base, :dimensions, dims)
    end
  end

  defp maybe_add_comparison(base, report, serializer) do
    case Map.get(report, :comparison) do
      nil -> base
      comparison -> Map.put(base, :comparison, serializer.(comparison))
    end
  end
end

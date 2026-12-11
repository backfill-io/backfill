# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.IncomeStatementByDimension do
  @moduledoc """
  Dimension-based Income Statement (P&L) report generator.

  Generates income statements grouped by a specific dimension such as class,
  location, or any custom dimension key. This enables analysis of
  profitability across different segments of the business.

  ## Example

      # P&L by location
      IncomeStatementByDimension.generate(tenant_id, ~D[2025-01-01], ~D[2025-01-31], "location")

      # P&L by class with comparative period
      IncomeStatementByDimension.generate(tenant_id, ~D[2025-01-01], ~D[2025-01-31], "class",
        comparative_start_date: ~D[2024-01-01],
        comparative_end_date: ~D[2024-01-31]
      )
  """

  import Ecto.Query, only: [from: 2]

  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.Reports.AccountingMethod
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}

  @gl_statuses [:posted, :pending_reversal, :reversed]

  @doc """
  Generate income statements grouped by the specified dimension.

  ## Parameters

    * `tenant_id` - The tenant ID
    * `start_date` - Period start date
    * `end_date` - Period end date
    * `dimension_key` - The dimension key to group by (e.g., "class", "location")
    * `opts` - Options (see below)

  ## Options

    * `:comparative_start_date` - Start date for comparative period
    * `:comparative_end_date` - End date for comparative period

  ## Returns

  A map with:
    * `:tenant_id` - The tenant ID
    * `:start_date` - Period start date
    * `:end_date` - Period end date
    * `:dimension_key` - The dimension key used for grouping
    * `:segments` - List of segment reports, each containing:
      * `:dimension_value` - The value of the dimension (or "Unallocated" for entries without the dimension)
      * `:revenue` - List of revenue account rows
      * `:expenses` - List of expense account rows
      * `:total_revenue` - Sum of all revenue
      * `:total_expenses` - Sum of all expenses
      * `:net_income` - Revenue minus expenses
      * `:comparative` - Optional comparative period data (same structure)
    * `:totals` - Consolidated totals across all segments
  """
  def generate(tenant_id, %Date{} = start_date, %Date{} = end_date, dimension_key, opts \\ [])
      when is_binary(tenant_id) and is_binary(dimension_key) do
    AccountingMethod.resolve!(opts)
    comparative_start = Keyword.get(opts, :comparative_start_date)
    comparative_end = Keyword.get(opts, :comparative_end_date)

    Repo.with_tenant(tenant_id, fn ->
      current = period_rows(tenant_id, start_date, end_date, dimension_key)

      comparative =
        if comparative_start && comparative_end do
          period_rows(tenant_id, comparative_start, comparative_end, dimension_key)
        end

      segments = build_segments(current, comparative)

      %{
        tenant_id: tenant_id,
        start_date: start_date,
        end_date: end_date,
        dimension_key: dimension_key,
        segments: segments,
        totals: calculate_totals(segments)
      }
    end)
  end

  defp period_rows(tenant_id, start_date, end_date, dimension_key) do
    CurrencyResolution.ensure_resolved!(tenant_id, start_date, end_date)

    from(l in JournalEntryLine,
      join: e in JournalEntry,
      on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
      join: a in Account,
      on: a.id == l.account_id and a.tenant_id == ^tenant_id,
      where: l.tenant_id == ^tenant_id,
      where: e.status in ^@gl_statuses,
      where: e.entry_date >= ^start_date and e.entry_date <= ^end_date,
      where: a.type in ["revenue", "expense"],
      group_by: [selected_as(:dimension_value), a.id, a.code, a.name, a.type],
      order_by: [asc: a.code, asc: a.name, asc: a.id],
      select: {
        selected_as(
          fragment("NULLIF(?->>?, '')", l.dimensions, ^dimension_key),
          :dimension_value
        ),
        %{
          account_id: a.id,
          account_code: a.code,
          account_name: a.name,
          account_type: a.type,
          debit_total: coalesce(sum(l.functional_debit_amount), 0),
          credit_total: coalesce(sum(l.functional_credit_amount), 0)
        }
      }
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_value, row} ->
      amount =
        AccountBalance.calculate_balance(row.account_type, row.debit_total, row.credit_total)

      Map.put(row, :amount, amount)
    end)
  end

  defp build_segments(current, comparative) do
    # Include segments with only prior activity and keep unallocated rows last.
    (Map.keys(current) ++ Map.keys(comparative || %{}))
    |> Enum.uniq()
    |> Enum.sort_by(&{is_nil(&1), &1})
    |> Enum.map(fn value ->
      current
      |> segment_data(value)
      |> Map.merge(%{
        dimension_value: value || "Unallocated",
        comparative: comparative && segment_data(comparative, value)
      })
    end)
  end

  defp segment_data(period_rows, value) do
    {revenue, expenses} =
      period_rows
      |> Map.get(value, [])
      |> Enum.split_with(&(&1.account_type == "revenue"))

    total_revenue = sum_amounts(revenue)
    total_expenses = sum_amounts(expenses)

    %{
      revenue: revenue,
      expenses: expenses,
      total_revenue: total_revenue,
      total_expenses: total_expenses,
      net_income: Decimal.sub(total_revenue, total_expenses)
    }
  end

  defp calculate_totals(segments) do
    total_revenue =
      Enum.reduce(segments, Decimal.new(0), fn segment, acc ->
        Decimal.add(acc, segment.total_revenue)
      end)

    total_expenses =
      Enum.reduce(segments, Decimal.new(0), fn segment, acc ->
        Decimal.add(acc, segment.total_expenses)
      end)

    net_income = Decimal.sub(total_revenue, total_expenses)

    %{
      total_revenue: total_revenue,
      total_expenses: total_expenses,
      net_income: net_income
    }
  end

  defp sum_amounts(rows) do
    Enum.reduce(rows, Decimal.new(0), fn row, acc ->
      Decimal.add(acc, row.amount)
    end)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.BalanceSheet do
  @moduledoc """
  Balance Sheet report generator.

  Calculates assets, liabilities, and equity balances as of a given date.
  Enforces the accounting equation: Assets = Liabilities + Equity.
  Supports sub-type grouping, hierarchical accounts, accrual basis,
  and dimension filtering.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Backfill.Domains.Platform

  alias Backfill.Ledger.Reports.{
    AccountBalances,
    AccountingMethod,
    DimensionFilter,
    IncomeStatement
  }

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}
  alias Backfill.TenantContext

  @gl_statuses [:posted, :pending_reversal, :reversed]

  # Sub-type groupings for balance sheet sections
  @asset_sub_types %{
    bank: ["bank"],
    accounts_receivable: ["accounts_receivable"],
    other_current_asset: ["other_current_asset"],
    fixed_asset: ["fixed"],
    other_asset: ["other_asset"]
  }

  @liability_sub_types %{
    accounts_payable: ["accounts_payable"],
    credit_card: ["credit_card"],
    other_current_liability: ["other_current_liability"],
    long_term_liability: ["long_term"]
  }

  @equity_sub_types %{
    owner_equity: ["owner_equity"],
    retained_earnings: ["retained_earnings"],
    opening_balance: ["opening_balance"],
    net_income: []
  }

  @doc """
  Generate a balance sheet as of the given date.

  ## Options
    * `:assert_balanced?` - Raise if accounting equation doesn't balance (default: true)
    * `:accounting_method` - `:accrual` only (default); other methods raise `ArgumentError`
    * `:dimensions` - Map or keyword list of dimension filters
  """
  def generate(tenant_id, %Date{} = as_of_date, opts \\ []) when is_binary(tenant_id) do
    assert_balanced? = Keyword.get(opts, :assert_balanced?, true)
    dimensions = Keyword.get(opts, :dimensions)
    accounting_method = AccountingMethod.resolve!(opts)

    TenantContext.with(tenant_id, fn ->
      result = build_period_data(tenant_id, as_of_date, dimensions)

      result =
        Map.merge(result, %{
          tenant_id: tenant_id,
          functional_currency:
            Platform.get_tenant!(tenant_id, tenant: tenant_id, authorize?: false).functional_currency,
          accounting_method: accounting_method,
          dimensions: normalize_dimensions(dimensions)
        })

      if assert_balanced? and not result.balanced? do
        raise ArgumentError,
              "balance sheet is unbalanced: assets=#{result.total_assets} != liabilities+equity=#{Decimal.add(result.total_liabilities, result.total_equity)}"
      end

      result
    end)
  end

  @doc """
  Nonzero earnings to display alongside posted equity accounts.

  Prior earnings are already in the retained earnings subtotal. Only these
  individual amounts belong in the detail alongside the posted balances.
  """
  def earnings_rows(report) do
    for {section, name, amount} <- [
          {:retained_earnings, "Prior Period Earnings", Map.get(report, :prior_earnings)},
          {:net_income, "Net Income", Map.get(report, :net_income)}
        ],
        amount != nil,
        not Decimal.eq?(amount, 0) do
      %{section: section, account_code: "", account_name: name, balance: amount}
    end
  end

  defp build_period_data(tenant_id, as_of_date, dimensions) do
    # Asset/liability/equity rows always use accrual basis so A = L + E holds.
    asset_rows = fetch_rows(tenant_id, as_of_date, "asset", dimensions)
    liability_rows = fetch_rows(tenant_id, as_of_date, "liability", dimensions)
    equity_rows = fetch_rows(tenant_id, as_of_date, "equity", dimensions)

    fiscal_year_start = fiscal_year_start_date(tenant_id, as_of_date)

    # Net income matches the accrual P&L for the same period.
    net_income =
      fetch_net_income(tenant_id, fiscal_year_start, as_of_date, dimensions)

    all_time_net_income =
      fetch_net_income(tenant_id, nil, as_of_date, dimensions)

    prior_earnings = Decimal.sub(all_time_net_income, net_income)

    total_assets = sum_balances(asset_rows)
    total_liabilities = sum_balances(liability_rows)
    # Use accrual net income for the equation to guarantee A = L + E
    total_equity = Decimal.add(sum_balances(equity_rows), all_time_net_income)

    liabilities_plus_equity = Decimal.add(total_liabilities, total_equity)
    balanced? = Decimal.equal?(total_assets, liabilities_plus_equity)

    # Group into sub-type sections with hierarchy
    asset_sections = group_by_sub_type(asset_rows, @asset_sub_types, "asset")
    liability_sections = group_by_sub_type(liability_rows, @liability_sub_types, "liability")
    equity_sections = group_by_sub_type(equity_rows, @equity_sub_types, "equity")

    # Inject synthetic Net Income section into equity
    net_income_section = %{rows: [], total: net_income}
    equity_sections = Map.put(equity_sections, :net_income, net_income_section)

    # Add prior-period earnings into the retained_earnings section
    equity_sections = update_in_section(equity_sections, :retained_earnings, prior_earnings)

    %{
      as_of_date: as_of_date,
      assets: asset_rows,
      liabilities: liability_rows,
      equity: equity_rows,
      asset_sections: asset_sections,
      liability_sections: liability_sections,
      equity_sections: equity_sections,
      total_assets: total_assets,
      total_liabilities: total_liabilities,
      total_equity: total_equity,
      prior_earnings: prior_earnings,
      net_income: net_income,
      balanced?: balanced?
    }
  end

  defp fetch_rows(tenant_id, as_of_date, account_type, dimensions) do
    AccountBalances.as_of(tenant_id, as_of_date, account_type, dimensions)
  end

  defp fetch_net_income(tenant_id, start_date, as_of_date, dimensions) do
    query =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        join: a in Account,
        on: a.id == l.account_id,
        where: l.tenant_id == ^tenant_id,
        where: e.status in ^@gl_statuses,
        where: e.entry_date <= ^as_of_date,
        where: a.type in ["revenue", "expense"],
        select: %{
          account_type: a.type,
          debit_total: fragment("COALESCE(SUM(?), 0)", l.functional_debit_amount),
          credit_total: fragment("COALESCE(SUM(?), 0)", l.functional_credit_amount)
        },
        group_by: a.type
      )

    # Apply start date filter when given (nil = inception)
    query =
      if start_date do
        where(query, [l, e, a], e.entry_date >= ^start_date)
      else
        query
      end

    query
    |> DimensionFilter.apply_dimension_filter(dimensions)
    |> Repo.all()
    |> Enum.reduce(Decimal.new(0), fn row, acc ->
      debit = ensure_decimal(row.debit_total)
      credit = ensure_decimal(row.credit_total)

      # Revenue: credits - debits (positive = income)
      # Expense: debits - credits (positive = expense, subtract from income)
      amount =
        if row.account_type == "revenue" do
          Decimal.sub(credit, debit)
        else
          Decimal.sub(debit, credit)
        end

      # Net income = revenue - expenses
      if row.account_type == "revenue" do
        Decimal.add(acc, amount)
      else
        Decimal.sub(acc, amount)
      end
    end)
  end

  defp fiscal_year_start_date(tenant_id, as_of_date) do
    start_month =
      Repo.one(
        from(t in "tenants",
          where: t.id == type(^tenant_id, Ecto.UUID),
          select: t.fiscal_year_start_month
        )
      ) || 1

    year =
      if as_of_date.month >= start_month do
        as_of_date.year
      else
        as_of_date.year - 1
      end

    Date.new!(year, start_month, 1)
  end

  # Add an amount to an existing equity section's total.
  defp update_in_section(sections, key, amount) do
    if Decimal.eq?(amount, Decimal.new(0)) do
      sections
    else
      section = Map.get(sections, key, %{rows: [], total: Decimal.new(0)})
      Map.put(sections, key, %{section | total: Decimal.add(section.total, amount)})
    end
  end

  defp group_by_sub_type(rows, sub_type_map, default_type) do
    # Determine the default sub_type key for nil sub_types
    default_key =
      case default_type do
        "asset" -> :other_current_asset
        "liability" -> :other_current_liability
        "equity" -> :owner_equity
      end

    # Build reverse lookup: sub_type string -> section key
    reverse =
      Enum.flat_map(sub_type_map, fn {key, types} ->
        Enum.map(types, fn t -> {t, key} end)
      end)
      |> Map.new()

    # Group rows by section key
    grouped =
      Enum.group_by(rows, fn row ->
        case row.account_sub_type do
          nil -> default_key
          st -> Map.get(reverse, st, default_key)
        end
      end)

    # Build section maps with hierarchy
    Enum.map(sub_type_map, fn {key, _types} ->
      section_rows = Map.get(grouped, key, [])
      tree = IncomeStatement.build_hierarchy(section_rows)
      total = sum_balances(section_rows)
      {key, %{rows: tree, total: total}}
    end)
    |> Map.new()
  end

  defp sum_balances(rows) do
    Enum.reduce(rows, Decimal.new(0), fn row, acc ->
      Decimal.add(acc, row.balance)
    end)
  end

  defp ensure_decimal(%Decimal{} = decimal), do: decimal
  defp ensure_decimal(nil), do: Decimal.new(0)
  defp ensure_decimal(other), do: Decimal.new(other)

  defp normalize_dimensions(nil), do: nil
  defp normalize_dimensions(dims) when dims == %{}, do: nil
  defp normalize_dimensions(dims) when dims == [], do: nil

  defp normalize_dimensions(dims) when is_list(dims) do
    Map.new(dims, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_dimensions(dims) when is_map(dims), do: dims
end

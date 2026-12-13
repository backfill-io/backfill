# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.IncomeStatement do
  @moduledoc """
  Profit & Loss report generator.

  Calculates revenue, COGS, expenses, other income/expenses, and net income
  for a given period. Supports accrual basis accounting, hierarchical
  account grouping, and dimension filtering.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Backfill.Domains.Platform
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Reports.{AccountingMethod, DimensionFilter}
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}
  alias Backfill.TenantContext

  @gl_statuses [:posted, :pending_reversal, :reversed]

  # Sub-type groupings for the P&L sections.
  # nil sub_types fall back: revenue -> income, expense -> expense
  @income_sub_types ["income"]
  @cogs_sub_types ["cogs"]
  @expense_sub_types ["expense"]
  @other_income_sub_types ["other_income"]
  @other_expense_sub_types ["other_expense"]

  @doc """
  Validates a report date range. Returns `:ok` when `start_date` is on or before
  `end_date`, otherwise `{:error, message}`.

  Shared by the REST reports controller and the MCP P&L tool so a reversed custom
  range is rejected identically instead of silently returning a zero report.
  """
  def validate_range(%Date{} = start_date, %Date{} = end_date) do
    if Date.compare(start_date, end_date) == :gt do
      {:error, "Invalid date range: start_date must be on or before end_date."}
    else
      :ok
    end
  end

  @doc """
  Generate a profit & loss report for the given date range.

  ## Options
    * `:accounting_method` - `:accrual` only (default); other methods raise `ArgumentError`
    * `:dimensions` - Map or keyword list of dimension filters

  Returns a map with five sections (income, cogs, expenses, other_income,
  other_expenses), computed subtotals, and net income.
  """
  def generate(tenant_id, %Date{} = start_date, %Date{} = end_date, opts \\ [])
      when is_binary(tenant_id) do
    dimensions = Keyword.get(opts, :dimensions)
    accounting_method = AccountingMethod.resolve!(opts)

    TenantContext.with(tenant_id, fn ->
      CurrencyResolution.ensure_resolved!(tenant_id, start_date, end_date)

      income_rows =
        fetch_section_rows(
          tenant_id,
          start_date,
          end_date,
          "revenue",
          @income_sub_types,
          true,
          dimensions
        )

      cogs_rows =
        fetch_section_rows(
          tenant_id,
          start_date,
          end_date,
          "expense",
          @cogs_sub_types,
          false,
          dimensions
        )

      expense_rows =
        fetch_section_rows(
          tenant_id,
          start_date,
          end_date,
          "expense",
          @expense_sub_types,
          true,
          dimensions
        )

      other_income_rows =
        fetch_section_rows(
          tenant_id,
          start_date,
          end_date,
          "revenue",
          @other_income_sub_types,
          false,
          dimensions
        )

      other_expense_rows =
        fetch_section_rows(
          tenant_id,
          start_date,
          end_date,
          "expense",
          @other_expense_sub_types,
          false,
          dimensions
        )

      income_total = sum_amounts(income_rows)
      cogs_total = sum_amounts(cogs_rows)
      expense_total = sum_amounts(expense_rows)
      other_income_total = sum_amounts(other_income_rows)
      other_expense_total = sum_amounts(other_expense_rows)

      gross_profit = Decimal.sub(income_total, cogs_total)
      net_operating_income = Decimal.sub(gross_profit, expense_total)
      net_other_income = Decimal.sub(other_income_total, other_expense_total)
      net_income = Decimal.add(net_operating_income, net_other_income)

      # Build hierarchical trees
      income_tree = build_hierarchy(income_rows)
      cogs_tree = build_hierarchy(cogs_rows)
      expense_tree = build_hierarchy(expense_rows)
      other_income_tree = build_hierarchy(other_income_rows)
      other_expense_tree = build_hierarchy(other_expense_rows)

      %{
        tenant_id: tenant_id,
        functional_currency:
          Platform.get_tenant!(tenant_id, tenant: tenant_id, authorize?: false).functional_currency,
        start_date: start_date,
        end_date: end_date,
        accounting_method: accounting_method,
        income: %{rows: income_tree, total: income_total},
        cogs: %{rows: cogs_tree, total: cogs_total},
        gross_profit: gross_profit,
        expenses: %{rows: expense_tree, total: expense_total},
        net_operating_income: net_operating_income,
        other_income: %{rows: other_income_tree, total: other_income_total},
        other_expenses: %{rows: other_expense_tree, total: other_expense_total},
        net_other_income: net_other_income,
        net_income: net_income,
        dimensions: normalize_dimensions(dimensions)
      }
    end)
  end

  @doc """
  Align the account trees for a comparison display. Each period can have
  postings on a parent or any descendant, including accounts absent from
  the other period. Keep direct amounts and subtree totals separate.
  """
  def comparison_rows(current, prior) do
    current_by_id = Map.new(current, &{&1.account_id, &1})
    prior_by_id = Map.new(prior, &{&1.account_id, &1})
    zero = Decimal.new(0)

    (current ++ prior)
    |> Enum.uniq_by(& &1.account_id)
    |> Enum.sort_by(&account_sort_key/1)
    |> Enum.map(fn row ->
      now = Map.get(current_by_id, row.account_id, %{})
      before = Map.get(prior_by_id, row.account_id, %{})

      %{
        account_id: row.account_id,
        account_code: row.account_code,
        account_name: row.account_name,
        display_name: row[:display_name],
        amount: now[:amount] || zero,
        comp_amount: before[:amount] || zero,
        children_total: now[:children_total] || zero,
        comp_children_total: before[:children_total] || zero,
        children: comparison_rows(now[:children] || [], before[:children] || [])
      }
    end)
  end

  defp fetch_section_rows(
         tenant_id,
         start_date,
         end_date,
         account_type,
         sub_types,
         include_nil_sub_type,
         dimensions
       ) do
    query =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        join: a in Account,
        on: a.id == l.account_id,
        where: l.tenant_id == ^tenant_id,
        where: e.status in ^@gl_statuses,
        where: e.entry_date >= ^start_date,
        where: e.entry_date <= ^end_date,
        where: a.type == ^account_type,
        group_by: [a.id, a.code, a.name, a.type, a.sub_type, a.parent_account_id],
        order_by: [asc: a.code],
        select: %{
          account_id: a.id,
          account_code: a.code,
          account_name: a.name,
          account_type: a.type,
          account_sub_type: a.sub_type,
          parent_account_id: a.parent_account_id,
          debit_total: fragment("COALESCE(SUM(?), 0)", l.functional_debit_amount),
          credit_total: fragment("COALESCE(SUM(?), 0)", l.functional_credit_amount)
        }
      )

    # Filter by sub_type: match explicit sub_types, and optionally include NULL sub_types
    query =
      if include_nil_sub_type do
        where(
          query,
          [l, e, a],
          a.sub_type in ^sub_types or is_nil(a.sub_type)
        )
      else
        where(query, [l, e, a], a.sub_type in ^sub_types)
      end

    query
    |> DimensionFilter.apply_dimension_filter(dimensions)
    |> Repo.all()
    |> Enum.map(fn row ->
      debit_total = ensure_decimal(row.debit_total)
      credit_total = ensure_decimal(row.credit_total)

      # Revenue accounts: credits increase, debits decrease -> net = credits - debits
      # Expense accounts: debits increase, credits decrease -> net = debits - credits
      amount =
        if account_type == "revenue" do
          Decimal.sub(credit_total, debit_total)
        else
          Decimal.sub(debit_total, credit_total)
        end

      Map.merge(row, %{
        debit_total: debit_total,
        credit_total: credit_total,
        amount: amount
      })
    end)
  end

  @doc """
  Builds a recursive hierarchical tree from flat account rows.

  Top-level accounts (no parent or parent not in result set) appear at root.
  Child accounts are nested under their parent with `children: [...]`.
  Each node gets `display_name` (leaf name) and `children_total` (sum of own
  amount/balance plus all descendant amounts). Supports arbitrary nesting depth.

  Missing parent accounts (those referenced by `parent_account_id` but not in
  the result set) are fetched from the database and inserted as synthetic nodes
  with zero amount, so the hierarchy stays intact.
  """
  def build_hierarchy(rows) do
    rows = backfill_missing_parents(rows)
    id_set = MapSet.new(rows, & &1.account_id)
    by_parent = Enum.group_by(rows, & &1.parent_account_id)

    roots =
      Enum.filter(rows, fn row ->
        is_nil(row.parent_account_id) or row.parent_account_id not in id_set
      end)

    roots
    |> Enum.sort_by(&account_sort_key/1)
    |> Enum.map(&build_node(&1, by_parent))
  end

  # Fetch parent accounts that have children in the result set but aren't
  # themselves present (no JE activity). Repeats until all ancestors are resolved.
  defp backfill_missing_parents(rows) do
    id_set = MapSet.new(rows, & &1.account_id)

    missing_ids =
      rows
      |> Enum.map(& &1.parent_account_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(id_set, &1))

    if missing_ids == [] do
      rows
    else
      parents =
        from(a in Account, where: a.id in ^missing_ids)
        |> Repo.all()
        |> Enum.map(fn a ->
          %{
            account_id: a.id,
            account_code: a.code,
            account_name: a.name,
            account_type: to_string(a.type),
            account_sub_type: a.sub_type && to_string(a.sub_type),
            parent_account_id: a.parent_account_id,
            debit_total: Decimal.new(0),
            credit_total: Decimal.new(0),
            amount: Decimal.new(0),
            balance: Decimal.new(0)
          }
        end)

      backfill_missing_parents(rows ++ parents)
    end
  end

  defp build_node(row, by_parent) do
    child_rows =
      by_parent
      |> Map.get(row.account_id, [])
      |> Enum.sort_by(&account_sort_key/1)

    children = Enum.map(child_rows, &build_node(&1, by_parent))

    own_amount = node_amount(row)

    descendant_sum =
      Enum.reduce(children, Decimal.new(0), fn child, acc ->
        Decimal.add(acc, child.children_total)
      end)

    children_total = Decimal.add(own_amount, descendant_sum)

    row
    |> Map.put(:display_name, Account.leaf_name(row.account_name))
    |> Map.put(:children, children)
    |> Map.put(:children_total, children_total)
  end

  # Sort by display name alphabetically (leaf name for colon-separated accounts)
  defp account_sort_key(row) do
    name = row.account_name || ""
    leaf = Account.leaf_name(name)
    String.downcase(leaf)
  end

  # P&L rows have :amount, Balance Sheet rows have :balance
  defp node_amount(%{amount: amount}), do: amount
  defp node_amount(%{balance: balance}), do: balance
  defp node_amount(_), do: Decimal.new(0)

  defp sum_amounts(rows) do
    Enum.reduce(rows, Decimal.new(0), fn row, acc ->
      Decimal.add(acc, row.amount)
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

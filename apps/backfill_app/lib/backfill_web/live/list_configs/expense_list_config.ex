# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ListConfigs.ExpenseListConfig do
  @moduledoc """
  List view configuration for Expenses.
  """
  @behaviour BackfillWeb.ListViewConfig

  alias Backfill.Contracts.Surface.ExpenseProjectionMetadata, as: M

  @impl true
  def columns do
    M.list_columns()
  end

  @impl true
  def default_visible_columns do
    M.default_visible_columns()
  end

  @impl true
  def group_options do
    [
      {"None", ""},
      {"Status", "approval_status"},
      {"Month", "month"}
    ]
  end

  @impl true
  def sort_options do
    [
      {"Date", "expense_date"},
      {"Amount", "amount"},
      {"Merchant", "merchant"},
      {"Created", "inserted_at"}
    ]
  end

  @impl true
  def default_sort do
    {"expense_date", :desc}
  end

  @impl true
  def filter_config do
    [
      %{
        type: :date_range_picker,
        from_key: :date_from,
        to_key: :date_to,
        label: "Date"
      },
      %{
        type: :select,
        key: :status,
        label: "Status",
        options: [{"All Status", ""} | M.status_filter_options()]
      },
      %{type: :search, key: :category, label: "Category", placeholder: "Exact category"},
      %{
        type: :select,
        key: :source,
        label: "Source",
        options: [
          {"All Sources", ""},
          {"Stripe", "stripe"},
          {"QuickBooks", "qbo"},
          {"CSV", "csv"},
          {"API", "api"}
        ]
      }
    ]
  end

  @impl true
  def bulk_actions do
    [
      %{
        id: "approve",
        label: "Approve",
        icon: "hero-check",
        dangerous?: false
      },
      %{
        id: "reject",
        label: "Reject",
        icon: "hero-x-mark",
        dangerous?: true
      },
      %{
        id: "set_expense_account",
        label: "Set Expense Account",
        icon: "hero-tag",
        dangerous?: false,
        requires_input?: true
      },
      %{
        id: "set_payment_account",
        label: "Set Payment Account",
        icon: "hero-credit-card",
        dangerous?: false,
        requires_input?: true
      }
    ]
  end
end

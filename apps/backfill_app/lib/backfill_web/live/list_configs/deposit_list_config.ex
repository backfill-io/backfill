# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ListConfigs.DepositListConfig do
  @moduledoc """
  List view configuration for Deposit records.
  """
  @behaviour BackfillWeb.ListViewConfig

  alias Backfill.Contracts.Surface.DepositProjectionMetadata, as: M

  @impl true
  def columns do
    M.list_columns() ++
      [
        %{
          id: "inserted_at",
          label: "Created",
          sortable: true,
          default_visible: false,
          width: "w-32"
        }
      ]
  end

  @impl true
  def default_visible_columns, do: M.default_visible_columns()

  @impl true
  def group_options do
    [
      {"None", ""},
      {"Status", "status"},
      {"Account", "deposit_to_account_id"},
      {"Month", "month"}
    ]
  end

  @impl true
  def sort_options do
    [
      {"Date", "deposit_date"},
      {"Amount", "total_amount"},
      {"Created", "inserted_at"}
    ]
  end

  @impl true
  def default_sort do
    {"deposit_date", :desc}
  end

  @impl true
  def filter_config, do: filter_config([])

  def filter_config(accounts) do
    options = [{"All Accounts", ""} | Enum.map(accounts, &{&1.name, &1.id})]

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
      },
      %{type: :select, key: :account, label: "Account", options: options}
    ]
  end

  @impl true
  def bulk_actions do
    []
  end
end

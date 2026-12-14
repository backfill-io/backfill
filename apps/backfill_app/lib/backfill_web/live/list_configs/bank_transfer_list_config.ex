# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ListConfigs.BankTransferListConfig do
  @moduledoc """
  List view configuration for Bank Transfers.
  """
  @behaviour BackfillWeb.ListViewConfig

  alias Backfill.Contracts.Surface.BankTransferProjectionMetadata, as: M

  @impl true
  def columns do
    M.list_columns()
  end

  @impl true
  def default_visible_columns, do: M.default_visible_columns()

  @impl true
  def group_options do
    [
      {"None", ""},
      {"Status", "status"},
      {"From Account", "from_account_id"},
      {"To Account", "to_account_id"}
    ]
  end

  @impl true
  def sort_options do
    [
      {"Date", "transfer_date"},
      {"Amount", "amount"},
      {"Status", "status"}
    ]
  end

  @impl true
  def default_sort do
    {"transfer_date", :desc}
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
        options: [{"All Statuses", ""} | M.status_filter_options()]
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
      %{type: :select, key: :from_acct, label: "From Account", options: options},
      %{type: :select, key: :to_acct, label: "To Account", options: options}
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
        id: "void",
        label: "Void",
        icon: "hero-x-circle",
        dangerous?: true
      }
    ]
  end
end

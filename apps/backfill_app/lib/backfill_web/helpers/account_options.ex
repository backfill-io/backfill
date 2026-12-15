# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.AccountOptions do
  @moduledoc """
  Helper functions for building account dropdown options.

  Provides consistent formatting for account dropdowns across the application,
  with support for grouped display by account type.
  """

  alias Backfill.Resources.Finance.Account

  @type_labels %{
    "asset" => "Asset",
    "liability" => "Liability",
    "equity" => "Equity",
    "revenue" => "Income",
    "expense" => "Expense"
  }

  @type_order ["asset", "liability", "equity", "revenue", "expense"]

  alias Backfill.Finance.DirectoryList

  def load_account_options(socket) do
    options =
      socket.assigns.tenant.id
      |> DirectoryList.active_accounts!(socket.assigns[:actor])
      |> hierarchical_account_options()

    Phoenix.Component.assign(socket, :account_options, options)
  end

  @doc "Only prefill an account that the user can see and select in the new form."
  def available_id(options, id) do
    if Enum.any?(options, &(&1.id == id)), do: id
  end

  @doc "Formats the tenant's bank and card accounts for cash document selectors."
  def cash_account_options(tenant_id, actor) do
    case Ash.read(DirectoryList.cash_accounts_query(tenant_id, actor)) do
      {:ok, accounts} ->
        Enum.map(accounts, fn account ->
          %{
            id: account.id,
            name: "#{account.name} (#{String.replace(account.sub_type, "_", " ")})"
          }
        end)

      {:error, _} ->
        []
    end
  end

  @doc """
  Returns grouped options for SearchableSelect.

  Each group is a tuple of {label, options} where options are maps with
  :id, :name, and :secondary keys.

  ## Options

    * `:filter_types` - List of account types to include (e.g., ["expense"])
    * `:exclude_id` - Account ID to exclude (useful for parent selection)

  ## Examples

      iex> grouped_account_options(accounts, filter_types: ["expense"])
      [{"Expense", [%{id: "1", name: "6100 Travel", secondary: "Operating Expenses"}]}]

      iex> grouped_account_options(accounts)
      [{"Asset", [...]}, {"Liability", [...]}, ...]
  """
  def grouped_account_options(accounts, opts \\ []) do
    filter_types = Keyword.get(opts, :filter_types)
    exclude_id = Keyword.get(opts, :exclude_id)

    accounts
    |> filter_accounts(filter_types, exclude_id)
    |> Enum.group_by(& &1.type)
    |> Enum.sort_by(fn {type, _} -> Enum.find_index(@type_order, &(&1 == type)) || 99 end)
    |> Enum.map(fn {type, accts} ->
      label = Map.get(@type_labels, type, String.capitalize(type || "Other"))
      options = accts |> Enum.sort_by(& &1.code) |> Enum.map(&format_option/1)
      {label, options}
    end)
    |> Enum.filter(fn {_label, options} -> options != [] end)
  end

  @doc """
  Returns flat options sorted by code.

  Each option is a map with :id, :name, and :secondary keys.

  ## Options

    * `:filter_types` - List of account types to include
    * `:exclude_id` - Account ID to exclude

  ## Examples

      iex> flat_account_options(accounts)
      [%{id: "1", name: "1000 Cash", secondary: "Bank"}, ...]
  """
  def flat_account_options(accounts, opts \\ []) do
    filter_types = Keyword.get(opts, :filter_types)
    exclude_id = Keyword.get(opts, :exclude_id)

    accounts
    |> filter_accounts(filter_types, exclude_id)
    |> Enum.sort_by(& &1.code)
    |> Enum.map(&format_option/1)
  end

  @doc """
  Returns hierarchical options with depth for tree display in dropdowns.

  Each option is a map with :id, :name, :secondary, and :depth keys.
  Options are sorted to show parent accounts followed by their children,
  with depth indicating nesting level for visual indentation.

  ## Options

    * `:filter_types` - List of account types to include
    * `:exclude_id` - Account ID to exclude

  ## Examples

      iex> hierarchical_account_options(accounts)
      [
        %{id: "1", name: "Office expenses", depth: 0},
        %{id: "2", name: "Software hosting", secondary: "Office expenses", depth: 1},
        %{id: "3", name: "Office supplies", secondary: "Office expenses", depth: 1}
      ]
  """
  def hierarchical_account_options(accounts, opts \\ []) do
    filter_types = Keyword.get(opts, :filter_types)
    exclude_id = Keyword.get(opts, :exclude_id)

    filtered = filter_accounts(accounts, filter_types, exclude_id)

    # Build tree and flatten with depth
    build_account_tree(filtered)
    |> Enum.map(fn {account, depth} -> format_option_with_depth(account, depth) end)
  end

  # Build a flat list of {account, depth} tuples for tree display
  defp build_account_tree(accounts) do
    # Build lookup maps
    by_id = Map.new(accounts, &{&1.id, &1})
    children_map = Enum.group_by(accounts, & &1.parent_account_id)

    # Find root accounts (no parent or parent not in current filtered list)
    roots =
      accounts
      |> Enum.filter(fn acc ->
        is_nil(acc.parent_account_id) || !Map.has_key?(by_id, acc.parent_account_id)
      end)
      |> Enum.sort_by(& &1.code)

    # Recursively flatten with depth
    flatten_tree(roots, children_map, 0, [])
    |> Enum.reverse()
  end

  defp flatten_tree([], _children_map, _depth, acc), do: acc

  defp flatten_tree([account | rest], children_map, depth, acc) do
    children =
      children_map
      |> Map.get(account.id, [])
      |> Enum.sort_by(& &1.code)

    # Add current account, then recurse into children, then continue with siblings
    acc = [{account, depth} | acc]
    acc = flatten_tree(children, children_map, depth + 1, acc)
    flatten_tree(rest, children_map, depth, acc)
  end

  defp format_option_with_depth(account, depth) do
    # For child accounts, show just the leaf name
    # For top-level, show the full name
    display_name =
      if depth > 0 do
        Account.leaf_name(account.name)
      else
        account.name
      end

    primary =
      case account.code do
        nil -> display_name
        "" -> display_name
        code -> "#{code} #{display_name}"
      end

    # Secondary: parent path for children
    secondary =
      if depth > 0 do
        account.name
        |> String.split(":")
        |> Enum.drop(-1)
        |> Enum.join(":")
      else
        nil
      end

    # Full name for display when selected (the original hierarchical name)
    full_name = account.name

    %{id: account.id, name: primary, secondary: secondary, depth: depth, full_name: full_name}
  end

  # Private functions

  defp filter_accounts(accounts, filter_types, exclude_id) do
    accounts
    |> Enum.filter(fn account ->
      active_check = account.active
      type_check = is_nil(filter_types) or account.type in filter_types
      exclude_check = is_nil(exclude_id) or account.id != exclude_id
      active_check and type_check and exclude_check
    end)
  end

  defp format_option(account) do
    # Primary: code + leaf name (e.g., "6100 Travel")
    leaf_name = Account.leaf_name(account.name)

    primary =
      case account.code do
        nil -> leaf_name
        "" -> leaf_name
        code -> "#{code} #{leaf_name}"
      end

    # Secondary: parent path or sub_type
    secondary = get_secondary_text(account)

    %{id: account.id, name: primary, secondary: secondary}
  end

  defp get_secondary_text(account) do
    cond do
      # If the account has a parent (indicated by colon in name), show parent path
      String.contains?(account.name || "", ":") ->
        account.name
        |> String.split(":")
        |> Enum.drop(-1)
        |> Enum.join(":")

      # Otherwise show formatted sub_type
      account.sub_type ->
        format_sub_type(account.sub_type)

      # Fallback to type
      account.type ->
        Map.get(@type_labels, account.type, String.capitalize(account.type))

      true ->
        nil
    end
  end

  defp format_sub_type(sub_type) when is_binary(sub_type) do
    sub_type
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp format_sub_type(_), do: nil
end

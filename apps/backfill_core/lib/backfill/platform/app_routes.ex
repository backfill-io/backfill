# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.AppRoutes do
  @moduledoc """
  Host-owned route vocabulary exposed to platform integrations.

  This module intentionally returns app-relative paths. Web surfaces that need an
  absolute URL should prepend their endpoint URL at the boundary.
  """

  @id_routes %{
    "invoice" => "/invoices/:id",
    "expense" => "/expenses/:id",
    "payment" => "/payments/:id",
    "sales_receipt" => "/sales-receipts/:id",
    "customer" => "/customers/:id",
    "vendor" => "/vendors/:id",
    "item" => "/items/:id",
    "quote" => "/quotes/:id",
    "sales_order" => "/sales-orders/:id",
    "purchase_order" => "/purchase-orders/:id",
    "refund_receipt" => "/refund-receipts/:id",
    "account" => "/ledger/accounts/:id",
    "journal_entry" => "/ledger/entries/:id",
    "vendor_bill" => "/vendor-bills/:id",
    "vendor_credit" => "/vendor-credits/:id",
    "bill_payment" => "/bill-payments/:id",
    "credit_memo" => "/credit-memos/:id",
    "bank_transfer" => "/transfers/:id",
    "deposit" => "/deposits/:id",
    "payout" => "/payouts/:id",
    "bank_account" => "/banking/:id"
  }

  @static_routes %{
    "profit_and_loss" => "/reports/profit-and-loss",
    "balance_sheet" => "/reports/balance-sheet"
  }

  @type route_name :: atom() | String.t()
  @type route_params :: map() | keyword() | nil
  @type route_opts :: map() | keyword() | nil

  @spec path(route_name(), route_params(), route_opts()) ::
          {:ok, String.t()}
          | {:error, {:unknown_route, String.t()} | {:missing_param, String.t()}}
  def path(name, params \\ %{}, opts \\ %{}) do
    route_name = normalize_name(name)
    params = normalize_map(params)
    query = opts |> normalize_map() |> query_params()
    query = if route_name == "journal_entry", do: Map.delete(query, "entry"), else: query

    cond do
      route_name == "bank_transaction" ->
        with {:ok, id} <- required_param(params, "id"),
             {:ok, account_id} <- required_param(params, "account_id") do
          path =
            "/banking/#{encode_path_segment(account_id)}/transactions/#{encode_path_segment(id)}"

          {:ok, append_query(path, query)}
        end

      template = @id_routes[route_name] ->
        with {:ok, id} <- required_param(params, "id") do
          path = String.replace(template, ":id", encode_path_segment(id))
          {:ok, append_query(path, query)}
        end

      path = @static_routes[route_name] ->
        {:ok, append_query(path, query)}

      true ->
        {:error, {:unknown_route, route_name}}
    end
  end

  @spec path!(route_name(), route_params(), route_opts()) :: String.t()
  def path!(name, params \\ %{}, opts \\ %{}) do
    case path(name, params, opts) do
      {:ok, path} -> path
      {:error, {:unknown_route, route}} -> raise ArgumentError, "Unknown Backfill route: #{route}"
      {:error, {:missing_param, param}} -> raise ArgumentError, "Backfill route requires #{param}"
    end
  end

  defp normalize_name(name) when is_atom(name), do: Atom.to_string(name)
  defp normalize_name(name) when is_binary(name), do: name
  defp normalize_name(name), do: to_string(name)

  defp normalize_map(nil), do: %{}
  defp normalize_map(value) when is_list(value), do: value |> Map.new() |> normalize_map()

  defp normalize_map(value) when is_map(value) do
    Map.new(value, fn {key, value} -> {normalize_key(key), value} end)
  end

  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key), do: to_string(key)

  defp required_param(params, key) when is_binary(key) do
    case Map.get(params, key) do
      nil -> {:error, {:missing_param, key}}
      "" -> {:error, {:missing_param, key}}
      value -> {:ok, to_string(value)}
    end
  end

  defp query_params(opts) do
    opts
    |> Map.get("query", Map.get(opts, :query, %{}))
    |> normalize_map()
  end

  defp append_query(path, query) do
    case encode_query(query) do
      "" -> path
      encoded -> path <> "?" <> encoded
    end
  end

  defp encode_query(query) do
    query
    |> Enum.flat_map(fn {key, value} -> query_pairs(to_string(key), value) end)
    |> URI.encode_query()
  end

  defp query_pairs(_key, nil), do: []

  defp query_pairs(key, values) when is_list(values) do
    Enum.flat_map(values, &query_pairs(key, &1))
  end

  defp query_pairs(key, value), do: [{key, stringify_query_value(value)}]

  defp stringify_query_value(value) when is_binary(value), do: value
  defp stringify_query_value(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify_query_value(value), do: to_string(value)

  defp encode_path_segment(value), do: URI.encode_www_form(to_string(value))
end

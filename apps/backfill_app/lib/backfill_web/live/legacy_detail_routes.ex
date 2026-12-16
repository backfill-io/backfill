# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.LegacyDetailRoutes do
  @moduledoc "Redirects bookmarked list selections on both initial loads and LiveView navigation."
  use BackfillWeb, :verified_routes

  import Phoenix.LiveView, only: [attach_hook: 4, redirect: 2]

  alias BackfillWeb.{
    AccountRegisterLive,
    Canonical,
    ChartOfAccountsLive,
    ClassesLive,
    ImportJobHistoryLive,
    LedgerExplorerLive,
    LocationsLive
  }

  alias Plug.Conn.Query

  @record_lists ~w(/inbox /invoices /customers /vendors /payments /payouts /expenses
                   /sales-receipts /quotes /sales-orders /credit-memos /refund-receipts
                   /deposits /transfers /vendor-bills /purchase-orders /bill-payments
                   /vendor-credits /items)

  @editors %{
    ChartOfAccountsLive => "/ledger/accounts",
    ClassesLive => "/dimensions",
    LocationsLive => "/dimensions/locations",
    Canonical.ItemLive => "/items"
  }

  defguardp valid_id(id) when is_binary(id) and id not in ["", ".", "..", "new"]

  def on_mount(:default, :not_mounted_at_router, _session, socket), do: {:cont, socket}

  def on_mount(:default, _params, _session, socket) do
    {:cont, attach_hook(socket, :legacy_detail_routes, :handle_params, &redirect_legacy/3)}
  end

  defp redirect_legacy(params, uri, socket) do
    case destination(socket.view, socket.assigns.live_action, params, uri) do
      nil -> {:cont, socket}
      path -> {:halt, redirect(socket, to: path)}
    end
  end

  defp destination(LedgerExplorerLive, :index, params, _uri) do
    filters = Map.drop(params, ~w(view entry action account_id))

    case params do
      %{"view" => "trial_balance", "account_id" => id} when valid_id(id) ->
        ~p"/ledger/trial-balance/#{id}?#{filters}"

      %{"view" => "trial_balance"} ->
        ~p"/ledger/trial-balance?#{filters}"

      %{"action" => "new"} ->
        ~p"/ledger/entries/new?#{filters}"

      %{"entry" => id} when valid_id(id) ->
        entry_path(id, params["action"], filters)

      %{"view" => "entries"} ->
        ~p"/ledger?#{filters}"

      _ ->
        nil
    end
  end

  defp destination(AccountRegisterLive, :index, %{"id" => account, "entry" => id} = params, _uri)
       when valid_id(id) do
    ~p"/ledger/accounts/#{account}/entries/#{id}?#{Map.drop(params, ~w(id entry))}"
  end

  defp destination(ImportJobHistoryLive, :index, %{"job_id" => id} = params, _uri)
       when valid_id(id) do
    ~p"/imports/#{id}?#{Map.delete(params, "job_id")}"
  end

  defp destination(view, action, %{"action" => mode} = params, _uri)
       when is_map_key(@editors, view) and action in [:index, :show] and mode in ["new", "edit"] do
    base = Map.fetch!(@editors, view)
    key = if view == ChartOfAccountsLive, do: "account", else: "id"
    filters = Map.drop(params, [key, "action"])

    case {mode, params[key]} do
      {"new", _} ->
        with_filters(base <> "/new", filters)

      {"edit", id} when valid_id(id) ->
        with_filters(base <> "/" <> URI.encode_www_form(id) <> "/edit", filters)

      _ ->
        nil
    end
  end

  # EntityListPane used the shorter /bills prefix for vendor bills.
  defp destination(Canonical.VendorBillLive, :legacy_index, params, _uri) do
    case Map.pop(params, "id") do
      {id, filters} when valid_id(id) -> ~p"/vendor-bills/#{id}?#{filters}"
      {_, filters} -> ~p"/vendor-bills?#{filters}"
    end
  end

  defp destination(_view, :index, %{"id" => id} = params, uri) when valid_id(id) do
    base = uri |> URI.parse() |> Map.fetch!(:path) |> String.trim_trailing("/")

    if base in @record_lists do
      with_filters(base <> "/" <> URI.encode_www_form(id), Map.delete(params, "id"))
    end
  end

  defp destination(_view, _action, _params, _uri), do: nil

  defp entry_path(id, "edit", filters), do: ~p"/ledger/entries/#{id}/edit?#{filters}"
  defp entry_path(id, "duplicate", filters), do: ~p"/ledger/entries/#{id}/duplicate?#{filters}"
  defp entry_path(id, _action, filters), do: ~p"/ledger/entries/#{id}?#{filters}"

  defp with_filters(path, params) when map_size(params) == 0, do: path
  defp with_filters(path, params), do: path <> "?" <> Query.encode(params)
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ListPage.State do
  @moduledoc """
  Coordinates URL-driven list loading and page-local bulk selection.

  Detail navigation reuses the current list when its query is unchanged. Query
  changes always reload, including changes made while a detail pane is open.
  Returning to the index or leaving an edit/create form refreshes persisted data.
  """

  import Phoenix.Component, only: [assign: 3]

  alias BackfillWeb.Helpers.ListPage.BulkActions

  @query_assigns [:filters, :sort_field, :sort_dir, :group_by, :page, :per_page]
  @common_params ~w(id action sort cols group page)

  @doc "Parse the current URL and load rows when the query or navigation requires it."
  def load(socket, params, parse_fn, load_fn, opts) do
    filter_params =
      Enum.map(Keyword.fetch!(opts, :filter_spec), fn
        {_key, {param, _type}} -> param
        {_key, param} -> param
      end)

    socket =
      socket
      |> parse_fn.(params)
      |> assign(:list_extra_params, Map.drop(params, @common_params ++ filter_params))

    refresh? =
      socket.assigns.live_action == :index or
        socket.assigns[:list_live_action] in [:new, :edit] or
        socket.assigns[:list_query_key] != query_key(socket)

    socket =
      if refresh?,
        do: reload(socket, load_fn, Keyword.fetch!(opts, :resource_name)),
        else: socket

    assign(socket, :list_live_action, socket.assigns.live_action)
  end

  @doc """
  Refresh rows and record their query, including preloads needed to choose a row
  during keyboard page navigation. Bulk selection belongs only to these rows.
  """
  def reload(socket, load_fn, resource_name) do
    key = query_key(socket)

    socket =
      if socket.assigns[:list_query_key] != key do
        socket
        |> assign(:selected_ids, MapSet.new())
        |> BulkActions.cancel_bulk_action()
      else
        socket
      end

    socket = load_fn.(socket)
    visible_ids = MapSet.new(socket.assigns[resource_name], &to_string(&1.id))
    selected_ids = MapSet.intersection(socket.assigns.selected_ids, visible_ids)

    socket
    |> assign(:selected_ids, selected_ids)
    |> assign(:list_query_key, key)
  end

  defp query_key(socket) do
    {socket.assigns.tenant.id, socket.assigns[:actor], Map.take(socket.assigns, @query_assigns),
     socket.assigns[:list_extra_params] || %{}}
  end
end

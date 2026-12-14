# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ListPage.Pagination do
  @moduledoc """
  Shared pagination event handling for list views.

  Provides reusable functions for page navigation events
  that are identical across all canonical LiveViews.

  ## Usage

      import BackfillWeb.Helpers.ListPage.Pagination

      def handle_event("change_page", %{"page" => page}, socket) do
        {:noreply, socket |> change_page(page) |> push_url_params()}
      end

      def handle_event("next_page", _params, socket) do
        {:noreply, socket |> next_page() |> push_url_params()}
      end

      def handle_event("prev_page", _params, socket) do
        {:noreply, socket |> prev_page() |> push_url_params()}
      end
  """

  alias Backfill.Documents.ListPage
  alias Backfill.Finance.DirectoryList
  alias Backfill.Finance.ListFilterSpec
  alias Backfill.Resources.Finance.Customer
  alias Backfill.Resources.Finance.Vendor
  import Phoenix.Component, only: [assign: 2, assign: 3]

  @doc "Read the same ID filters for the list, immediate export and queued export."
  def id_values(assigns, id_filters) do
    Map.new(id_filters, fn {key, assign} -> {key, assigns[assign]} end)
  end

  @doc "Build the same actor-scoped, filtered and sorted query for the list and its export."
  def query(socket, scope, build) do
    assigns = socket.assigns
    filters = Map.merge(assigns.filters, id_values(assigns, ListFilterSpec.ids(scope)))
    build.(assigns.tenant.id, assigns[:actor], filters, {assigns.sort_field, assigns.sort_dir})
  end

  @doc "Batch the party names used to group and render just this page."
  def load_with_parties(socket, query, {rows_key, groups_key}, party, group_rows) do
    {resource, id, parties} =
      case party do
        :customer -> {Customer, :customer_id, :customers}
        :vendor -> {Vendor, :vendor_id, :vendors}
      end

    load(socket, query, [{rows_key, []}, {groups_key, nil}, {parties, []}], fn socket, rows ->
      directory =
        DirectoryList.page_parties(
          resource,
          socket.assigns.tenant.id,
          socket.assigns.actor,
          Enum.map(rows, &Map.get(&1, id))
        )

      grouped = if group = socket.assigns.group_by, do: group_rows.(rows, group, directory)

      assign(socket, [{rows_key, rows}, {groups_key, grouped}, {parties, directory}])
    end)
  end

  @doc "Load a tenant-scoped result page into a single list assign."
  def load(socket, query, key) when is_atom(key) do
    load(socket, query, [{key, []}], &assign(&1, key, &2))
  end

  @doc "Assign pagination and let the caller project the rows. Clear dependent assigns on failure."
  def load(socket, query, empty_assigns, assign_rows) do
    per_page = socket.assigns.per_page

    case ListPage.read(query, socket.assigns.page, per_page) do
      {:ok, rows, count} ->
        socket
        |> assign(total_count: count, total_pages: max(1, ceil(count / per_page)))
        |> assign_rows.(rows)

      {:error, _reason} ->
        socket
        |> assign(total_count: 0, total_pages: 1)
        |> assign(empty_assigns)
    end
  end

  @doc """
  Navigate to a specific page number.

  Parses the page string and updates the assign. URL handling loads the rows.
  """
  @spec change_page(Phoenix.LiveView.Socket.t(), String.t() | integer()) ::
          Phoenix.LiveView.Socket.t()
  def change_page(socket, page) when is_binary(page) do
    change_page(socket, String.to_integer(page))
  end

  def change_page(socket, page) when is_integer(page) do
    assign(socket, :page, page)
  end

  @doc """
  Navigate to the next page (capped at total_pages).
  """
  @spec next_page(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def next_page(socket) do
    page = min(socket.assigns.total_pages, socket.assigns.page + 1)

    assign(socket, :page, page)
  end

  @doc """
  Navigate to the previous page (minimum 1).
  """
  @spec prev_page(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def prev_page(socket) do
    page = max(1, socket.assigns.page - 1)

    assign(socket, :page, page)
  end
end

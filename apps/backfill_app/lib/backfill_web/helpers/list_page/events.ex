# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ListPage.Events do
  @moduledoc """
  Shared event handler functions for canonical list page LiveViews.

  Each function takes a socket (and optional params) and returns `{:noreply, socket}`,
  so LiveViews can delegate directly from their `handle_event/3` callbacks.

  ## Usage

      alias BackfillWeb.Helpers.ListPage.Events

      def handle_event("toggle_group", params, socket) do
        Events.toggle_group(socket, params)
      end

      def handle_event("sort_change", %{"field" => field}, socket) do
        Events.sort_change(socket, field, &push_url_params/1)
      end
  """

  alias BackfillWeb.CsvExportDownloadController
  alias BackfillWeb.Helpers.JournalEntries
  alias BackfillWeb.Helpers.ListPage.{Parsing, Sorting}
  alias BackfillWeb.ListViewConfig

  @doc "Run the scoped export and deliver its signed download URL to the browser."
  def export_csv(socket, export) do
    tenant_id = socket.assigns.tenant.id
    {:ok, id, name, count} = export.(tenant_id)
    url = CsvExportDownloadController.download_url(tenant_id, id, name)

    {:noreply,
     socket
     |> Phoenix.LiveView.push_event("download_url", %{url: url})
     |> Phoenix.LiveView.put_flash(:success, "Exported #{count} records to CSV")}
  rescue
    error ->
      {:noreply,
       Phoenix.LiveView.put_flash(socket, :error, "Export failed: #{Exception.message(error)}")}
  end

  def toggle_group(socket, %{"group" => group_key}) do
    collapsed = socket.assigns.collapsed_groups

    collapsed =
      if MapSet.member?(collapsed, group_key) do
        MapSet.delete(collapsed, group_key)
      else
        MapSet.put(collapsed, group_key)
      end

    {:noreply, Phoenix.Component.assign(socket, :collapsed_groups, collapsed)}
  end

  def toggle_detail_expand(socket) do
    {:noreply,
     Phoenix.Component.assign(socket, :detail_expanded, !socket.assigns.detail_expanded)}
  end

  def select_party_filter(socket, key, id, push_url) do
    {:noreply,
     socket
     |> Phoenix.Component.assign(key, if(id in [nil, ""], do: nil, else: id))
     |> Phoenix.Component.assign(:page, 1)
     |> push_url.()}
  end

  def change_tab(socket, %{"tab" => tab}) do
    socket = Phoenix.Component.assign(socket, :active_tab, tab)
    record = socket.assigns[socket.assigns[:detail_record_key]]

    case {tab, record} do
      {"ledger", %{id: id}} -> {:noreply, JournalEntries.load_for_document(socket, id)}
      _ -> {:noreply, socket}
    end
  end

  def toggle_group_sort_popover(socket) do
    {:noreply,
     Phoenix.Component.assign(
       socket,
       :show_group_sort_popover,
       !socket.assigns.show_group_sort_popover
     )}
  end

  def close_group_sort_popover(socket) do
    {:noreply, Phoenix.Component.assign(socket, :show_group_sort_popover, false)}
  end

  def toggle_column_picker(socket) do
    {:noreply,
     Phoenix.Component.assign(
       socket,
       :show_column_picker,
       !socket.assigns.show_column_picker
     )}
  end

  def close_column_picker(socket) do
    {:noreply, Phoenix.Component.assign(socket, :show_column_picker, false)}
  end

  # ============================================================================
  # Parameterized handlers (need load_fn or config_module)
  # ============================================================================

  def change_group(socket, %{"field" => field}, push_url_fn) do
    group_by = if field == "", do: nil, else: field

    socket =
      socket
      |> Phoenix.Component.assign(:group_by, group_by)
      |> Phoenix.Component.assign(:collapsed_groups, MapSet.new())
      |> push_url_fn.()

    {:noreply, socket}
  end

  def sort_change(socket, field, push_url_fn) do
    {new_field, new_dir} =
      if socket.assigns.sort_field == field do
        {field, toggle_sort_dir(socket.assigns.sort_dir)}
      else
        {field, :asc}
      end

    socket =
      socket
      |> Phoenix.Component.assign(:sort_field, new_field)
      |> Phoenix.Component.assign(:sort_dir, new_dir)
      |> push_url_fn.()

    {:noreply, socket}
  end

  def change_sort(socket, %{"field" => field}, push_url_fn),
    do: sort_change(socket, field, push_url_fn)

  def apply_group_sort(socket, params, push_url_fn) do
    group = params["group"]
    group = if group == "", do: nil, else: group
    sort_field = params["sort_field"] || socket.assigns.sort_field
    sort_dir = if params["sort_dir"] == "desc", do: :desc, else: :asc

    socket =
      socket
      |> Phoenix.Component.assign(:group_by, group)
      |> Phoenix.Component.assign(:sort_field, sort_field)
      |> Phoenix.Component.assign(:sort_dir, sort_dir)
      |> Phoenix.Component.assign(:show_group_sort_popover, false)
      |> Phoenix.Component.assign(:collapsed_groups, MapSet.new())
      |> push_url_fn.()

    {:noreply, socket}
  end

  def toggle_column(socket, %{"column" => column_id}, push_url_fn) do
    visible = socket.assigns.visible_columns

    visible =
      if column_id in visible do
        List.delete(visible, column_id)
      else
        visible ++ [column_id]
      end

    socket =
      socket
      |> Phoenix.Component.assign(:visible_columns, visible)
      |> push_url_fn.()

    {:noreply, socket}
  end

  def reset_columns(socket, config_module, push_url_fn) do
    socket =
      socket
      |> Phoenix.Component.assign(:visible_columns, config_module.default_visible_columns())
      |> push_url_fn.()

    {:noreply, socket}
  end

  def show_all_columns(socket, config_module, push_url_fn) do
    all = ListViewConfig.all_column_ids(config_module)

    socket =
      socket
      |> Phoenix.Component.assign(:visible_columns, all)
      |> push_url_fn.()

    {:noreply, socket}
  end

  @doc "Apply a form's filter fields, preserving omitted values for partial submissions."
  def apply_filters(socket, params, spec, push_url, opts \\ []) do
    previous = if opts[:replace], do: %{}, else: socket.assigns.filters

    filters =
      Map.new(spec, fn
        {key, {_param, :date}} ->
          {key, Parsing.parse_date(params[to_string(key)]) || previous[key]}

        field ->
          key = if is_atom(field), do: field, else: elem(field, 0)
          {key, params[to_string(key)] || previous[key] || ""}
      end)

    updated =
      socket |> Phoenix.Component.assign(:filters, filters) |> Phoenix.Component.assign(:page, 1)

    updated = Phoenix.Component.assign(updated, Keyword.get(opts, :reset, []))

    updated =
      if opts[:oldest_first] && (socket.assigns.filters[:status] || "") != filters[:status] do
        Phoenix.Component.assign(
          updated,
          :sort_dir,
          Sorting.default_direction_for_status(filters.status, opts[:oldest_first])
        )
      else
        updated
      end

    {:noreply, push_url.(updated)}
  end

  def reset_filters(socket, spec, push_url, reset \\ []) do
    filters = Map.new(spec, fn {key, _} -> {key, ""} end)

    {:noreply,
     socket
     |> Phoenix.Component.assign(reset)
     |> Phoenix.Component.assign(filters: filters, page: 1)
     |> push_url.()}
  end

  def filter_change(socket, filters, push_url_fn) do
    socket =
      socket
      |> Phoenix.Component.assign(:filters, filters)
      |> Phoenix.Component.assign(:page, 1)
      |> Phoenix.Component.assign(:selected_id, nil)
      |> clear_selected_record(socket)
      |> push_url_fn.()

    {:noreply, socket}
  end

  def clear_filters(socket, push_url_fn), do: reset_filters(socket, [], push_url_fn)

  def close_detail(socket, push_url_fn) do
    socket =
      socket
      |> Phoenix.Component.assign(:selected_id, nil)
      |> clear_selected_record(socket)
      |> push_url_fn.()

    {:noreply, socket}
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp toggle_sort_dir(:asc), do: :desc
  defp toggle_sort_dir(:desc), do: :asc

  # Clear the selected_<resource> assign by finding it dynamically
  defp clear_selected_record(socket, original_socket) do
    # Find selected_* keys (excluding selected_id, selected_ids, selected_view_id, etc.)
    selected_key =
      original_socket.assigns
      |> Map.keys()
      |> Enum.find(fn key ->
        key_str = Atom.to_string(key)

        String.starts_with?(key_str, "selected_") and
          key not in [
            :selected_id,
            :selected_ids,
            :selected_view_id,
            :selected_records_for_modal
          ]
      end)

    if selected_key do
      Phoenix.Component.assign(socket, selected_key, nil)
    else
      socket
    end
  end
end

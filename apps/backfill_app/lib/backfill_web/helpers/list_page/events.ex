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

  alias Backfill.{Actor, Permissions}
  alias Backfill.Csv.{ExportFile, ListExport}
  alias Backfill.Workers.CsvExportWorker
  alias BackfillWeb.CsvExportDownloadController
  alias BackfillWeb.Helpers.JournalEntries
  alias BackfillWeb.Helpers.ListPage.{Pagination, Parsing, Sorting}
  alias BackfillWeb.ListViewConfig
  alias BackfillWeb.Live.UserAuthHooks

  @doc "Export small lists immediately. Bound the synchronous path even if the page count is stale."
  def export_csv(socket, contract, id_filters, build_query) do
    UserAuthHooks.with_fresh_actor(socket, &start_export(&1, contract, id_filters, build_query))
  rescue
    _ -> deliver(socket, :error)
  end

  defp start_export(socket, contract, id_filters, build_query) do
    assigns = socket.assigns
    Permissions.authorize_tenant!(assigns.actor, assigns.tenant.id, "finance:read")
    threshold = ExportFile.batch_size()

    cond do
      assigns[:pending_csv] ->
        queued(socket)

      assigns.total_count > threshold ->
        enqueue(socket, contract, id_filters)

      true ->
        query = build_query.(socket)

        case ListExport.export(contract, query, assigns.actor, max_rows: threshold) do
          {:error, :max_rows_exceeded} -> enqueue(socket, contract, id_filters)
          result -> deliver(socket, result)
        end
    end
  end

  defp enqueue(socket, contract, id_filters) do
    assigns = socket.assigns
    actor = assigns.actor
    ids = Pagination.id_values(assigns, id_filters)

    args = %{
      "export_id" => Ecto.UUID.generate(),
      "tenant_id" => assigns.tenant.id,
      "user_id" => Actor.user_id(actor),
      "membership_id" => Actor.tenant_user_id(actor),
      "impersonator_id" => actor.impersonator && actor.impersonator.id,
      "table" => ListExport.table(contract),
      "filters" => Map.merge(assigns.filters, ids),
      "sort" => [assigns.sort_field, to_string(assigns.sort_dir)]
    }

    topic = CsvExportWorker.topic(args)
    :ok = Phoenix.PubSub.subscribe(Backfill.PubSub, topic)

    try do
      Oban.insert!(CsvExportWorker.new(args))
      socket |> Phoenix.Component.assign(:pending_csv, topic) |> queued()
    rescue
      _ ->
        Phoenix.PubSub.unsubscribe(Backfill.PubSub, topic)
        deliver(socket, :error)
    end
  end

  defp queued(socket) do
    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :info,
       "Preparing CSV. Keep this page open for the download."
     )}
  end

  def export_finished(%{assigns: %{pending_csv: topic}} = socket, topic, result)
      when is_binary(topic) do
    Phoenix.PubSub.unsubscribe(Backfill.PubSub, topic)

    socket
    |> Phoenix.Component.assign(:pending_csv, nil)
    |> Phoenix.LiveView.clear_flash(:info)
    |> UserAuthHooks.with_fresh_actor(&deliver(&1, result))
  end

  def export_finished(socket, _, _), do: {:noreply, socket}

  defp deliver(socket, {:ok, id, name, count}) do
    url = CsvExportDownloadController.download_url(socket.assigns.tenant.id, id, name)

    {:noreply,
     socket
     |> Phoenix.LiveView.push_event("download_url", %{url: url})
     |> Phoenix.LiveView.put_flash(:success, "Exported #{count} records to CSV")}
  end

  defp deliver(socket, _) do
    {:noreply, Phoenix.LiveView.put_flash(socket, :error, "CSV export failed. Please try again.")}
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
    filters = Map.new(spec, &filter_value(&1, params, socket.assigns.filters))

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

  defp filter_value({key, {_param, :date}}, params, previous) do
    case Map.fetch(params, to_string(key)) do
      {:ok, value} -> {key, Parsing.parse_date(value)}
      :error -> {key, previous[key]}
    end
  end

  defp filter_value({key, _param}, params, previous) do
    {key, params[to_string(key)] || previous[key] || ""}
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

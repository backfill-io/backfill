# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ListPage.SavedViews do
  @moduledoc """
  Shared saved views event handling for list views.

  Extracts the identical saved view CRUD pattern duplicated across
  all canonical LiveViews into reusable functions.

  ## Usage

  Configure saved views for your LiveView:

      @saved_views_config %{
        scope: :vendors,
        base_path: "/vendors",
        filter_keys: %{"search" => :search, "source" => :source}
      }

  Then delegate event handlers:

      def handle_event("load_saved_view", params, socket) do
        {:noreply, load_saved_view(socket, params, @saved_views_config)}
      end

      def handle_event("save_current_view", params, socket) do
        {:noreply, save_current_view(socket, params, @saved_views_config)}
      end

      def handle_event("delete_saved_view", params, socket) do
        {:noreply, delete_saved_view(socket, params)}
      end

  Simple events can be handled inline (clear, open/close modal).
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_patch: 2, put_flash: 3]

  alias Backfill.Domains.Platform

  @doc "Save list fields and separate ID assigns under their public URL keys."
  def config(spec, base_path) do
    fields = Map.new(spec.fields, fn {key, url} -> {url, key} end)
    ids = Map.new(spec.ids, fn {id, name} -> {Atom.to_string(id), {:assign, name}} end)

    %{
      scope: spec.scope,
      base_path: base_path,
      url_keys: spec.aliases,
      filter_keys: Map.merge(fields, ids)
    }
  end

  @doc """
  Load saved views for the given scope into socket assigns.

  ## Config

  - `:scope` - The saved view scope atom (e.g., `:vendors`, `:customers`)
  """
  @spec load_saved_views(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def load_saved_views(socket, config) do
    scope = Map.fetch!(config, :scope)
    tenant_id = socket.assigns.tenant.id

    views =
      case Platform.list_saved_views_for_scope(scope, tenant: tenant_id) do
        {:ok, views} -> views
        _ -> []
      end

    assign(socket, :saved_views, views)
  end

  @doc """
  Handle the "load_saved_view" event.

  Finds the view, converts its filters to URL params, and pushes a patch.
  """
  @spec load_saved_view(Phoenix.LiveView.Socket.t(), map(), map()) ::
          Phoenix.LiveView.Socket.t()
  def load_saved_view(socket, %{"id" => view_id}, config) do
    base_path = Map.fetch!(config, :base_path)
    url_keys = Map.get(config, :url_keys, %{})

    case Enum.find(socket.assigns.saved_views, &(&1.id == view_id)) do
      nil ->
        put_flash(socket, :error, "View not found")

      view ->
        # If a view contains both formats, prefer a non-empty URL key over its alias.
        filters = Map.reject(view.filters, fn {_key, value} -> value in [nil, ""] end)

        params =
          Map.new(filters, fn {key, value} ->
            url_key = Map.get(url_keys, key, key)
            {url_key, Map.get(filters, url_key, value)}
          end)

        socket
        |> assign(:selected_view_id, view_id)
        |> push_patch(to: "#{base_path}?#{URI.encode_query(params)}")
    end
  end

  @doc """
  Handle the "save_current_view" event.

  Creates a new saved view from the current filter state.
  """
  @spec save_current_view(Phoenix.LiveView.Socket.t(), map(), map()) ::
          Phoenix.LiveView.Socket.t()
  def save_current_view(socket, params, config) do
    scope = Map.fetch!(config, :scope)
    filter_keys = Map.fetch!(config, :filter_keys)
    name = Map.get(params, "name", "") |> String.trim()
    description = Map.get(params, "description", "") |> String.trim()
    is_default = Map.get(params, "is_default") == "true"

    if name == "" do
      put_flash(socket, :error, "View name is required")
    else
      filters = current_filters_to_map(socket.assigns, filter_keys)

      attrs = %{
        tenant_id: socket.assigns.tenant.id,
        scope: scope,
        name: name,
        description: if(description == "", do: nil, else: description),
        filters: filters,
        is_default: is_default
      }

      case Platform.create_saved_view(attrs,
             tenant: socket.assigns.tenant.id,
             actor: socket.assigns[:actor]
           ) do
        {:ok, view} ->
          socket
          |> assign(:show_save_modal, false)
          |> assign(:selected_view_id, view.id)
          |> load_saved_views(config)
          |> put_flash(:success, "View \"#{name}\" saved")

        {:error, _changeset} ->
          put_flash(socket, :error, "Could not save view. Name may already exist.")
      end
    end
  end

  @doc """
  Handle the "delete_saved_view" event.
  """
  @spec delete_saved_view(Phoenix.LiveView.Socket.t(), map(), map()) ::
          Phoenix.LiveView.Socket.t()
  def delete_saved_view(socket, %{"id" => view_id}, config) do
    case Platform.get_saved_view(view_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, view} ->
        case Platform.destroy_saved_view(view,
               tenant: socket.assigns.tenant.id,
               actor: socket.assigns[:actor]
             ) do
          :ok ->
            selected_view_id =
              if socket.assigns.selected_view_id == view_id,
                do: nil,
                else: socket.assigns.selected_view_id

            socket
            |> assign(:selected_view_id, selected_view_id)
            |> load_saved_views(config)
            |> put_flash(:success, "View deleted")

          {:error, _} ->
            put_flash(socket, :error, "Could not delete view")
        end

      {:error, _} ->
        put_flash(socket, :error, "View not found")
    end
  end

  # Convert the current socket filter assigns to a persistable map.
  # ID filters are held directly on the socket, separate from assigns.filters.
  defp current_filters_to_map(assigns, filter_keys) do
    Enum.reduce(filter_keys, %{}, fn {saved_key, key}, acc ->
      value =
        case key do
          {:assign, name} -> assigns[name]
          name -> assigns.filters[name]
        end

      if value in [nil, ""] do
        acc
      else
        Map.put(acc, saved_key, value)
      end
    end)
  end
end

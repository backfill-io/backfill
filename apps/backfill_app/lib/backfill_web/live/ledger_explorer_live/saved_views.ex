# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.SavedViews do
  @moduledoc """
  Saved view event handlers and helpers for LedgerExplorerLive.

  All public handle_* functions accept `(params, socket)` and return
  `{:noreply, socket}` — intended to be called from
  `LedgerExplorerLive.handle_event/3`.
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2]
  import Phoenix.Component, only: [assign: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Domains.Platform
  alias BackfillWeb.LedgerExplorerLive.Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  def handle_load_saved_view(%{"id" => view_id}, socket) do
    case Enum.find(socket.assigns.saved_views, &(&1.id == view_id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "View not found")}

      view ->
        params = ledger_filters_to_url_params(view.filters, view.scope)

        {:noreply,
         socket |> assign(:selected_view_id, view_id) |> push_patch(to: ~p"/ledger?#{params}")}
    end
  end

  def handle_clear_saved_view(_, socket) do
    path =
      if socket.assigns.view == :trial_balance,
        do: ~p"/ledger?view=trial_balance",
        else: ~p"/ledger"

    {:noreply,
     socket
     |> assign(:selected_view_id, nil)
     |> push_patch(to: path)}
  end

  def handle_open_save_view_modal(_, socket) do
    {:noreply, assign(socket, :show_save_modal, true)}
  end

  def handle_close_save_view_modal(_, socket) do
    {:noreply, assign(socket, :show_save_modal, false)}
  end

  def handle_save_current_view(params, socket) do
    name = Map.get(params, "name", "") |> String.trim()
    description = Map.get(params, "description", "") |> String.trim()
    is_default = Map.get(params, "is_default") == "true"

    if name == "" do
      {:noreply, put_flash(socket, :error, "View name is required")}
    else
      scope = Views.view_to_scope(socket.assigns.view)
      filters = ledger_current_filters_to_map(socket.assigns)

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
          {:noreply,
           socket
           |> assign(:show_save_modal, false)
           |> assign(:selected_view_id, view.id)
           |> load_saved_views()
           |> put_flash(:success, "View \"#{name}\" saved")}

        {:error, _changeset} ->
          {:noreply, put_flash(socket, :error, "Could not save view. Name may already exist.")}
      end
    end
  end

  def handle_delete_saved_view(%{"id" => view_id}, socket) do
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

            {:noreply,
             socket
             |> assign(:selected_view_id, selected_view_id)
             |> load_saved_views()
             |> put_flash(:success, "View deleted")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Could not delete view")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "View not found")}
    end
  end

  # ============================================================================
  # Public Helpers (called from mount / handle_params)
  # ============================================================================

  def load_saved_views(socket) do
    tenant_id = socket.assigns.tenant.id
    scope = Views.view_to_scope(socket.assigns.view)

    views =
      case Platform.list_saved_views_for_scope(scope,
             tenant: tenant_id,
             actor: socket.assigns[:actor]
           ) do
        {:ok, views} -> views
        _ -> []
      end

    assign(socket, :saved_views, views)
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp ledger_current_filters_to_map(assigns) do
    base =
      case assigns.view do
        :entries ->
          %{
            "date_from" => assigns.date_from,
            "date_to" => assigns.date_to,
            "account_filter" => assigns.account_filter,
            "status_filter" => assigns.status_filter,
            "import_job_id" => assigns[:import_job_id]
          }

        :trial_balance ->
          %{
            "as_of" => Date.to_iso8601(assigns.trial_balance_as_of)
          }

        _ ->
          %{}
      end

    base
    |> Enum.reject(fn {_k, v} -> v == "" or is_nil(v) end)
    |> Map.new()
  end

  defp ledger_filters_to_url_params(filters, scope) do
    view =
      case scope do
        :ledger_entries -> "entries"
        :ledger_trial_balance -> "trial_balance"
        _ -> "entries"
      end

    url_key_map = %{
      "date_from" => :from,
      "date_to" => :to,
      "account_filter" => :account,
      "status_filter" => :status,
      "as_of" => :as_of,
      "as_of_date" => :as_of
    }

    filters
    |> Enum.reduce(%{view: view}, fn {key, value}, acc ->
      url_key = Map.get(url_key_map, key) || key
      Map.put(acc, url_key, value)
    end)
  end
end

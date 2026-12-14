# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ItemLive do
  @moduledoc """
  LiveView for displaying Item/Product canonical records.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Bulk selection and actions
  - Collapsible grouping by type/source/status
  - Column visibility controls
  - Saved views
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Helpers.ListPage.Events

  alias Backfill.Domains.Finance
  alias Backfill.Domains.Ledger
  alias Backfill.Finance.DirectoryList
  alias BackfillWeb.Canonical.ItemLive.Views
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Helpers.ListPage.UrlState
  alias BackfillWeb.ListConfigs.ItemListConfig
  import Backfill.MapUtils, only: [maybe_put: 3]
  import BackfillWeb.Helpers.ListPage.Parsing, only: [presence: 1, parse_decimal: 1]

  use BackfillWeb.ListPage,
    config_module: ItemListConfig,
    resource_name: :items,
    load_fn: :load_items,
    push_url_fn: :push_url_params,
    select_fn: :select_item,
    clear_fn: :clear_selection,
    selected_record_key: :item,
    contract: Backfill.Contracts.Surface.Item,
    saved_views: {:items, "/items"}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> Mount.init_list_assigns(
       config_module: ItemListConfig,
       resource_name: :items,
       selected_record_key: :item
     )
     |> assign(:panel_mode, nil)
     |> assign(:accounts, [])
     |> assign(:activity_timeline, [])
     |> assign(:accounts_tenant_id, nil)
     |> assign(:revenue_account_options, [])
     |> assign(:expense_account_options, [])
     |> assign(:asset_account_options, [])
     |> assign(:saved_views, [])
     |> then(fn socket ->
       if connected?(socket) do
         load_saved_views(socket)
       else
         socket
       end
     end), layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = __lp_ensure_list_loaded__(socket, params)

    # Handle action from live_action and URL
    socket = apply_action(socket, params["action"], params["id"])

    socket =
      if connected?(socket) and socket.assigns.panel_mode in [:view, :new, :edit] and
           socket.assigns.accounts_tenant_id != socket.assigns.tenant.id do
        load_accounts(socket)
      else
        socket
      end

    {:noreply, socket}
  end

  # ============================================================================
  # Handle Info (from SearchableSelect LiveComponent)
  # ============================================================================

  @impl true
  def handle_info({"account_selected", %{id: account_id, transaction_id: field}}, socket) do
    form_data = socket.assigns.form.source
    updated_data = Map.put(form_data, field, if(account_id == "", do: nil, else: account_id))
    {:noreply, assign(socket, :form, to_form(updated_data))}
  end

  defp apply_action(socket, "new", _id) do
    socket
    |> assign(:page_title, "New Item")
    |> assign(:panel_mode, :new)
    |> assign(:selected_id, nil)
    |> assign(:item, nil)
    |> assign(:activity_timeline, [])
    |> assign(:form, to_form(default_form_data()))
  end

  defp apply_action(socket, "edit", id) when is_binary(id) do
    case Finance.get_canonical_item(id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, item} ->
        socket
        |> assign(:page_title, "Edit Item • #{item.name || Formatting.truncate_id(item.id)}")
        |> assign(:panel_mode, :edit)
        |> assign(:selected_id, item.id)
        |> assign(:item, item)
        |> assign(:activity_timeline, [])
        |> assign(:form, to_form(item_to_form_data(item)))

      {:error, _} ->
        socket
        |> put_flash(:error, "Item not found")
        |> assign(:page_title, "Items")
        |> assign(:panel_mode, nil)
        |> assign(:selected_id, nil)
        |> assign(:item, nil)
        |> assign(:activity_timeline, [])
    end
  end

  defp apply_action(socket, nil, id) when is_binary(id) do
    # View mode - just display item detail
    case Finance.get_canonical_item(id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, item} ->
        socket
        |> assign(:page_title, "Item • #{item.name || Formatting.truncate_id(item.id)}")
        |> assign(:panel_mode, :view)
        |> assign(:selected_id, item.id)
        |> assign(:item, item)
        |> assign(:activity_timeline, [])

      {:error, _} ->
        socket
        |> put_flash(:error, "Item not found")
        |> assign(:page_title, "Items")
        |> assign(:panel_mode, nil)
        |> assign(:selected_id, nil)
        |> assign(:item, nil)
        |> assign(:activity_timeline, [])
    end
  end

  defp apply_action(socket, _action, _id) do
    socket
    |> assign(:page_title, "Items")
    |> assign(:panel_mode, nil)
    |> assign(:selected_id, nil)
    |> assign(:item, nil)
    |> assign(:activity_timeline, [])
  end

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(socket, params, @filter_spec, &push_url_params/1,
        reset: [selected_id: nil, item: nil, panel_mode: nil]
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"] do
    socket =
      case socket.assigns[:item] do
        %{id: id} -> ActivityHelpers.load_activity_timeline(socket, "item", id)
        _item -> socket
      end

    {:noreply, assign(socket, :active_tab, "activity")}
  end

  @impl true
  def handle_event("show_new_form", _, socket) do
    {:noreply, push_patch(socket, to: build_url(socket, action: "new"))}
  end

  @impl true
  def handle_event("edit_item", _, socket) do
    {:noreply,
     push_patch(socket, to: build_url(socket, id: socket.assigns.item.id, action: "edit"))}
  end

  @impl true
  def handle_event("delete_item", _, socket) do
    item = socket.assigns.item

    case Ash.destroy(item, tenant: socket.assigns.tenant.id, actor: socket.assigns[:actor]) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:success, "Item deleted successfully")
         |> push_patch(to: build_url(socket))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Could not delete item")}
    end
  end

  @impl true
  def handle_event("cancel_form", _, socket) do
    if socket.assigns.item do
      {:noreply, push_patch(socket, to: build_url(socket, id: socket.assigns.item.id))}
    else
      {:noreply, push_patch(socket, to: build_url(socket))}
    end
  end

  @impl true
  def handle_event("validate", %{"item" => params}, socket) do
    params = normalize_checkboxes(params)
    form = to_form(params)
    {:noreply, assign(socket, :form, form)}
  end

  @impl true
  def handle_event("save", %{"item" => params} = all_params, socket) do
    socket = assign(socket, :submitting, true)
    params = normalize_checkboxes(params)

    actor = socket.assigns[:actor]

    result =
      if socket.assigns.panel_mode == :edit do
        update_item(socket.assigns.item, params, socket.assigns.tenant, actor)
      else
        create_item(params, socket.assigns.tenant, actor)
      end

    case result do
      {:ok, item} ->
        action = if socket.assigns.panel_mode == :edit, do: "updated", else: "created"

        socket =
          socket
          |> assign(:submitting, false)
          |> put_flash(:success, "Item #{action} successfully")
          |> load_items()

        case all_params["save_action"] do
          "save" -> {:noreply, push_patch(socket, to: build_url(socket, id: item.id))}
          _close -> {:noreply, push_patch(socket, to: build_url(socket))}
        end

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Failed to save item: #{format_error(reason)}")}
    end
  end

  # ============================================================================
  # Selection Helpers
  # ============================================================================

  defp select_item(socket, id) do
    push_patch(socket, to: build_url(socket, id: id))
  end

  defp clear_selection(socket) do
    push_patch(socket, to: build_url(socket))
  end

  defp execute_bulk_action(socket, action, items) when is_binary(action) do
    case action do
      "activate" ->
        put_flash(socket, :info, "Activated #{length(items)} item(s)")

      "deactivate" ->
        put_flash(socket, :info, "Deactivated #{length(items)} item(s)")

      _ ->
        socket
    end
  end

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp build_export_query(socket) do
    Pagination.query(socket, :items, &DirectoryList.items/4)
  end

  defp load_items(socket) do
    Pagination.load(socket, build_export_query(socket), :items)
  end

  defp load_accounts(socket) do
    tenant = socket.assigns.tenant

    case Ledger.list_canonical_accounts(tenant: tenant.id, actor: socket.assigns[:actor]) do
      {:ok, accounts} ->
        sorted = Enum.sort_by(accounts, & &1.code)

        # Precompute hierarchical options for each category
        revenue_options =
          AccountOptions.hierarchical_account_options(sorted, filter_types: ["revenue"])

        expense_options =
          AccountOptions.hierarchical_account_options(sorted, filter_types: ["expense"])

        asset_options =
          AccountOptions.hierarchical_account_options(sorted, filter_types: ["asset"])

        socket
        |> assign(:accounts, sorted)
        |> assign(:accounts_tenant_id, tenant.id)
        |> assign(:revenue_account_options, revenue_options)
        |> assign(:expense_account_options, expense_options)
        |> assign(:asset_account_options, asset_options)

      {:error, _} ->
        socket
        |> assign(:accounts, [])
        |> assign(:accounts_tenant_id, nil)
        |> assign(:revenue_account_options, [])
        |> assign(:expense_account_options, [])
        |> assign(:asset_account_options, [])
    end
  end

  defp push_url_params(socket) do
    path = build_url(socket)
    push_patch(socket, to: path, replace: true)
  end

  defp build_url(socket, opts \\ []) do
    id = Keyword.get(opts, :id)
    action = Keyword.get(opts, :action)

    params =
      UrlState.build_list_params(socket, ItemListConfig, @filter_spec)
      |> maybe_put("action", action)

    cond do
      id && map_size(params) > 0 -> ~p"/items/#{id}?#{params}"
      id -> ~p"/items/#{id}"
      map_size(params) > 0 -> ~p"/items?#{params}"
      true -> ~p"/items"
    end
  end

  # ============================================================================
  # Form Helpers
  # ============================================================================

  defp default_form_data do
    %{
      "name" => "",
      "sku" => "",
      "item_type" => "service",
      "description" => "",
      "unit_label" => "",
      "is_sold" => "true",
      "is_purchased" => "false",
      "track_inventory" => "false",
      "unit_price" => "",
      "purchase_cost" => "",
      "quantity_on_hand" => "",
      "reorder_point" => "",
      "revenue_account_id" => "",
      "expense_account_id" => "",
      "asset_account_id" => "",
      "cogs_account_id" => "",
      "active" => "true"
    }
  end

  defp item_to_form_data(item) do
    %{
      "name" => item.name,
      "sku" => item.sku || "",
      "item_type" => to_string(item.item_type || :service),
      "description" => item.description || "",
      "unit_label" => item.unit_label || "",
      "is_sold" => if(item.is_sold, do: "true", else: "false"),
      "is_purchased" => if(item.is_purchased, do: "true", else: "false"),
      "track_inventory" => if(item.track_inventory, do: "true", else: "false"),
      "unit_price" => decimal_to_string(item.unit_price),
      "purchase_cost" => decimal_to_string(item.purchase_cost),
      "quantity_on_hand" => decimal_to_string(item.quantity_on_hand),
      "reorder_point" => decimal_to_string(item.reorder_point),
      "revenue_account_id" => item.revenue_account_id,
      "expense_account_id" => item.expense_account_id,
      "asset_account_id" => item.asset_account_id,
      "cogs_account_id" => item.cogs_account_id,
      "active" => if(item.active, do: "true", else: "false")
    }
  end

  defp normalize_checkboxes(params) do
    params
    |> Map.put_new("is_sold", "false")
    |> Map.put_new("is_purchased", "false")
    |> Map.put_new("track_inventory", "false")
    |> Map.put_new("active", "false")
  end

  defp create_item(params, tenant, actor) do
    canonical = %{
      "source_system" => "manual",
      "source_id" => "manual-#{System.system_time(:millisecond)}",
      "name" => params["name"],
      "sku" => presence(params["sku"]),
      "item_type" => params["item_type"] || "service",
      "description" => presence(params["description"]),
      "unit_label" => presence(params["unit_label"]),
      "is_sold" => params["is_sold"] == "true",
      "is_purchased" => params["is_purchased"] == "true",
      "track_inventory" => params["track_inventory"] == "true",
      "unit_price" => presence(params["unit_price"]),
      "purchase_cost" => presence(params["purchase_cost"]),
      "revenue_account_id" => presence(params["revenue_account_id"]),
      "expense_account_id" => presence(params["expense_account_id"]),
      "asset_account_id" => presence(params["asset_account_id"]),
      "cogs_account_id" => presence(params["cogs_account_id"]),
      "active" => params["active"] == "true"
    }

    Finance.create_canonical_item(
      %{tenant_id: tenant.id, canonical: canonical},
      tenant: tenant.id,
      actor: actor
    )
  end

  defp update_item(item, params, tenant, actor) do
    attrs = %{
      name: params["name"],
      sku: presence(params["sku"]),
      item_type: String.to_existing_atom(params["item_type"] || "service"),
      description: presence(params["description"]),
      unit_label: presence(params["unit_label"]),
      is_sold: params["is_sold"] == "true",
      is_purchased: params["is_purchased"] == "true",
      track_inventory: params["track_inventory"] == "true",
      unit_price: parse_decimal(params["unit_price"]),
      purchase_cost: parse_decimal(params["purchase_cost"]),
      quantity_on_hand: parse_decimal(params["quantity_on_hand"]),
      reorder_point: parse_decimal(params["reorder_point"]),
      revenue_account_id: presence(params["revenue_account_id"]),
      expense_account_id: presence(params["expense_account_id"]),
      asset_account_id: presence(params["asset_account_id"]),
      cogs_account_id: presence(params["cogs_account_id"]),
      active: params["active"] == "true"
    }

    item
    |> Ash.Changeset.for_update(:update, attrs, actor: actor)
    |> Ash.update(tenant: tenant.id)
  end

  defp decimal_to_string(nil), do: ""
  defp decimal_to_string(%Decimal{} = d), do: Decimal.to_string(d)
  defp decimal_to_string(value), do: to_string(value)

  defp format_error(%Ash.Error.Invalid{} = error) do
    error
    |> Map.get(:errors, [])
    |> Enum.map_join(", ", &format_single_error/1)
  end

  defp format_error(error) when is_exception(error), do: Exception.message(error)
  defp format_error(error), do: inspect(error)

  defp format_single_error(%{message: message}) when is_binary(message), do: message
  defp format_single_error(%{field: field, message: message}), do: "#{field}: #{message}"
  defp format_single_error(error) when is_exception(error), do: Exception.message(error)
  defp format_single_error(error), do: inspect(error)
end

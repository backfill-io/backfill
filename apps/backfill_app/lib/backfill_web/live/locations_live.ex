# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LocationsLive do
  @moduledoc """
  Locations management UI.

  List page with detail pane for creating and editing locations.
  Supports hierarchical display (parent/child), filtering, and source system badges.
  """
  use BackfillWeb, :live_view

  on_mount({BackfillWeb.Live.TenantPermission, "finance:read"})

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.Location
  alias BackfillWeb.Components.FilterPanel
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Helpers.TreeHelpers

  import BackfillWeb.Components.DimensionTabs

  require Ash.Query

  import Backfill.MapUtils, only: [maybe_put: 3]
  import BackfillWeb.Components.Modal

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant

    socket =
      socket
      |> assign(:page_title, "Dimensions • Locations")
      |> assign(:tenant, tenant)
      |> assign(:current_page, :dimensions)
      |> assign(:search, "")
      |> assign(:source_filter, "")
      |> assign(:status_filter, "")
      |> assign(:sort_by, :name)
      |> assign(:sort_order, :asc)
      # Detail pane state
      |> assign(:editing_location, nil)
      |> assign(:panel_mode, nil)
      |> assign(:detail_expanded, false)
      |> assign(:form_params, %{})
      # Delete confirmation
      |> assign(:confirm_delete_location, nil)
      |> assign(:locations, [])
      |> assign(:all_locations, [])
      |> assign(:location_tree, [])
      |> assign(:source_options, [])

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = filter_params(params)

    socket =
      socket
      |> assign(:list_params, filters)
      |> assign(:list_path, ~p"/dimensions/locations?#{filters}")
      |> assign(:new_path, ~p"/dimensions/locations/new?#{filters}")
      |> assign(:search, params["search"] || "")
      |> assign(:source_filter, params["source"] || "")
      |> assign(:status_filter, params["status"] || "")
      |> load_locations()
      |> apply_action(socket.assigns.live_action, params["id"])

    {:noreply, socket}
  end

  defp apply_action(socket, :new, _id) do
    socket
    |> assign(:panel_mode, :new)
    |> assign(:page_title, "New Location")
    |> assign(:editing_location, nil)
    |> assign(:form_params, %{})
  end

  defp apply_action(socket, :edit, id) do
    case Ledger.get_canonical_location(id, ledger_opts(socket)) do
      {:ok, loc} when not is_nil(loc) ->
        socket
        |> assign(:panel_mode, :edit)
        |> assign(:page_title, "Location • #{loc.name}")
        |> assign(:editing_location, loc)
        |> assign(:form_params, %{})

      _ ->
        socket
        |> assign(:panel_mode, nil)
        |> assign(:page_title, "Dimensions • Locations")
        |> assign(:editing_location, nil)
        |> put_flash(:error, "Location not found")
    end
  end

  defp apply_action(socket, :index, _id) do
    socket
    |> assign(:panel_mode, nil)
    |> assign(:page_title, "Dimensions • Locations")
    |> assign(:editing_location, nil)
  end

  # ── Events ─────────────────────────────────────────────────────────

  defp filter_params(params) do
    %{}
    |> maybe_put(:search, params["search"])
    |> maybe_put(:source, params["source"])
    |> maybe_put(:status, params["status"])
  end

  @impl true
  def handle_event("filter_change", params, socket) do
    {:noreply, push_patch(socket, to: ~p"/dimensions/locations?#{filter_params(params)}")}
  end

  @impl true
  def handle_event("clear_filters", _, socket) do
    {:noreply, push_patch(socket, to: ~p"/dimensions/locations")}
  end

  @impl true
  def handle_event("sort", %{"field" => field}, socket) do
    field_atom = String.to_existing_atom(field)

    {sort_by, sort_order} =
      if socket.assigns.sort_by == field_atom do
        {field_atom, if(socket.assigns.sort_order == :asc, do: :desc, else: :asc)}
      else
        {field_atom, :asc}
      end

    {:noreply,
     socket
     |> assign(:sort_by, sort_by)
     |> assign(:sort_order, sort_order)
     |> load_locations()}
  end

  @impl true
  def handle_event("show_new_form", _, socket) do
    {:noreply, push_patch(socket, to: socket.assigns.new_path)}
  end

  @impl true
  def handle_event("edit_location", %{"id" => id}, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/dimensions/locations/#{id}/edit?#{socket.assigns.list_params}")}
  end

  @impl true
  def handle_event("close_detail", _, socket) do
    {:noreply, push_patch(socket, to: socket.assigns.list_path)}
  end

  @impl true
  def handle_event("toggle_detail_expand", _params, socket) do
    {:noreply, assign(socket, :detail_expanded, !socket.assigns.detail_expanded)}
  end

  @impl true
  def handle_event("validate_location", %{"location" => params}, socket) do
    {:noreply, assign(socket, :form_params, params)}
  end

  @impl true
  def handle_event("create_location", %{"location" => params}, socket) do
    attrs = %{
      name: params["name"],
      parent_id: if(params["parent_id"] == "", do: nil, else: params["parent_id"]),
      active: true
    }

    case Ledger.create_location(attrs, ledger_opts(socket)) do
      {:ok, created} ->
        {:noreply,
         socket
         |> load_locations()
         |> put_flash(:success, "Location \"#{created.name}\" created")
         |> push_patch(to: socket.assigns.list_path)}

      {:error, %Ash.Error.Invalid{} = error} ->
        message =
          error
          |> Map.get(:errors, [])
          |> Enum.map_join(", ", & &1.message)

        {:noreply, put_flash(socket, :error, "Failed to create location: #{message}")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to create location: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("update_location", _params, %{assigns: %{editing_location: nil}} = socket) do
    {:noreply, put_flash(socket, :error, "Location not found")}
  end

  def handle_event("update_location", %{"location" => params}, socket) do
    loc = socket.assigns.editing_location

    attrs = %{
      name: params["name"],
      parent_id: if(params["parent_id"] == "", do: nil, else: params["parent_id"])
    }

    case Ledger.update_location(loc, attrs, ledger_opts(socket)) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> load_locations()
         |> put_flash(:success, "Location \"#{updated.name}\" updated")
         |> push_patch(to: socket.assigns.list_path)}

      {:error, %Ash.Error.Invalid{} = error} ->
        message =
          error
          |> Map.get(:errors, [])
          |> Enum.map_join(", ", & &1.message)

        {:noreply, put_flash(socket, :error, "Failed to update location: #{message}")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to update location: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("toggle_active", %{"id" => id}, socket) do
    opts = ledger_opts(socket)

    with {:ok, loc} <- Ledger.get_canonical_location(id, opts),
         {:ok, updated} <- toggle_location(loc, opts) do
      label = if updated.active, do: "activated", else: "deactivated"

      {:noreply,
       socket
       |> assign(
         :editing_location,
         if(socket.assigns.editing_location && socket.assigns.editing_location.id == loc.id,
           do: updated,
           else: socket.assigns.editing_location
         )
       )
       |> load_locations()
       |> put_flash(:success, "Location \"#{loc.name}\" #{label}")}
    else
      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to update location: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("request_delete", %{"id" => id}, socket) do
    case Ledger.get_canonical_location(id, ledger_opts(socket)) do
      {:ok, loc} ->
        {:noreply, assign(socket, :confirm_delete_location, loc)}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(:confirm_delete_location, nil)
         |> put_flash(:error, "Location not found")}
    end
  end

  @impl true
  def handle_event(
        "confirm_delete",
        _params,
        %{assigns: %{confirm_delete_location: nil}} = socket
      ) do
    {:noreply, put_flash(socket, :error, "Location not found")}
  end

  def handle_event("confirm_delete", _, socket) do
    loc = socket.assigns.confirm_delete_location

    case Ledger.destroy_location(loc, ledger_opts(socket)) do
      :ok ->
        {:noreply,
         socket
         |> assign(:confirm_delete_location, nil)
         |> load_locations()
         |> put_flash(:success, "Location \"#{loc.name}\" deleted")
         |> push_patch(to: socket.assigns.list_path)}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:confirm_delete_location, nil)
         |> put_flash(:error, "Failed to delete location: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("cancel_delete", _, socket) do
    {:noreply, assign(socket, :confirm_delete_location, nil)}
  end

  # ── Data Loading ───────────────────────────────────────────────────

  defp load_locations(socket) do
    opts = ledger_opts(socket)
    query = apply_filters(Ash.Query.new(Location), socket.assigns)

    with {:ok, locations} <- Ledger.list_canonical_locations(Keyword.put(opts, :query, query)),
         {:ok, all_locations} <- location_options(query, locations, opts) do
      sources =
        all_locations
        |> Enum.map(& &1.source_system)
        |> Enum.uniq()
        |> Enum.sort()

      sort_fn = build_sort_fn(socket.assigns.sort_by, socket.assigns.sort_order)
      location_tree = TreeHelpers.build_tree(locations, sort_fn: sort_fn)

      socket
      |> assign(:locations, locations)
      |> assign(:all_locations, all_locations)
      |> assign(:location_tree, location_tree)
      |> assign(:source_options, sources)
    else
      {:error, _reason} ->
        socket
        |> assign(
          locations: [],
          all_locations: [],
          location_tree: [],
          source_options: [],
          editing_location: nil,
          confirm_delete_location: nil,
          panel_mode: nil
        )
        |> put_flash(:error, "Could not load locations")
    end
  end

  defp ledger_opts(socket),
    do: [tenant: socket.assigns.tenant.id, actor: socket.assigns[:actor], authorize?: true]

  defp toggle_location(%{active: true} = loc, opts),
    do: Ledger.deactivate_location(loc, %{}, opts)

  defp toggle_location(loc, opts), do: Ledger.activate_location(loc, %{}, opts)

  defp location_options(%Ash.Query{filter: nil}, rows, _opts), do: {:ok, rows}

  defp location_options(_filtered_query, _rows, opts) do
    Ledger.list_canonical_locations(
      Keyword.put(opts, :query, select: [:id, :name, :parent_id, :source_system])
    )
  end

  defp apply_filters(query, assigns) do
    query
    |> filter_by_search(assigns.search)
    |> filter_by_source(assigns.source_filter)
    |> filter_by_status(assigns.status_filter)
  end

  defp filter_by_search(query, ""), do: query
  defp filter_by_search(query, nil), do: query

  defp filter_by_search(query, search) do
    search_term = "%#{search}%"
    Ash.Query.filter(query, ilike(name, ^search_term))
  end

  defp filter_by_source(query, ""), do: query
  defp filter_by_source(query, nil), do: query
  defp filter_by_source(query, source), do: Ash.Query.filter(query, source_system == ^source)

  defp filter_by_status(query, ""), do: query
  defp filter_by_status(query, nil), do: query
  defp filter_by_status(query, "active"), do: Ash.Query.filter(query, active == true)
  defp filter_by_status(query, "inactive"), do: Ash.Query.filter(query, active == false)
  defp filter_by_status(query, _), do: query

  defp build_sort_fn(field, order) do
    fn items ->
      case order do
        :asc -> Enum.sort_by(items, &(Map.get(&1, field) || ""))
        :desc -> Enum.sort_by(items, &(Map.get(&1, field) || ""), :desc)
      end
    end
  end

  defp is_manual?(loc), do: loc.source_system == "manual"

  # ── Render ─────────────────────────────────────────────────────────

  defp sort_indicator(assigns) do
    ~H"""
    <%= if @sort_by == @field do %>
      <.icon
        name={if @sort_order == :asc, do: "hero-chevron-up", else: "hero-chevron-down"}
        class="size-3"
      />
    <% else %>
      <.icon name="hero-chevron-up-down" class="size-3 opacity-30" />
    <% end %>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200">
      <%!-- Header --%>
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Dimensions</h1>
            <div class="mt-2">
              <.dimension_tabs active_tab={:locations} />
            </div>
          </div>
          <.link patch={@new_path} class="btn btn-primary">
            <.icon name="hero-plus" class="size-4" /> New Location
          </.link>
        </div>
      </div>

      <%!-- Filters --%>
      <FilterPanel.filter_panel id="locations-filters">
        <.form
          for={%{}}
          phx-change="filter_change"
          class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4"
        >
          <div class="w-full md:w-auto md:flex-1 md:min-w-[200px] md:max-w-[300px]">
            <label class="block text-xs font-medium text-base-content/60 mb-1">Search</label>
            <input
              type="text"
              name="search"
              value={@search}
              placeholder="Search by name..."
              class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
            />
          </div>
          <.styled_select
            name="source"
            value={@source_filter}
            label="Source"
            options={[{"All Sources", ""} | Enum.map(@source_options, &{&1, &1})]}
            wrapper_class="w-full md:flex-1 md:min-w-[120px] md:max-w-[150px]"
          />
          <.styled_select
            name="status"
            value={@status_filter}
            label="Status"
            options={[{"All", ""}, {"Active", "active"}, {"Inactive", "inactive"}]}
            wrapper_class="w-full md:flex-1 md:min-w-[120px] md:max-w-[150px]"
          />
          <button
            type="button"
            phx-click="clear_filters"
            class="self-start px-3 py-2 text-sm text-base-content/70 hover:text-base-content md:self-auto"
          >
            Clear
          </button>
        </.form>
      </FilterPanel.filter_panel>

      <%!-- Content: Table + Detail --%>
      <div class="flex-1 flex overflow-hidden relative">
        <%!-- Table --%>
        <div class={[
          "flex-1 flex flex-col overflow-hidden w-full",
          @panel_mode && "lg:w-1/2"
        ]}>
          <div class="flex-1 overflow-auto">
            <%= if length(@locations) == 0 do %>
              <div class="flex flex-col items-center justify-center h-full text-base-content/50">
                <.icon name="hero-building-office-2" class="size-12 mb-3 opacity-50" />
                <p class="text-sm">No locations found</p>
                <p class="text-xs text-base-content/40 mt-1">
                  Create a location to track transactions by location or organizational unit
                </p>
              </div>
            <% else %>
              <table class="w-full">
                <thead class="sticky top-0 bg-base-200 z-10">
                  <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                    <th
                      class="px-6 py-3 cursor-pointer hover:text-base-content select-none"
                      phx-click="sort"
                      phx-value-field="name"
                    >
                      <div class="flex items-center gap-1">
                        Name
                        <.sort_indicator
                          field={:name}
                          sort_by={@sort_by}
                          sort_order={@sort_order}
                        />
                      </div>
                    </th>
                    <th
                      class="px-6 py-3 cursor-pointer hover:text-base-content select-none"
                      phx-click="sort"
                      phx-value-field="source_system"
                    >
                      <div class="flex items-center gap-1">
                        Source
                        <.sort_indicator
                          field={:source_system}
                          sort_by={@sort_by}
                          sort_order={@sort_order}
                        />
                      </div>
                    </th>
                    <th
                      class="px-6 py-3 cursor-pointer hover:text-base-content select-none"
                      phx-click="sort"
                      phx-value-field="active"
                    >
                      <div class="flex items-center gap-1">
                        Status
                        <.sort_indicator
                          field={:active}
                          sort_by={@sort_by}
                          sort_order={@sort_order}
                        />
                      </div>
                    </th>
                  </tr>
                </thead>
                <tbody class="bg-base-100">
                  <%= for {loc, depth} <- @location_tree do %>
                    <.location_row
                      location={loc}
                      depth={depth}
                      has_children={TreeHelpers.has_children?(loc, @locations)}
                      is_manual={is_manual?(loc)}
                      selected={@editing_location && @editing_location.id == loc.id}
                    />
                  <% end %>
                </tbody>
              </table>
            <% end %>
          </div>
        </div>

        <%!-- Detail Pane --%>
        <%= if @panel_mode do %>
          <DetailPane.detail_pane
            id="location-detail-pane"
            title={if @panel_mode == :edit, do: "Edit Location", else: "New Location"}
            breadcrumbs={[{"Locations", @list_path}]}
            expanded={@detail_expanded}
            on_toggle_expand="toggle_detail_expand"
          >
            <div class="px-6 py-5 border-b border-neutral bg-base-100">
              <div class="flex items-start justify-between gap-4">
                <div class="min-w-0">
                  <p class="text-xs font-semibold uppercase tracking-wide text-base-content/50">
                    Location
                  </p>
                  <h2 class="mt-1 text-lg font-semibold text-base-content truncate">
                    <%= if @panel_mode == :edit && @editing_location do %>
                      {@editing_location.name}
                    <% else %>
                      New Location
                    <% end %>
                  </h2>
                  <p class="mt-1 text-sm text-base-content/60">
                    <%= if @panel_mode == :edit && @editing_location do %>
                      {if @editing_location.active, do: "Active", else: "Inactive"} · {String.capitalize(@editing_location.source_system || "manual")}
                    <% else %>
                      Create a location for reporting and transaction slicing.
                    <% end %>
                  </p>
                </div>

                <div :if={@panel_mode == :edit && @editing_location} class="flex shrink-0 gap-2">
                  <button
                    type="button"
                    phx-click="toggle_active"
                    phx-value-id={@editing_location.id}
                    class="btn btn-ghost btn-sm"
                    id={"toggle-location-#{@editing_location.id}"}
                  >
                    {if @editing_location.active, do: "Deactivate", else: "Activate"}
                  </button>
                  <button
                    :if={is_manual?(@editing_location)}
                    type="button"
                    phx-click="request_delete"
                    phx-value-id={@editing_location.id}
                    class="btn btn-ghost btn-sm text-error"
                    id={"delete-location-#{@editing_location.id}"}
                  >
                    <.icon name="hero-trash" class="size-4" /> Delete
                  </button>
                </div>
              </div>
            </div>

            <.location_form
              editing_location={@editing_location}
              all_locations={@all_locations}
              panel_mode={@panel_mode}
              form_params={@form_params}
            />
            <:footer>
              <DetailPaneFooter.detail_pane_footer
                form_id="location-form"
                cancel_path={@list_path}
                show_save={false}
                save_close_label={
                  if @panel_mode == :edit, do: "Save Changes", else: "Create Location"
                }
              />
            </:footer>
          </DetailPane.detail_pane>
        <% end %>
      </div>

      <%!-- Delete Confirmation Modal --%>
      <.confirm_dialog
        :if={@confirm_delete_location}
        title="Delete Location?"
        on_cancel="cancel_delete"
        on_confirm="confirm_delete"
        confirm_label="Delete"
        dangerous={true}
      >
        <p class="text-sm text-base-content/80">
          Are you sure you want to delete
          <strong>{@confirm_delete_location.name}</strong>? This action cannot be undone.
        </p>
      </.confirm_dialog>
    </div>
    """
  end

  # ── Components ─────────────────────────────────────────────────────

  attr(:location, :map, required: true)
  attr(:depth, :integer, default: 0)
  attr(:has_children, :boolean, default: false)
  attr(:is_manual, :boolean, default: true)
  attr(:selected, :boolean, default: false)

  defp location_row(assigns) do
    display_name =
      if assigns.depth > 0 and assigns.location.fully_qualified_name do
        TreeHelpers.leaf_name(assigns.location.fully_qualified_name)
      else
        assigns.location.name
      end

    assigns = assign(assigns, :display_name, display_name)

    ~H"""
    <tr
      class={[
        "border-b border-neutral transition-colors",
        @is_manual && "cursor-pointer",
        @selected && "bg-primary/10",
        @is_manual && !@selected && "hover:bg-base-200"
      ]}
      phx-click={@is_manual && "edit_location"}
      phx-value-id={@is_manual && @location.id}
      id={"location-row-#{@location.id}"}
    >
      <td class="px-6 py-3 text-sm text-base-content">
        <div class="flex items-center" style={"padding-left: #{@depth * 1.5}rem"}>
          <%= if @has_children do %>
            <.icon name="hero-folder" class="size-4 text-base-content/40 mr-2 flex-shrink-0" />
          <% else %>
            <%= if @depth > 0 do %>
              <span class="w-4 mr-2 flex-shrink-0 text-base-content/30">&#x2514;</span>
            <% end %>
          <% end %>
          <span class={[@depth > 0 && "text-base-content/80"]}>
            {@display_name}
          </span>
        </div>
      </td>
      <td class="px-6 py-3 text-sm text-base-content/70">
        <span class={[
          "inline-flex items-center px-1.5 py-0.5 text-xs font-medium rounded",
          @location.source_system == "manual" && "bg-base-200 text-base-content/60",
          @location.source_system != "manual" && "bg-info/15 text-info"
        ]}>
          {@location.source_system}
        </span>
      </td>
      <td class="px-6 py-3">
        <span class={[
          "px-2 py-0.5 text-xs font-medium rounded",
          @location.active && "bg-success/20 text-success",
          not @location.active && "bg-base-300 text-base-content/50"
        ]}>
          {if @location.active, do: "Active", else: "Inactive"}
        </span>
      </td>
    </tr>
    """
  end

  attr(:editing_location, :map, default: nil)
  attr(:all_locations, :list, default: [])
  attr(:panel_mode, :atom, required: true)
  attr(:form_params, :map, default: %{})

  defp location_form(assigns) do
    is_edit = assigns.panel_mode == :edit
    loc = assigns.editing_location || %{}
    form_params = assigns.form_params

    field_value = fn field, default ->
      string_field = to_string(field)

      case Map.get(form_params, string_field) do
        nil -> Map.get(loc, field, default)
        val -> val
      end
    end

    parent_opts =
      TreeHelpers.parent_options(
        assigns.all_locations,
        exclude_id: if(is_edit, do: Map.get(loc, :id))
      )

    assigns =
      assigns
      |> assign(:is_edit, is_edit)
      |> assign(:loc, loc)
      |> assign(:field_value, field_value)
      |> assign(:submit_event, if(is_edit, do: "update_location", else: "create_location"))
      |> assign(:parent_options, parent_opts)

    ~H"""
    <div class="h-full flex flex-col">
      <.form
        for={%{}}
        id="location-form"
        phx-submit={@submit_event}
        phx-change="validate_location"
        class="flex-1 flex flex-col overflow-hidden"
      >
        <div class="flex-1 overflow-y-auto p-6 space-y-4">
          <div>
            <label class="block text-sm font-medium text-base-content mb-1">Name *</label>
            <input
              type="text"
              name="location[name]"
              value={@field_value.(:name, "")}
              required
              placeholder="e.g., New York, San Francisco, London"
              class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
            />
          </div>
          <div>
            <label class="block text-sm font-medium text-base-content mb-1">
              Parent Location
            </label>
            <select
              name="location[parent_id]"
              class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
            >
              <%= for {label, value} <- @parent_options do %>
                <option
                  value={value}
                  selected={@field_value.(:parent_id, "") == value}
                >
                  {label}
                </option>
              <% end %>
            </select>
            <p class="text-xs text-base-content/50 mt-1">
              Use for sub-locations like "US: New York" or "EMEA: London"
            </p>
          </div>
        </div>
      </.form>
    </div>
    """
  end
end

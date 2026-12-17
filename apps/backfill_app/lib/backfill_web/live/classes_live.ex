# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ClassesLive do
  @moduledoc """
  Classes management UI.

  List page with detail pane for creating and editing classes.
  Supports hierarchical display (parent/child), filtering, and source system badges.
  """
  use BackfillWeb, :live_view

  on_mount({BackfillWeb.Live.TenantPermission, "finance:read"})

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.Class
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
      |> assign(:page_title, "Dimensions • Classes")
      |> assign(:tenant, tenant)
      |> assign(:current_page, :dimensions)
      |> assign(:search, "")
      |> assign(:source_filter, "")
      |> assign(:status_filter, "")
      |> assign(:sort_by, :name)
      |> assign(:sort_order, :asc)
      # Detail pane state
      |> assign(:editing_class, nil)
      |> assign(:panel_mode, nil)
      |> assign(:detail_expanded, false)
      |> assign(:form_params, %{})
      # Delete confirmation
      |> assign(:confirm_delete_class, nil)
      # Data loaded by handle_params; set empty defaults for disconnected render
      |> assign(:classes, [])
      |> assign(:all_classes, [])
      |> assign(:class_tree, [])
      |> assign(:source_options, [])

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = filter_params(params)

    socket =
      socket
      |> assign(:list_params, filters)
      |> assign(:list_path, ~p"/dimensions?#{filters}")
      |> assign(:new_path, ~p"/dimensions/new?#{filters}")
      |> assign(:search, params["search"] || "")
      |> assign(:source_filter, params["source"] || "")
      |> assign(:status_filter, params["status"] || "")
      |> load_classes()
      |> apply_action(socket.assigns.live_action, params["id"])

    {:noreply, socket}
  end

  defp apply_action(socket, :new, _id) do
    socket
    |> assign(:panel_mode, :new)
    |> assign(:page_title, "New Class")
    |> assign(:editing_class, nil)
    |> assign(:form_params, %{})
  end

  defp apply_action(socket, :edit, id) do
    case Ledger.get_canonical_class(id, ledger_opts(socket)) do
      {:ok, class} when not is_nil(class) ->
        socket
        |> assign(:panel_mode, :edit)
        |> assign(:page_title, "Class • #{class.name}")
        |> assign(:editing_class, class)
        |> assign(:form_params, %{})

      _ ->
        socket
        |> assign(:panel_mode, nil)
        |> assign(:page_title, "Dimensions • Classes")
        |> assign(:editing_class, nil)
        |> put_flash(:error, "Class not found")
    end
  end

  defp apply_action(socket, :index, _id) do
    socket
    |> assign(:panel_mode, nil)
    |> assign(:page_title, "Dimensions • Classes")
    |> assign(:editing_class, nil)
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
    {:noreply, push_patch(socket, to: ~p"/dimensions?#{filter_params(params)}")}
  end

  @impl true
  def handle_event("clear_filters", _, socket) do
    {:noreply, push_patch(socket, to: ~p"/dimensions")}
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
     |> load_classes()}
  end

  @impl true
  def handle_event("show_new_form", _, socket) do
    {:noreply, push_patch(socket, to: socket.assigns.new_path)}
  end

  @impl true
  def handle_event("edit_class", %{"id" => id}, socket) do
    {:noreply, push_patch(socket, to: ~p"/dimensions/#{id}/edit?#{socket.assigns.list_params}")}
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
  def handle_event("validate_class", %{"class" => params}, socket) do
    {:noreply, assign(socket, :form_params, params)}
  end

  @impl true
  def handle_event("create_class", %{"class" => params}, socket) do
    attrs = %{
      name: params["name"],
      parent_id: if(params["parent_id"] == "", do: nil, else: params["parent_id"]),
      active: true
    }

    case Ledger.create_class(attrs, ledger_opts(socket)) do
      {:ok, created} ->
        {:noreply,
         socket
         |> load_classes()
         |> put_flash(:success, "Class \"#{created.name}\" created")
         |> push_patch(to: socket.assigns.list_path)}

      {:error, %Ash.Error.Invalid{} = error} ->
        message =
          error
          |> Map.get(:errors, [])
          |> Enum.map_join(", ", & &1.message)

        {:noreply, put_flash(socket, :error, "Failed to create class: #{message}")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to create class: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("update_class", _params, %{assigns: %{editing_class: nil}} = socket) do
    {:noreply, put_flash(socket, :error, "Class not found")}
  end

  def handle_event("update_class", %{"class" => params}, socket) do
    class = socket.assigns.editing_class

    attrs = %{
      name: params["name"],
      parent_id: if(params["parent_id"] == "", do: nil, else: params["parent_id"])
    }

    case Ledger.update_class(class, attrs, ledger_opts(socket)) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> load_classes()
         |> put_flash(:success, "Class \"#{updated.name}\" updated")
         |> push_patch(to: socket.assigns.list_path)}

      {:error, %Ash.Error.Invalid{} = error} ->
        message =
          error
          |> Map.get(:errors, [])
          |> Enum.map_join(", ", & &1.message)

        {:noreply, put_flash(socket, :error, "Failed to update class: #{message}")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to update class: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("toggle_active", %{"id" => id}, socket) do
    opts = ledger_opts(socket)

    with {:ok, class} <- Ledger.get_canonical_class(id, opts),
         {:ok, updated} <- toggle_class(class, opts) do
      label = if updated.active, do: "activated", else: "deactivated"

      {:noreply,
       socket
       |> assign(
         :editing_class,
         if(socket.assigns.editing_class && socket.assigns.editing_class.id == class.id,
           do: updated,
           else: socket.assigns.editing_class
         )
       )
       |> load_classes()
       |> put_flash(:success, "Class \"#{class.name}\" #{label}")}
    else
      {:error, error} ->
        {:noreply, put_flash(socket, :error, "Failed to update class: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("request_delete", %{"id" => id}, socket) do
    case Ledger.get_canonical_class(id, ledger_opts(socket)) do
      {:ok, class} ->
        {:noreply, assign(socket, :confirm_delete_class, class)}

      {:error, _} ->
        {:noreply,
         socket |> assign(:confirm_delete_class, nil) |> put_flash(:error, "Class not found")}
    end
  end

  @impl true
  def handle_event("confirm_delete", _params, %{assigns: %{confirm_delete_class: nil}} = socket) do
    {:noreply, put_flash(socket, :error, "Class not found")}
  end

  def handle_event("confirm_delete", _, socket) do
    class = socket.assigns.confirm_delete_class

    case Ledger.destroy_class(class, ledger_opts(socket)) do
      :ok ->
        {:noreply,
         socket
         |> assign(:confirm_delete_class, nil)
         |> load_classes()
         |> put_flash(:success, "Class \"#{class.name}\" deleted")
         |> push_patch(to: socket.assigns.list_path)}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:confirm_delete_class, nil)
         |> put_flash(:error, "Failed to delete class: #{inspect(error)}")}
    end
  end

  @impl true
  def handle_event("cancel_delete", _, socket) do
    {:noreply, assign(socket, :confirm_delete_class, nil)}
  end

  # ── Data Loading ───────────────────────────────────────────────────

  defp load_classes(socket) do
    opts = ledger_opts(socket)
    query = apply_filters(Ash.Query.new(Class), socket.assigns)

    with {:ok, classes} <- Ledger.list_canonical_classes(Keyword.put(opts, :query, query)),
         {:ok, all_classes} <- class_options(query, classes, opts) do
      sources =
        all_classes
        |> Enum.map(& &1.source_system)
        |> Enum.uniq()
        |> Enum.sort()

      sort_fn = build_sort_fn(socket.assigns.sort_by, socket.assigns.sort_order)
      class_tree = TreeHelpers.build_tree(classes, sort_fn: sort_fn)

      socket
      |> assign(:classes, classes)
      |> assign(:all_classes, all_classes)
      |> assign(:class_tree, class_tree)
      |> assign(:source_options, sources)
    else
      {:error, _reason} ->
        socket
        |> assign(
          classes: [],
          all_classes: [],
          class_tree: [],
          source_options: [],
          editing_class: nil,
          confirm_delete_class: nil,
          panel_mode: nil
        )
        |> put_flash(:error, "Could not load classes")
    end
  end

  defp ledger_opts(socket),
    do: [tenant: socket.assigns.tenant.id, actor: socket.assigns[:actor], authorize?: true]

  defp toggle_class(%{active: true} = class, opts), do: Ledger.deactivate_class(class, %{}, opts)
  defp toggle_class(class, opts), do: Ledger.activate_class(class, %{}, opts)

  defp class_options(%Ash.Query{filter: nil}, rows, _opts), do: {:ok, rows}

  defp class_options(_filtered_query, _rows, opts) do
    Ledger.list_canonical_classes(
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

  defp is_manual?(class), do: class.source_system == "manual"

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
              <.dimension_tabs active_tab={:classes} />
            </div>
          </div>
          <.link patch={@new_path} class="btn btn-primary">
            <.icon name="hero-plus" class="size-4" /> New Class
          </.link>
        </div>
      </div>

      <%!-- Filters --%>
      <FilterPanel.filter_panel id="classes-filters">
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
            <%= if length(@classes) == 0 do %>
              <div class="flex flex-col items-center justify-center h-full text-base-content/50">
                <.icon name="hero-rectangle-group" class="size-12 mb-3 opacity-50" />
                <p class="text-sm">No classes found</p>
                <p class="text-xs text-base-content/40 mt-1">
                  Create a class to start tracking transactions by business segment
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
                  <%= for {class, depth} <- @class_tree do %>
                    <.class_row
                      class={class}
                      depth={depth}
                      has_children={TreeHelpers.has_children?(class, @classes)}
                      is_manual={is_manual?(class)}
                      selected={@editing_class && @editing_class.id == class.id}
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
            id="class-detail-pane"
            title={if @panel_mode == :edit, do: "Edit Class", else: "New Class"}
            breadcrumbs={[{"Classes", @list_path}]}
            expanded={@detail_expanded}
            on_toggle_expand="toggle_detail_expand"
          >
            <div class="px-6 py-5 border-b border-neutral bg-base-100">
              <div class="flex items-start justify-between gap-4">
                <div class="min-w-0">
                  <p class="text-xs font-semibold uppercase tracking-wide text-base-content/50">
                    Class
                  </p>
                  <h2 class="mt-1 text-lg font-semibold text-base-content truncate">
                    <%= if @panel_mode == :edit && @editing_class do %>
                      {@editing_class.name}
                    <% else %>
                      New Class
                    <% end %>
                  </h2>
                  <p class="mt-1 text-sm text-base-content/60">
                    <%= if @panel_mode == :edit && @editing_class do %>
                      {if @editing_class.active, do: "Active", else: "Inactive"} · {String.capitalize(@editing_class.source_system || "manual")}
                    <% else %>
                      Create a class for reporting and transaction slicing.
                    <% end %>
                  </p>
                </div>

                <div :if={@panel_mode == :edit && @editing_class} class="flex shrink-0 gap-2">
                  <button
                    type="button"
                    phx-click="toggle_active"
                    phx-value-id={@editing_class.id}
                    class="btn btn-ghost btn-sm"
                    id={"toggle-class-#{@editing_class.id}"}
                  >
                    {if @editing_class.active, do: "Deactivate", else: "Activate"}
                  </button>
                  <button
                    :if={is_manual?(@editing_class)}
                    type="button"
                    phx-click="request_delete"
                    phx-value-id={@editing_class.id}
                    class="btn btn-ghost btn-sm text-error"
                    id={"delete-class-#{@editing_class.id}"}
                  >
                    <.icon name="hero-trash" class="size-4" /> Delete
                  </button>
                </div>
              </div>
            </div>

            <.class_form
              editing_class={@editing_class}
              all_classes={@all_classes}
              panel_mode={@panel_mode}
              form_params={@form_params}
            />
            <:footer>
              <DetailPaneFooter.detail_pane_footer
                form_id="class-form"
                cancel_path={@list_path}
                show_save={false}
                save_close_label={
                  if @panel_mode == :edit, do: "Save Changes", else: "Create Class"
                }
              />
            </:footer>
          </DetailPane.detail_pane>
        <% end %>
      </div>

      <%!-- Delete Confirmation Modal --%>
      <.confirm_dialog
        :if={@confirm_delete_class}
        title="Delete Class?"
        on_cancel="cancel_delete"
        on_confirm="confirm_delete"
        confirm_label="Delete"
        dangerous={true}
      >
        <p class="text-sm text-base-content/80">
          Are you sure you want to delete
          <strong>{@confirm_delete_class.name}</strong>? This action cannot be undone.
        </p>
      </.confirm_dialog>
    </div>
    """
  end

  # ── Components ─────────────────────────────────────────────────────

  attr(:class, :map, required: true)
  attr(:depth, :integer, default: 0)
  attr(:has_children, :boolean, default: false)
  attr(:is_manual, :boolean, default: true)
  attr(:selected, :boolean, default: false)

  defp class_row(assigns) do
    display_name =
      if assigns.depth > 0 and assigns.class.fully_qualified_name do
        TreeHelpers.leaf_name(assigns.class.fully_qualified_name)
      else
        assigns.class.name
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
      phx-click={@is_manual && "edit_class"}
      phx-value-id={@is_manual && @class.id}
      id={"class-row-#{@class.id}"}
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
          @class.source_system == "manual" && "bg-base-200 text-base-content/60",
          @class.source_system != "manual" && "bg-info/15 text-info"
        ]}>
          {@class.source_system}
        </span>
      </td>
      <td class="px-6 py-3">
        <span class={[
          "px-2 py-0.5 text-xs font-medium rounded",
          @class.active && "bg-success/20 text-success",
          not @class.active && "bg-base-300 text-base-content/50"
        ]}>
          {if @class.active, do: "Active", else: "Inactive"}
        </span>
      </td>
    </tr>
    """
  end

  attr(:editing_class, :map, default: nil)
  attr(:all_classes, :list, default: [])
  attr(:panel_mode, :atom, required: true)
  attr(:form_params, :map, default: %{})

  defp class_form(assigns) do
    is_edit = assigns.panel_mode == :edit
    class = assigns.editing_class || %{}
    form_params = assigns.form_params

    field_value = fn field, default ->
      string_field = to_string(field)

      case Map.get(form_params, string_field) do
        nil -> Map.get(class, field, default)
        val -> val
      end
    end

    parent_opts =
      TreeHelpers.parent_options(
        assigns.all_classes,
        exclude_id: if(is_edit, do: Map.get(class, :id))
      )

    assigns =
      assigns
      |> assign(:is_edit, is_edit)
      |> assign(:class, class)
      |> assign(:field_value, field_value)
      |> assign(:submit_event, if(is_edit, do: "update_class", else: "create_class"))
      |> assign(:parent_options, parent_opts)

    ~H"""
    <div class="h-full flex flex-col">
      <.form
        for={%{}}
        id="class-form"
        phx-submit={@submit_event}
        phx-change="validate_class"
        class="flex-1 flex flex-col overflow-hidden"
      >
        <div class="flex-1 overflow-y-auto p-6 space-y-4">
          <div>
            <label class="block text-sm font-medium text-base-content mb-1">Name *</label>
            <input
              type="text"
              name="class[name]"
              value={@field_value.(:name, "")}
              required
              placeholder="e.g., Retail, Consulting, Wholesale"
              class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
            />
          </div>
          <div>
            <label class="block text-sm font-medium text-base-content mb-1">Parent Class</label>
            <select
              name="class[parent_id]"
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
              Use for sub-classes like "Retail: Online" or "Retail: In-Store"
            </p>
          </div>
        </div>
      </.form>
    </div>
    """
  end
end

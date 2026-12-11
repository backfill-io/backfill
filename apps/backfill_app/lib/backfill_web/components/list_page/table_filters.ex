# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.ListPage.TableFilters do
  @moduledoc """
  Horizontal filter bar matching the Ledger Explorer pattern.

  Provides a consistent filter UI with date ranges, select dropdowns,
  search input, and a clear all button.

  ## Filter Config Example

      [
        %{type: :date_range, from_key: :date_from, to_key: :date_to, label: "Date"},
        %{type: :select, key: :status, label: "Status", options: [
          {"All Status", ""},
          {"Open", "open"},
          {"Paid", "paid"}
        ]},
        %{type: :search, key: :search, placeholder: "Search..."}
      ]

  ## Usage

      <TableFilters.table_filters
        filters={@filters}
        filter_config={@filter_config}
      >
        <:extra_filters>
          <.custom_filter ... />
        </:extra_filters>
      </TableFilters.table_filters>
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS
  import BackfillWeb.CoreComponents, only: [icon: 1, styled_select: 1]

  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.SearchableSelect

  attr(:filters, :map, required: true)
  attr(:filter_config, :list, required: true)
  attr(:party, :string, values: ~w(customer vendor), required: true)
  attr(:value, :string, default: nil)
  attr(:party_source, :any, required: true)

  def party_table_filters(assigns) do
    ~H"""
    <.table_filters filters={@filters} filter_config={@filter_config}>
      <:extra_filters>
        <div>
          <label class="block text-xs font-medium text-base-content/60 mb-1">{String.capitalize(@party)}</label>
          <.live_component
            module={SearchableSelect}
            id={"filter-#{@party}-select"}
            name={"#{@party}_filter"}
            value={@value}
            party_source={@party_source}
            placeholder={"All #{@party}s"}
            on_select={"filter_#{@party}_selected"}
            allow_clear={true}
          />
        </div>
      </:extra_filters>
    </.table_filters>
    """
  end

  # ============================================================================
  # Table Filters Component
  # ============================================================================

  @doc """
  Renders a horizontal filter bar.
  """
  attr(:id, :string, default: "table-filters", doc: "Unique ID for the filter container")
  attr(:filters, :map, required: true, doc: "Current filter values")
  attr(:filter_config, :list, required: true, doc: "Filter field definitions")
  attr(:filter_event, :string, default: "filter_change", doc: "Event name for filter changes")
  attr(:clear_event, :string, default: "clear_filters", doc: "Event name for clear all")
  attr(:extra_filter_count, :integer, default: 0, doc: "Count of active extra (slot) filters")

  slot(:extra_filters, doc: "Additional entity-specific filter controls")
  slot(:actions, doc: "Right-aligned actions (export, etc.)")

  def table_filters(assigns) do
    has_active_filters = has_active_filters?(assigns.filters, assigns.filter_config)

    active_filter_count =
      count_active_filters(assigns.filters, assigns.filter_config) + assigns.extra_filter_count

    assigns =
      assigns
      |> assign(:has_active_filters, has_active_filters || assigns.extra_filter_count > 0)
      |> assign(:active_filter_count, active_filter_count)

    ~H"""
    <div class="bg-base-100 border-b border-neutral" id={@id}>
      <%!-- Compact filter toggle below tablet widths --%>
      <button
        type="button"
        phx-click={JS.toggle(to: "##{@id}-body")}
        class="md:hidden flex items-center gap-2 w-full px-4 py-2.5 text-sm text-base-content/70 hover:text-base-content hover:bg-base-200/50 transition-colors"
      >
        <.icon name="hero-funnel" class="size-4" />
        <span>Filters</span>
        <%= if @active_filter_count > 0 do %>
          <span class="badge badge-primary badge-sm">{@active_filter_count}</span>
        <% end %>
      </button>
      <%!-- Filter body: collapsed on small screens, always visible on tablet/desktop --%>
      <div id={"#{@id}-body"} class="hidden md:block px-4 py-3 sm:px-6">
        <.form for={%{}} phx-change={@filter_event} class="flex flex-wrap gap-2 sm:gap-4 items-end">
          <%= for config <- @filter_config do %>
            <.filter_field config={config} filters={@filters} filter_event={@filter_event} />
          <% end %>

          <%= if @extra_filters != [] do %>
            {render_slot(@extra_filters)}
          <% end %>

          <%= if @has_active_filters do %>
            <div class="self-end">
              <button
                type="button"
                phx-click={@clear_event}
                class="px-3 py-[10px] text-sm text-base-content/70 hover:text-base-content border border-neutral rounded-lg bg-base-100 hover:bg-base-200 inline-flex items-center gap-1 transition"
              >
                <.icon name="hero-x-mark" class="size-4" />
                Clear
              </button>
            </div>
          <% end %>

          <%= if @actions != [] do %>
            <div class="flex-1 flex justify-end items-end gap-2">
              {render_slot(@actions)}
            </div>
          <% end %>
        </.form>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Filter Field Components
  # ============================================================================

  attr(:config, :map, required: true)
  attr(:filters, :map, required: true)
  attr(:filter_event, :string, default: "filter_change")

  defp filter_field(%{config: %{type: :date_range}} = assigns) do
    from_value = get_filter_value(assigns.filters, assigns.config[:from_key])
    to_value = get_filter_value(assigns.filters, assigns.config[:to_key])

    assigns =
      assigns
      |> assign(:from_value, from_value)
      |> assign(:to_value, to_value)

    ~H"""
    <div class="flex flex-col sm:flex-row gap-2 sm:items-end">
      <div class="min-w-0 sm:min-w-[140px]">
        <label class="block text-xs font-medium text-base-content/60 mb-1">
          {@config[:label] || "Date"} From
        </label>
        <input
          type="date"
          name={to_string(@config[:from_key])}
          value={@from_value}
          class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
        />
      </div>
      <div class="min-w-0 sm:min-w-[140px]">
        <label class="block text-xs font-medium text-base-content/60 mb-1">
          {@config[:label] || "Date"} To
        </label>
        <input
          type="date"
          name={to_string(@config[:to_key])}
          value={@to_value}
          class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
        />
      </div>
    </div>
    """
  end

  defp filter_field(%{config: %{type: :date_range_picker}} = assigns) do
    from_value = get_filter_value(assigns.filters, assigns.config[:from_key])
    to_value = get_filter_value(assigns.filters, assigns.config[:to_key])

    assigns =
      assigns
      |> assign(:from_value, from_value)
      |> assign(:to_value, to_value)

    ~H"""
    <.live_component
      module={DateRangePicker}
      id={"date-picker-#{@config[:from_key]}"}
      from_key={@config[:from_key]}
      to_key={@config[:to_key]}
      from_value={@from_value}
      to_value={@to_value}
      label={@config[:label] || "Date"}
      filter_event={@filter_event}
    />
    """
  end

  defp filter_field(%{config: %{type: :select}} = assigns) do
    value = get_filter_value(assigns.filters, assigns.config[:key])
    assigns = assign(assigns, :value, value)

    ~H"""
    <.styled_select
      name={to_string(@config[:key])}
      value={@value}
      options={@config[:options]}
      label={@config[:label]}
      wrapper_class={["min-w-[120px]", @config[:width] || "max-w-[180px]"]}
    />
    """
  end

  defp filter_field(%{config: %{type: :search}} = assigns) do
    value = get_filter_value(assigns.filters, assigns.config[:key])
    assigns = assign(assigns, :value, value)

    ~H"""
    <div class={["min-w-[150px]", @config[:width] || "max-w-[250px]", "flex-1"]}>
      <label class="block text-xs font-medium text-base-content/60 mb-1">
        {@config[:label] || "Search"}
      </label>
      <div class="relative">
        <.icon name="hero-magnifying-glass" class="absolute left-3 top-1/2 -translate-y-1/2 size-4 text-base-content/40" />
        <input
          type="text"
          name={to_string(@config[:key])}
          value={@value}
          placeholder={@config[:placeholder] || "Search..."}
          phx-debounce="300"
          class="w-full pl-9 pr-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:outline-none focus:ring-2 focus:ring-primary"
        />
      </div>
    </div>
    """
  end

  defp filter_field(%{config: %{type: :multi_select}} = assigns) do
    values = get_filter_value(assigns.filters, assigns.config[:key]) || []
    assigns = assign(assigns, :values, List.wrap(values))

    ~H"""
    <div class={["min-w-[150px]", @config[:width] || "max-w-[200px]"]}>
      <label class="block text-xs font-medium text-base-content/60 mb-1">
        {@config[:label]}
      </label>
      <div class="dropdown dropdown-end w-full">
        <label tabindex="0" class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content cursor-pointer flex items-center justify-between">
          <span class="truncate">
            <%= if length(@values) == 0 do %>
              All
            <% else %>
              {length(@values)} selected
            <% end %>
          </span>
          <.icon name="hero-chevron-down" class="size-4 text-base-content/60" />
        </label>
        <ul tabindex="0" class="dropdown-content menu p-2 shadow-lg bg-base-100 rounded-box w-full z-10 border border-neutral max-h-60 overflow-y-auto">
          <%= for {label, val} <- @config[:options] do %>
            <li>
              <label class="cursor-pointer flex items-center gap-2 py-1.5">
                <input
                  type="checkbox"
                  name={"#{@config[:key]}[]"}
                  value={val}
                  checked={val in @values}
                  class="checkbox checkbox-sm"
                />
                <span class="text-sm">{label}</span>
              </label>
            </li>
          <% end %>
        </ul>
      </div>
    </div>
    """
  end

  # Fallback for unknown filter types
  defp filter_field(assigns) do
    ~H"""
    <div class="text-error text-xs">Unknown filter type: {@config[:type]}</div>
    """
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp get_filter_value(filters, key) when is_atom(key) do
    Map.get(filters, key) || Map.get(filters, to_string(key))
  end

  defp get_filter_value(filters, key) when is_binary(key) do
    Map.get(filters, key) || Map.get(filters, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(filters, key)
  end

  defp get_filter_value(_filters, _key), do: nil

  defp count_active_filters(filters, config) do
    Enum.count(config, fn cfg ->
      case cfg[:type] do
        type when type in [:date_range, :date_range_picker] ->
          value_present?(get_filter_value(filters, cfg[:from_key])) or
            value_present?(get_filter_value(filters, cfg[:to_key]))

        _ ->
          value_present?(get_filter_value(filters, cfg[:key]))
      end
    end)
  end

  defp has_active_filters?(filters, config) do
    Enum.any?(config, fn cfg ->
      case cfg[:type] do
        type when type in [:date_range, :date_range_picker] ->
          value_present?(get_filter_value(filters, cfg[:from_key])) or
            value_present?(get_filter_value(filters, cfg[:to_key]))

        _ ->
          value_present?(get_filter_value(filters, cfg[:key]))
      end
    end)
  end

  defp value_present?(nil), do: false
  defp value_present?(""), do: false
  defp value_present?([]), do: false
  defp value_present?(_), do: true
end

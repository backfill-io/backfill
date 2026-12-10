# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.ListPage.DataTable do
  @moduledoc """
  Configurable data table with sorting, selection, and grouping support.

  Designed to match the Ledger Explorer pattern with full-width tables,
  sortable columns, bulk selection, and collapsible grouping.

  ## Features

  - Checkbox column with select-all in header
  - Sortable column headers with click handler + indicator (↑/↓)
  - Row click → select_record event with phx-value-id
  - Selection highlight (bg-primary/10)
  - Responsive width: w-full when detail closed, w-1/2 when open
  - Group headers with collapse toggle (▼/▶)
  - Collapsed group shows count badge

  ## Column Definition

      %{
        id: "date",
        label: "Date",
        sortable: true,
        default_visible: true,
        width: "w-32",           # Tailwind width class
        align: :left | :right | :center
      }

  ## Usage

      <DataTable.data_table
        id="invoices-table"
        records={@invoices}
        columns={@visible_columns}
        selected_ids={@selected_ids}
        selected_id={@selected_id}
        sort_field={@sort_field}
        sort_dir={@sort_dir}
        group_by={@group_by}
        collapsed_groups={@collapsed_groups}
        show_detail={@selected_record != nil}
      >
        <:row :let={record}>
          <td class="px-4 py-3">{record.date}</td>
          <td class="px-4 py-3">{record.number}</td>
          ...
        </:row>
      </DataTable.data_table>
  """
  use Phoenix.Component

  import BackfillWeb.Components.StatusBadge, only: [status_badge: 1]
  import BackfillWeb.CoreComponents, only: [icon: 1]

  @empty_group_labels %{
    "customer_id" => "No Customer",
    "vendor_id" => "No Vendor",
    "deposit_to_account_id" => "No Account",
    "month" => "No Date"
  }

  attr(:group_by, :string, required: true)
  attr(:group_key, :any, required: true)

  def group_label(assigns) do
    assigns =
      assign(
        assigns,
        :label,
        assigns.group_key || Map.get(@empty_group_labels, assigns.group_by, "Unknown")
      )

    ~H"""
    <%= if @group_by in ["status", "approval_status"] do %>
      <.status_badge status={@group_key} />
    <% else %>
      <span>{@label}</span>
    <% end %>
    """
  end

  attr(:columns, :list, required: true)
  attr(:numeric, :list, default: [])
  attr(:compact, :boolean, default: false)
  slot(:inner_block, required: true)

  def cells(assigns) do
    ~H"""
    <td :for={column <- @columns} class={["px-4 text-sm", if(@compact, do: "py-2", else: "py-3"), column in @numeric && "text-right"]}>
      {render_slot(@inner_block, column)}
    </td>
    """
  end

  def row_value(row, key, fallback) do
    case Map.get(row, key) do
      value when value in [nil, ""] -> fallback
      value -> value
    end
  end

  # ============================================================================
  # Data Table Component
  # ============================================================================

  @doc """
  Renders a configurable data table with sorting, selection, and grouping support.
  """
  attr(:id, :string, required: true, doc: "Unique identifier for the table")
  attr(:records, :list, required: true, doc: "List of records or grouped map")
  attr(:columns, :list, required: true, doc: "List of column definitions")
  attr(:selected_ids, :any, default: nil, doc: "MapSet of selected IDs for bulk selection")
  attr(:selected_id, :string, default: nil, doc: "Currently selected record ID for detail view")
  attr(:sort_field, :string, default: nil, doc: "Current sort field")
  attr(:sort_dir, :atom, default: :asc, doc: "Sort direction - :asc or :desc")
  attr(:group_by, :string, default: nil, doc: "Field to group by")
  attr(:collapsed_groups, :any, default: nil, doc: "MapSet of collapsed group keys")
  attr(:show_detail, :boolean, default: false, doc: "Whether detail pane is open")
  attr(:row_click_event, :string, default: "select_record", doc: "Event name for row clicks")
  attr(:sort_event, :string, default: "sort_change", doc: "Event name for sort changes")
  attr(:toggle_select_event, :any, default: "toggle_select", doc: "Event for checkbox toggle")
  attr(:row_selectable?, :any, default: nil, doc: "Optional predicate for row checkboxes")
  attr(:select_all_event, :string, default: "select_all", doc: "Event for select all")
  attr(:toggle_group_event, :string, default: "toggle_group", doc: "Event for group collapse")
  attr(:empty_icon, :string, default: "hero-table-cells", doc: "Icon for empty state")
  attr(:empty_title, :string, default: "No records found", doc: "Empty state title")

  attr(:empty_subtitle, :string,
    default: "Try adjusting your filters",
    doc: "Empty state subtitle"
  )

  attr(:show_checkbox, :boolean, default: true, doc: "Whether to show checkboxes")
  attr(:table_min_width, :string, default: "min-w-[760px]", doc: "Minimum table width class")

  slot(:row, required: true, doc: "Row template - receives record as let binding")
  slot(:group_header, doc: "Custom group header - receives group_key and records")

  def data_table(assigns) do
    selected_ids = assigns.selected_ids || MapSet.new()
    collapsed_groups = assigns.collapsed_groups || MapSet.new()

    # Determine if all visible records are selected
    all_records = flatten_records(assigns.records, assigns.group_by)

    all_selected =
      all_records != [] and
        Enum.all?(all_records, &MapSet.member?(selected_ids, get_record_id(&1)))

    # Prepare groups if grouping is enabled
    groups =
      if assigns.group_by do
        if is_map(assigns.records) do
          assigns.records |> Enum.sort_by(fn {key, _} -> key end)
        else
          [{"All", assigns.records}]
        end
      else
        nil
      end

    assigns =
      assigns
      |> assign(:selected_ids, selected_ids)
      |> assign(:collapsed_groups, collapsed_groups)
      |> assign(:all_selected, all_selected)
      |> assign(:flat_records, all_records)
      |> assign(:groups, groups)
      |> assign(
        :table_min_width_style,
        table_min_width_style(assigns.columns, assigns.show_checkbox, assigns.table_min_width)
      )

    ~H"""
    <div
      id={@id}
      class={[
        "flex flex-col bg-base-100 overflow-hidden h-full",
        @show_detail && "hidden lg:flex lg:w-1/2 border-r border-neutral",
        !@show_detail && "w-full"
      ]}
    >
      <%= if length(@flat_records) == 0 do %>
        <div class="flex-1 flex flex-col items-center justify-center text-center p-6">
          <.icon name={@empty_icon} class="size-16 text-base-content/20 mb-4" />
          <p class="text-base-content/60">{@empty_title}</p>
          <p class="text-sm text-base-content/40 mt-2">{@empty_subtitle}</p>
        </div>
      <% else %>
        <div class="flex-1 min-w-0 overflow-auto pr-6 sm:pr-0">
          <table class={["min-w-full", @table_min_width]} style={@table_min_width_style}>
            <thead class="sticky top-0 bg-base-200 z-10">
              <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                <%= if @show_checkbox do %>
                  <th class="px-4 py-3 w-10">
                    <input
                      type="checkbox"
                      :if={@select_all_event}
                      aria-label="Select all rows"
                      checked={@all_selected}
                      phx-click={@select_all_event}
                      class="checkbox checkbox-sm"
                    />
                  </th>
                <% end %>
                <%= for col <- @columns do %>
                  <th class={["px-4 py-3", col[:width], text_align_class(col[:align])]}>
                    <%= if col[:sortable] do %>
                      <button
                        type="button"
                        phx-click={@sort_event}
                        phx-value-field={col.id}
                        class="inline-flex items-center gap-1 hover:text-base-content transition-colors uppercase"
                      >
                        {col.label}
                        <.sort_indicator field={col.id} sort_field={@sort_field} sort_dir={@sort_dir} />
                      </button>
                    <% else %>
                      {col.label}
                    <% end %>
                  </th>
                <% end %>
              </tr>
            </thead>
            <tbody>
              <%= if @group_by && @groups do %>
                <%= for {group_key, group_records} <- @groups do %>
                  <%!-- Group Header --%>
                  <tr
                    class="bg-base-200/50 cursor-pointer hover:bg-base-200"
                    phx-click={@toggle_group_event}
                    phx-value-group={group_key}
                  >
                    <td
                      colspan={length(@columns) + if(@show_checkbox, do: 1, else: 0)}
                      class="px-4 py-2"
                    >
                      <div class="flex items-center gap-2 text-sm font-medium text-base-content">
                        <.icon
                          name={
                            if MapSet.member?(@collapsed_groups, group_key),
                              do: "hero-chevron-right",
                              else: "hero-chevron-down"
                          }
                          class="size-4"
                        />
                        <%= if @group_header != [] do %>
                          {render_slot(@group_header, %{group_key: group_key, records: group_records})}
                        <% else %>
                          <span>{group_key || "Ungrouped"}</span>
                        <% end %>
                        <span class="badge badge-ghost badge-sm">{length(group_records)}</span>
                      </div>
                    </td>
                  </tr>
                  <%!-- Group Rows --%>
                  <%= unless MapSet.member?(@collapsed_groups, group_key) do %>
                    <%= for record <- group_records do %>
                      <% record_id = get_record_id(record) %>
                      <% is_checked = MapSet.member?(@selected_ids, record_id) %>
                      <% is_selected = @selected_id == record_id %>
                      <tr
                        id={"#{@id}-row-#{record_id}"}
                        data-list-row-selected={if(is_selected, do: "true", else: "false")}
                        phx-click={@row_click_event}
                        phx-value-id={record_id}
                        class={[
                          "group border-b border-neutral last:border-b-0 cursor-pointer transition-colors",
                          is_selected && "bg-primary/10",
                          !is_selected && "hover:bg-base-200"
                        ]}
                      >
                        <%= if @show_checkbox do %>
                          <td class="relative px-4 py-3 w-10" phx-click-stop>
                            <input
                              type="checkbox"
                              aria-label="Select row"
                              checked={is_checked}
                              disabled={@row_selectable? && !@row_selectable?.(record)}
                              phx-click={@toggle_select_event}
                              phx-value-id={record_id}
                              class="checkbox checkbox-sm transition-opacity duration-0 group-[.phx-click-loading]:opacity-0 group-[.phx-click-loading]:delay-150"
                            />
                            <span class="loading loading-spinner loading-sm absolute inset-0 m-auto hidden group-[.phx-click-loading]:inline-block group-[.phx-click-loading]:delay-150" />
                          </td>
                        <% end %>
                        {render_slot(@row, record)}
                      </tr>
                    <% end %>
                  <% end %>
                <% end %>
              <% else %>
                <%!-- Ungrouped rows --%>
                <%= for record <- @records do %>
                  <% record_id = get_record_id(record) %>
                  <% is_checked = MapSet.member?(@selected_ids, record_id) %>
                  <% is_selected = @selected_id == record_id %>
                  <tr
                    id={"#{@id}-row-#{record_id}"}
                    data-list-row-selected={if(is_selected, do: "true", else: "false")}
                    phx-click={@row_click_event}
                    phx-value-id={record_id}
                    class={[
                      "group border-b border-neutral last:border-b-0 cursor-pointer transition-colors",
                      is_selected && "bg-primary/10",
                      !is_selected && "hover:bg-base-200"
                    ]}
                  >
                    <%= if @show_checkbox do %>
                      <td class="relative px-4 py-3 w-10" phx-click-stop>
                        <input
                          type="checkbox"
                          aria-label="Select row"
                          checked={is_checked}
                              disabled={@row_selectable? && !@row_selectable?.(record)}
                          phx-click={@toggle_select_event}
                          phx-value-id={record_id}
                          class="checkbox checkbox-sm transition-opacity duration-0 group-[.phx-click-loading]:opacity-0 group-[.phx-click-loading]:delay-150"
                        />
                        <span class="loading loading-spinner loading-sm absolute inset-0 m-auto hidden group-[.phx-click-loading]:inline-block group-[.phx-click-loading]:delay-150" />
                      </td>
                    <% end %>
                    {render_slot(@row, record)}
                  </tr>
                <% end %>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Internal Components
  # ============================================================================

  attr(:field, :string, required: true)
  attr(:sort_field, :string)
  attr(:sort_dir, :atom)

  defp sort_indicator(assigns) do
    ~H"""
    <%= if @sort_field == @field do %>
      <.icon
        name={if @sort_dir == :asc, do: "hero-chevron-up", else: "hero-chevron-down"}
        class="size-3"
      />
    <% else %>
      <.icon name="hero-chevron-up-down" class="size-3 opacity-30" />
    <% end %>
    """
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp get_record_id(record) when is_map(record) do
    case Map.get(record, :id) do
      nil -> Map.get(record, "id")
      id -> id
    end
    |> to_string()
  end

  defp get_record_id(record), do: to_string(record)

  defp flatten_records(records, nil) when is_list(records), do: records

  defp flatten_records(records, _group_by) when is_map(records) do
    records |> Map.values() |> List.flatten()
  end

  defp flatten_records(records, _group_by) when is_list(records), do: records

  defp text_align_class(:right), do: "text-right"
  defp text_align_class(:center), do: "text-center"
  defp text_align_class(_), do: "text-left"

  defp table_min_width_style(columns, show_checkbox, table_min_width) do
    base_width = width_class_px(table_min_width) || 760
    checkbox_width = if show_checkbox, do: 72, else: 0

    column_width =
      columns
      |> Enum.map(&(width_class_px(&1[:width]) || 160))
      |> Enum.sum()

    min_width = max(base_width, checkbox_width + column_width + 64)

    "width: 100%; min-width: #{min_width}px;"
  end

  defp width_class_px(width_class) when is_binary(width_class) do
    cond do
      match = Regex.run(~r/(?:^|\s)(?:min-)?w-\[(\d+)px\](?:\s|$)/, width_class) ->
        match |> Enum.at(1) |> String.to_integer()

      match = Regex.run(~r/(?:^|\s)(?:min-)?w-(\d+)(?:\s|$)/, width_class) ->
        match |> Enum.at(1) |> String.to_integer() |> Kernel.*(4)

      true ->
        nil
    end
  end

  defp width_class_px(_width_class), do: nil
end

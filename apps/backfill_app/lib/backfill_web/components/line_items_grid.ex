# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.LineItemsGrid do
  @moduledoc """
  Spreadsheet-style line-items editor (Variant B).

  Renders a dense grid with:
  - Horizontal scroll with per-column widths
  - 0/1/2 frozen leading columns (row number always frozen)
  - Sticky header
  - Column picker (show/hide per group)
  - Inline cell editing via native inputs/selects
  - Computed amount + tax cells
  - Totals ladder below

  The caller owns the column spec, visible column list, and freeze count
  via LiveView assigns. Events fired:

  - `add_line` / `remove_line` with `%{"index" => idx}` / `reorder_lines`
  - `toggle_column` with `%{"key" => key}`
  - `line_item_selected` with `phx-value-index={idx}` on the item `<select>`
  """
  use Phoenix.Component

  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Live.Canonical.DocumentFormTotals

  @row_num_width 36
  @hidden_state_fields ~w(id line_ref sku discount_amount tax_code taxable_amount tax_rate tax_amount tax_status tax_exempt_reason amount_includes_tax account_id account_code expense_account_id expense_account_code)

  attr(:id, :string, default: "line-items-grid")
  attr(:line_items, :list, required: true)
  attr(:columns, :list, required: true, doc: "Full column spec list (all possible columns)")
  attr(:visible_columns, :list, required: true, doc: "Ordered list of visible column keys")
  attr(:show_column_picker, :boolean, default: true)
  attr(:optional_inputs, :list, default: [], doc: "Always-visible columns that can be left blank")
  attr(:read_only, :boolean, default: false)
  attr(:field_prefix, :string, default: "lines")
  attr(:currency, :string, default: nil)
  attr(:min_items, :integer, default: 1)
  attr(:picker_open, :boolean, default: false)
  attr(:add_item_label, :string, default: nil)
  attr(:add_item_event, :string, default: nil)
  attr(:toggle_column_event, :string, default: "toggle_column")
  attr(:toggle_column_picker_event, :string, default: "toggle_column_picker")
  attr(:close_column_picker_event, :string, default: "close_column_picker")

  attr(:line_errors, :map,
    default: %{},
    doc: "Per-cell errors: %{row_index => %{column_key => message}}"
  )

  attr(:removed_line_notice, :string,
    default: nil,
    doc: "When set (with undo_remove_event), shows an undo banner with this message"
  )

  attr(:undo_remove_event, :string, default: nil, doc: "Event fired by the undo banner button")

  def grid(assigns) do
    visible = visible_column_specs(assigns.columns, assigns.visible_columns)
    # Always freeze the first column (product/service).
    freeze = min(1, length(visible))

    filled_lines = Enum.reject(assigns.line_items, &LineItemsEditor.line_blank?/1)

    subtotal =
      Enum.reduce(filled_lines, Decimal.new(0), fn line, acc ->
        Decimal.add(acc, line_amount(line))
      end)

    assigns =
      assigns
      |> assign(:visible, visible)
      |> assign(:effective_freeze, freeze)
      |> assign(:frozen_offsets, frozen_offsets(visible, freeze))
      |> assign(:row_num_width, @row_num_width)
      |> assign(:line_count, length(filled_lines))
      |> assign(:subtotal_display, Formatting.format_currency(subtotal, assigns.currency))

    ~H"""
    <div class="bg-base-100 rounded-lg border border-neutral overflow-visible" id={@id} data-line-items-grid="true">
      <%!-- Toolbar --%>
      <div class="flex items-center justify-between px-3 py-2 rounded-t-lg border-b border-neutral bg-base-200 text-[12px] text-base-content/60">
        <div class="tabular-nums">
          {@line_count} {if @line_count == 1, do: "line", else: "lines"} · {@subtotal_display}
        </div>
        <div class="flex items-center gap-2">
          <%= if @show_column_picker do %>
            <div class="relative">
              <button
                type="button"
                phx-click={@toggle_column_picker_event}
                aria-expanded={to_string(@picker_open)}
                aria-haspopup="true"
                class="inline-flex items-center gap-1 px-2 py-1 text-[12px] rounded-md border border-base-300 bg-base-100 text-base-content/80 hover:bg-base-300"
              >
                <span class="hero-view-columns size-3.5" />
                Columns
              </button>
              <%= if @picker_open do %>
                <div
                  phx-click-away={@close_column_picker_event}
                  phx-window-keydown={@close_column_picker_event}
                  phx-key="escape"
                  class="absolute right-0 top-9 z-30 w-64 max-h-80 overflow-y-auto bg-base-100 border border-base-300 rounded-lg shadow-xl p-2"
                >
                  <%= for {group, cols} <- group_columns(@columns) do %>
                    <div class="px-2 pt-2 pb-1 text-[10.5px] uppercase tracking-wider font-semibold text-base-content/60">
                      {group}
                    </div>
                    <%= for col <- cols do %>
                      <label class="flex items-center gap-2 px-2 py-1 rounded-md hover:bg-base-300 cursor-pointer text-[12.5px]">
                        <input
                          type="checkbox"
                          checked={col.key in @visible_columns}
                          disabled={col[:required] == true}
                          phx-click={@toggle_column_event}
                          phx-value-key={col.key}
                        />
                        <span class="flex-1">{col.label}</span>
                        <%= if col[:required] do %>
                          <span class="text-[10.5px] text-base-content/50">
                            {if col.key in @optional_inputs, do: "always visible", else: "required"}
                          </span>
                        <% end %>
                        <%= if col[:required] != true and col.key not in @visible_columns and
                                column_has_data?(col, @line_items) do %>
                          <span
                            class="text-[10.5px] text-warning"
                            title="Hidden, but at least one line has a value in this column"
                          >
                            has data
                          </span>
                        <% end %>
                      </label>
                    <% end %>
                  <% end %>
                </div>
              <% end %>
            </div>
          <% end %>
        </div>
      </div>

      <%!-- Undo banner --%>
      <%= if @removed_line_notice && @undo_remove_event do %>
        <div class="flex items-center justify-between px-3 py-1.5 border-b border-neutral bg-info/10 text-[12px] text-base-content/80">
          <span>{@removed_line_notice}</span>
          <button
            type="button"
            phx-click={@undo_remove_event}
            class="font-medium text-primary hover:text-primary/80"
          >
            Undo
          </button>
        </div>
      <% end %>

      <%!-- Grid --%>
      <div
        id={"#{@id}-scroll"}
        phx-hook="LineItemsGridScroll"
        class="overflow-x-auto"
      >
        <div
          class="text-[12.5px]"
          style={sheet_min_width_style(@visible)}
          role="grid"
          aria-label="Line items"
          aria-rowcount={length(@line_items) + 1}
        >
          <%!-- Header row --%>
          <div class="flex" role="row" aria-rowindex="1">
            <div
              class="flex items-center justify-center text-base-content/50 tabular-nums text-[11px] bg-base-200 border-b border-base-300 border-r border-base-300/60 sticky left-0 z-20 font-medium uppercase tracking-wider"
              style={"width: #{@row_num_width}px; min-width: #{@row_num_width}px; height: 32px;"}
              role="columnheader"
            >
              <span class="sr-only">Line number</span>
            </div>
            <%= for {col, i} <- Enum.with_index(@visible) do %>
              <div
                class={[
                  "flex items-center px-2.5 bg-base-200 border-b border-base-300 border-r border-base-300/60 text-[10.5px] uppercase tracking-wider font-medium text-base-content/60",
                  col[:align] == :right && "justify-end",
                  i < @effective_freeze && "sticky z-20",
                  i == @effective_freeze - 1 && "frozen-last"
                ]}
                style={header_cell_style(col, i, @effective_freeze, @frozen_offsets)}
                role="columnheader"
              >
                {col.label}<span
                  :if={col[:required] == true and col.key not in @optional_inputs}
                  class="ml-0.5 text-error"
                  title="Required"
                >*</span>
              </div>
            <% end %>
            <div
              class="flex items-center justify-center bg-base-200 border-b border-base-300 sticky right-0 z-20 frozen-right"
              style="width: 36px; min-width: 36px; height: 32px;"
              role="columnheader"
            >
              <span class="sr-only">Row actions</span>
            </div>
          </div>

          <%!-- Data rows --%>
          <div id={"#{@id}-rows"} phx-hook="Sortable" class="block" role="rowgroup">
            <%= for {line, idx} <- Enum.with_index(@line_items) do %>
              <div
                id={"li-row-#{idx}"}
                data-sortable-item="true"
                class="flex group"
                role="row"
                aria-rowindex={idx + 2}
              >
                <%!-- Row number doubles as the drag handle so dragging never
                     fights text selection inside cell inputs. --%>
                <div
                  class={[
                    "flex items-center justify-center text-base-content/50 tabular-nums text-[11px] bg-base-200 border-b border-base-300/60 border-r border-base-300/60 sticky left-0 z-10 group-hover:bg-base-200",
                    not @read_only && "cursor-grab active:cursor-grabbing"
                  ]}
                  style={"width: #{@row_num_width}px; min-width: #{@row_num_width}px; min-height: 34px;"}
                  draggable={to_string(not @read_only)}
                  title={if @read_only, do: nil, else: "Drag to reorder"}
                  role="gridcell"
                >
                  <%= if @read_only do %>
                    {idx + 1}
                  <% else %>
                    <span class="group-hover:hidden">{idx + 1}</span>
                    <span
                      class="hidden group-hover:inline-block hero-bars-3 size-3.5 text-base-content/50"
                      aria-hidden="true"
                    />
                  <% end %>
                </div>
                <%= for {col, i} <- Enum.with_index(@visible) do %>
                  <.cell
                    col={col}
                    index={i}
                    row_index={idx}
                    line={line}
                    line_items={@line_items}
                    freeze={@effective_freeze}
                    frozen_offsets={@frozen_offsets}
                    field_prefix={@field_prefix}
                    read_only={@read_only}
                    currency={@currency}
                    add_item_label={@add_item_label}
                    add_item_event={@add_item_event}
                    line_errors={@line_errors}
                  />
                <% end %>
                <%= for {name, value} <- hidden_line_inputs(@field_prefix, idx, line, @visible_columns) do %>
                  <input type="hidden" name={name} value={value} />
                <% end %>
                <%!-- delete column --%>
                <div
                  class="flex items-center justify-center bg-base-100 border-b border-base-300/60 group-hover:bg-base-200 sticky right-0 z-10 frozen-right"
                  style="width: 36px; min-width: 36px; min-height: 34px;"
                  role="gridcell"
                >
                  <%= if not @read_only and length(@line_items) > @min_items do %>
                    <button
                      type="button"
                      phx-click="remove_line"
                      phx-value-index={idx}
                      tabindex="-1"
                      class="p-1 text-base-content/50 hover:text-error rounded transition"
                      title="Delete line"
                      aria-label={"Delete line #{idx + 1}"}
                    >
                      <span class="hero-trash size-3.5" />
                    </button>
                  <% end %>
                </div>
              </div>
            <% end %>
          </div>
        </div>
      </div>

      <%!-- Add line --%>
      <%= if not @read_only do %>
        <button
          type="button"
          phx-click="add_line"
          data-role="add-line"
          class="w-full flex items-center justify-center gap-1.5 px-3 py-2 rounded-b-lg text-[12.5px] text-base-content/80 border-t border-neutral hover:bg-base-300"
        >
          <span class="hero-plus size-3.5" /> Add line
        </button>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Cell rendering
  # ============================================================================

  attr(:col, :map, required: true)
  attr(:index, :integer, required: true)
  attr(:row_index, :integer, required: true)
  attr(:line, :map, required: true)
  attr(:line_items, :list, required: true)
  attr(:freeze, :integer, required: true)
  attr(:frozen_offsets, :list, required: true)
  attr(:field_prefix, :string, required: true)
  attr(:read_only, :boolean, required: true)
  attr(:currency, :string, required: true)
  attr(:add_item_label, :string, default: nil)
  attr(:add_item_event, :string, default: nil)
  attr(:line_errors, :map, default: %{})

  defp cell(assigns) do
    assigns =
      assign(assigns, :error, get_in(assigns.line_errors, [assigns.row_index, assigns.col.key]))

    ~H"""
    <div
      class={[
        "flex items-center border-b border-base-300/60 border-r border-base-300/60 bg-base-100 group-hover:bg-base-200",
        @col[:align] == :right && "justify-end",
        @index < @freeze && "sticky z-10 bg-base-100 group-hover:bg-base-200",
        @index == @freeze - 1 && "frozen-last",
        @error && "ring-2 ring-inset ring-error"
      ]}
      style={cell_style(@col, @index, @freeze, @frozen_offsets)}
      title={@error}
      role="gridcell"
    >
      <.cell_input
        col={@col}
        row_index={@row_index}
        line={@line}
        line_items={@line_items}
        field_prefix={@field_prefix}
        read_only={@read_only}
        currency={@currency}
        add_item_label={@add_item_label}
        add_item_event={@add_item_event}
      />
    </div>
    """
  end

  defp cell_input(%{col: %{kind: :computed_amount}} = assigns) do
    amount = line_amount(assigns.line)

    assigns = assign(assigns, :display, Formatting.format_currency(amount, assigns.currency))

    ~H"""
    <div class="w-full px-2.5 py-1.5 text-right tabular-nums font-medium">
      {@display}
    </div>
    """
  end

  defp cell_input(%{col: %{kind: :computed_tax}} = assigns) do
    normalized_line = DocumentFormTotals.normalize_line_tax(assigns.line)
    tax = DocumentFormTotals.line_tax_amount(normalized_line)
    display = Formatting.format_currency(tax, assigns.currency)

    tax_title =
      case normalized_line["tax_details"] do
        details when is_list(details) and details != [] ->
          detail_label = if length(details) == 1, do: "tax detail", else: "tax details"
          "#{display} from #{length(details)} #{detail_label}"

        _ ->
          "Computed tax"
      end

    assigns =
      assigns
      |> assign(:display, display)
      |> assign(:tax, tax)
      |> assign(:tax_title, tax_title)

    ~H"""
    <div class="w-full px-2.5 py-1.5 text-right tabular-nums text-base-content/80" title={@tax_title}>
      {@display}
    </div>
    <input type="hidden" name={field_name(@field_prefix, @row_index, @col.key)} value={Decimal.to_string(@tax)} />
    """
  end

  defp cell_input(%{col: %{kind: :item_select}} = assigns) do
    current_id = to_string(read_value(assigns.line, assigns.col) || "")

    current_name =
      case Enum.find(assigns.col.options, fn o -> to_string(o.id) == current_id end) do
        %{name: n} -> n
        _ -> ""
      end

    list_id = "#{assigns.field_prefix}-#{assigns.row_index}-item-list"

    assigns =
      assigns
      |> assign(:current_id, current_id)
      |> assign(:current_name, current_name)
      |> assign(:list_id, list_id)

    ~H"""
    <div class="w-full h-full relative" phx-hook="ItemCombobox" id={"#{@field_prefix}-#{@row_index}-item-combo"}>
      <input type="hidden" name={field_name(@field_prefix, @row_index, @col.key)} value={@current_id} data-role="item-id" />
      <input
        type="text"
        list={@list_id}
        value={@current_name}
        placeholder="Search items…"
        disabled={@read_only}
        autocomplete="off"
        phx-debounce="300"
        aria-label={"#{@col.label}, line #{@row_index + 1}"}
        data-role="item-name"
        data-index={to_string(@row_index)}
        class={[
          "w-full h-full py-1.5 bg-transparent border-0 outline-none focus:bg-primary/10 focus:ring-2 focus:ring-inset focus:ring-primary focus:rounded-sm disabled:opacity-60 text-[12.5px] text-base-content",
          if(is_binary(@add_item_event) and @read_only != true, do: "pl-2 pr-8", else: "px-2")
        ]}
      />
      <%= if is_binary(@add_item_event) and @read_only != true do %>
        <button
          type="button"
          phx-click={@add_item_event}
          phx-value-transaction-id={@row_index}
          class="absolute right-1 top-1/2 -translate-y-1/2 p-1 text-base-content/50 hover:text-primary rounded"
          title={@add_item_label || "Add item"}
        >
          <span class="hero-plus size-3.5" />
        </button>
      <% end %>
      <datalist id={@list_id}>
        <%= for opt <- @col.options do %>
          <option value={opt.name} data-id={opt.id}></option>
        <% end %>
      </datalist>
    </div>
    """
  end

  defp cell_input(%{col: %{kind: :account_select}} = assigns) do
    current_id = to_string(read_value(assigns.line, assigns.col) || "")

    current_name =
      case Enum.find(assigns.col.options, fn o -> to_string(o.id) == current_id end) do
        %{name: name} -> name
        _ -> ""
      end

    list_id = "#{assigns.field_prefix}-#{assigns.row_index}-#{assigns.col.key}-account-list"

    assigns =
      assigns
      |> assign(:current_id, current_id)
      |> assign(:current_name, current_name)
      |> assign(:list_id, list_id)

    ~H"""
    <div
      class="w-full h-full relative"
      phx-hook="AccountCombobox"
      id={"#{@field_prefix}-#{@row_index}-#{@col.key}-account-combo"}
    >
      <input type="hidden" name={field_name(@field_prefix, @row_index, @col.key)} value={@current_id} data-role="account-id" />
      <input
        type="text"
        list={@list_id}
        value={@current_name}
        placeholder="Search accounts..."
        disabled={@read_only}
        autocomplete="off"
        phx-debounce="300"
        aria-label={"#{@col.label}, line #{@row_index + 1}"}
        data-role="account-name"
        class="w-full h-full px-2 py-1.5 bg-transparent border-0 outline-none focus:bg-primary/10 focus:ring-2 focus:ring-inset focus:ring-primary focus:rounded-sm disabled:opacity-60 text-[12.5px] text-base-content"
      />
      <datalist id={@list_id}>
        <%= for opt <- @col.options do %>
          <option value={opt.name} label={opt[:label]} data-id={opt.id}></option>
        <% end %>
      </datalist>
    </div>
    """
  end

  defp cell_input(%{col: %{kind: :select}} = assigns) do
    ~H"""
    <select
      name={field_name(@field_prefix, @row_index, @col.key)}
      disabled={@read_only}
      aria-label={"#{@col.label}, line #{@row_index + 1}"}
      class="w-full h-full px-2 py-1.5 bg-transparent border-0 outline-none focus:bg-primary/10 focus:ring-2 focus:ring-inset focus:ring-primary focus:rounded-sm disabled:opacity-60 text-[12.5px] text-base-content"
    >
      <option value=""></option>
      <%= for opt <- @col.options do %>
        <option value={opt.id} selected={to_string(read_value(@line, @col)) == to_string(opt.id)}>
          {opt.name}
        </option>
      <% end %>
    </select>
    """
  end

  defp cell_input(%{col: %{kind: kind}} = assigns) when kind in [:number, :currency] do
    assigns = assign(assigns, :value, read_value(assigns.line, assigns.col))

    ~H"""
    <input
      type="number"
      name={field_name(@field_prefix, @row_index, @col.key)}
      value={@value}
      step="any"
      min="0"
      placeholder={Map.get(@col, :placeholder, if(@col[:align] == :right, do: "0.00", else: ""))}
      disabled={@read_only}
      phx-debounce="300"
      aria-label={"#{@col.label}, line #{@row_index + 1}"}
      class="w-full h-full px-2 py-1.5 text-right tabular-nums bg-transparent border-0 outline-none focus:bg-primary/10 focus:ring-2 focus:ring-inset focus:ring-primary focus:rounded-sm disabled:opacity-60 text-[12.5px]"
    />
    """
  end

  defp cell_input(%{col: %{kind: :date}} = assigns) do
    assigns = assign(assigns, :value, read_value(assigns.line, assigns.col))

    ~H"""
    <input
      type="date"
      name={field_name(@field_prefix, @row_index, @col.key)}
      value={@value}
      disabled={@read_only}
      phx-debounce="300"
      aria-label={"#{@col.label}, line #{@row_index + 1}"}
      class="w-full h-full px-2 py-1.5 bg-transparent border-0 outline-none focus:bg-primary/10 focus:ring-2 focus:ring-inset focus:ring-primary focus:rounded-sm disabled:opacity-60 text-[12.5px]"
    />
    """
  end

  defp cell_input(%{col: %{kind: :text}} = assigns) do
    assigns = assign(assigns, :value, read_value(assigns.line, assigns.col))

    ~H"""
    <input
      type="text"
      name={field_name(@field_prefix, @row_index, @col.key)}
      value={@value}
      placeholder={Map.get(@col, :placeholder, "")}
      disabled={@read_only}
      phx-debounce="300"
      aria-label={"#{@col.label}, line #{@row_index + 1}"}
      class="w-full h-full px-2 py-1.5 bg-transparent border-0 outline-none focus:bg-primary/10 focus:ring-2 focus:ring-inset focus:ring-primary focus:rounded-sm disabled:opacity-60 text-[12.5px] text-base-content"
    />
    """
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  def row_num_width, do: @row_num_width

  defp visible_column_specs(columns, visible_keys) do
    by_key = Map.new(columns, fn c -> {c.key, c} end)

    visible_keys
    |> Enum.map(&Map.get(by_key, &1))
    |> Enum.reject(&is_nil/1)
  end

  defp frozen_offsets(visible, freeze) do
    {offsets, _} =
      Enum.reduce(0..(max(freeze, 1) - 1), {[], @row_num_width}, fn i, {acc, acc_left} ->
        case Enum.at(visible, i) do
          nil ->
            {acc, acc_left}

          col ->
            {acc ++ [acc_left], acc_left + col.width}
        end
      end)

    offsets
  end

  defp sheet_min_width_style(visible) do
    total = @row_num_width + 36 + Enum.reduce(visible, 0, fn c, acc -> acc + c.width end)
    "min-width: #{total}px; width: 100%;"
  end

  defp cell_style(col, i, freeze, offsets) do
    base = column_size_style(col, i, freeze) <> " min-height: 34px;"

    if i < freeze do
      left = Enum.at(offsets, i, @row_num_width)
      base <> " left: #{left}px;"
    else
      base
    end
  end

  defp header_cell_style(col, i, freeze, offsets) do
    base = column_size_style(col, i, freeze) <> " height: 32px;"

    if i < freeze do
      left = Enum.at(offsets, i, @row_num_width)
      base <> " left: #{left}px;"
    else
      base
    end
  end

  # Flex columns (e.g. description) expand to absorb extra horizontal space
  # when the container is wider than the sum of column widths. Sticky/frozen
  # columns always keep fixed widths so their left offsets stay correct.
  defp column_size_style(col, i, freeze) do
    flex? = col[:flex?] == true and i >= freeze

    if flex? do
      "flex: 1 1 #{col.width}px; min-width: #{col.width}px;"
    else
      "width: #{col.width}px; min-width: #{col.width}px; max-width: #{col.width}px;"
    end
  end

  defp field_name(prefix, idx, key), do: "#{prefix}[#{idx}][#{key}]"

  defp hidden_line_inputs(prefix, idx, line, visible_columns) when is_map(line) do
    scalar_inputs =
      @hidden_state_fields
      |> Enum.reject(&(&1 in visible_columns))
      |> Enum.flat_map(fn field ->
        flatten_hidden_value(field_name(prefix, idx, field), line[field])
      end)

    dimension_inputs =
      flatten_hidden_value(field_name(prefix, idx, "dimensions"), line["dimensions"] || %{})

    tax_detail_inputs =
      flatten_hidden_value(field_name(prefix, idx, "tax_details"), line["tax_details"] || [])

    scalar_inputs ++ dimension_inputs ++ tax_detail_inputs
  end

  defp hidden_line_inputs(_prefix, _idx, _line, _visible_columns), do: []

  defp flatten_hidden_value(_name, nil), do: []
  defp flatten_hidden_value(_name, ""), do: []
  defp flatten_hidden_value(_name, []), do: []
  defp flatten_hidden_value(name, %Decimal{} = value), do: [{name, Decimal.to_string(value)}]
  defp flatten_hidden_value(name, %{__struct__: _} = value), do: [{name, to_string(value)}]

  defp flatten_hidden_value(name, values) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> flatten_hidden_value("#{name}[#{index}]", value) end)
  end

  defp flatten_hidden_value(_name, value) when is_map(value) and map_size(value) == 0, do: []

  defp flatten_hidden_value(name, value) when is_map(value) do
    Enum.flat_map(value, fn {key, nested_value} ->
      flatten_hidden_value("#{name}[#{key}]", nested_value)
    end)
  end

  defp flatten_hidden_value(name, value), do: [{name, to_string(value)}]

  # Dimension values live in the nested "dimensions" map after form
  # normalization; fall back to the flat key for raw form params.
  defp read_value(line, %{key: "dimension_" <> dim = key}) when is_map(line) do
    get_in(line, ["dimensions", dim]) || Map.get(line, key) || ""
  end

  defp read_value(line, %{key: key}) when is_map(line) do
    Map.get(line, key) || Map.get(line, to_string(key)) || ""
  end

  defp column_has_data?(%{kind: kind}, _line_items)
       when kind in [:computed_amount, :computed_tax],
       do: false

  defp column_has_data?(col, line_items) do
    Enum.any?(line_items, fn line -> read_value(line, col) not in [nil, ""] end)
  end

  defp group_columns(columns) do
    columns
    |> Enum.group_by(& &1.group)
    |> Enum.sort_by(fn {g, _} -> group_order(g) end)
  end

  @group_order ~w(Basics Pricing Tax Accounting Dates Custom Totals)
  defp group_order(g), do: Enum.find_index(@group_order, &(&1 == g)) || 99

  defp line_amount(line) do
    amt = to_decimal(Map.get(line, "amount") || Map.get(line, :amount))

    if Decimal.eq?(amt, 0) do
      q = to_decimal(Map.get(line, "quantity") || Map.get(line, :quantity) || "1")
      r = to_decimal(Map.get(line, "rate") || Map.get(line, :rate) || "0")
      d = to_decimal(Map.get(line, "discount_amount") || Map.get(line, :discount_amount) || "0")
      Decimal.sub(Decimal.mult(q, r), d) |> max_decimal(Decimal.new(0))
    else
      amt
    end
  end

  defp to_decimal(nil), do: Decimal.new(0)
  defp to_decimal(""), do: Decimal.new(0)
  defp to_decimal(%Decimal{} = d), do: d
  defp to_decimal(n) when is_integer(n) or is_float(n), do: Decimal.new("#{n}")

  defp to_decimal(s) when is_binary(s) do
    case s |> String.replace(",", "") |> Decimal.parse() do
      {d, _} -> d
      :error -> Decimal.new(0)
    end
  end

  defp max_decimal(a, b), do: if(Decimal.gt?(a, b), do: a, else: b)
end

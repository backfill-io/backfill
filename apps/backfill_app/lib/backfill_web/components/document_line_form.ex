# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.DocumentLineForm do
  @moduledoc "Editable document lines, dimension selectors and draft calculation beside the document fields."
  use Phoenix.Component

  alias BackfillWeb.Components.DocumentDimensions
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsGrid
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Components.TransactionTotalsPanel

  attr(:type, :atom, values: [:customer, :vendor], required: true)
  attr(:id, :string, required: true)
  attr(:name, :string, required: true)
  attr(:value, :string, default: nil)
  attr(:party_source, :any, required: true)
  attr(:target, :atom, required: true)
  attr(:on_select, :string, required: true)
  attr(:label, :string, default: nil)
  attr(:required, :boolean, default: false)
  attr(:allow_clear, :boolean, default: true)

  def party(assigns) do
    assigns = assign(assigns, :title, String.capitalize(Atom.to_string(assigns.type)))

    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-4">{@title}</h3>
      <div>
        <label class="block text-sm font-medium text-base-content/70 mb-1">
          {@label || @title} <span :if={@required} class="text-error">*</span>
        </label>
        <.live_component module={SearchableSelect} id={@id} name={@name} value={@value} party_source={@party_source}
          placeholder={"Search #{@type}s..."} on_select={@on_select} add_new_label={"Add new #{@type}"}
          add_new_event="open_party_creator" add_new_payload={%{party_type: @type, target: @target}} allow_clear={@allow_clear} />
      </div>
    </div>
    """
  end

  attr(:prefix, :string, required: true)
  attr(:columns, :any, required: true, doc: "Column builder for this document family")
  attr(:items, :list, default: [])
  attr(:accounts, :list, default: [])
  attr(:classes, :list, default: [])
  attr(:locations, :list, default: [])
  attr(:dimension_class, :any, default: nil)
  attr(:dimension_location, :any, default: nil)
  attr(:dimensions_per_line, :boolean, default: false)
  attr(:currency, :string, required: true)
  attr(:line_items, :list, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:picker_open, :boolean, required: true)
  attr(:calculation, :map, default: nil)
  attr(:status, :atom, required: true)
  attr(:stale, :boolean, required: true)
  attr(:removed_line, :map, default: nil)
  slot(:inner_block, required: true)

  def editor(assigns) do
    ~H"""
    <TransactionTotalsPanel.totals_form_layout>
      <:main>
        {render_slot(@inner_block)}
        <DocumentDimensions.panel classes={@classes} locations={@locations} dimension_class={@dimension_class} dimension_location={@dimension_location} />
        <LineItemsGrid.grid
          id={"#{@prefix}-line-items-grid"}
          line_items={@line_items}
          columns={LineItemsColumns.editor_columns(@columns, @dimensions_per_line, items: @items, accounts: @accounts, classes: @classes, locations: @locations)}
          visible_columns={@visible_columns}
          currency={@currency}
          picker_open={@picker_open}
          toggle_column_event="toggle_line_column"
          toggle_column_picker_event="toggle_line_column_picker"
          close_column_picker_event="close_line_column_picker"
          removed_line_notice={@removed_line && "Line #{@removed_line.index + 1} removed"}
          undo_remove_event="undo_remove_line"
        />
      </:main>
      <:rail>
        <TransactionTotalsPanel.transaction_totals_panel
          id={"#{@prefix}-form-totals-panel"}
          title="Draft totals"
          variant={:form}
          calculation={@calculation}
          currency={@currency}
          line_items={@line_items}
          status={@status}
          stale={@stale}
          show_recalculate={true}
          show_recalculate_button={false}
          recalculate_event="recalculate"
        />
      </:rail>
    </TransactionTotalsPanel.totals_form_layout>
    """
  end
end

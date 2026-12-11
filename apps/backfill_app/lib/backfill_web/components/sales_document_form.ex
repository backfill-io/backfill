# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.SalesDocumentForm do
  @moduledoc "Customer, dimensions, line grid and totals shared by the quote and sales receipt editors."
  use BackfillWeb, :html

  alias BackfillWeb.Components.DocumentLineForm
  alias BackfillWeb.Components.LineItemsColumns

  alias BackfillWeb.Live.Canonical.DocumentFormHelpers

  attr(:name, :string, required: true)
  attr(:value, :string, required: true)

  def currency(assigns) do
    ~H"""
    <div>
      <label class="block text-sm font-medium text-base-content/70 mb-1">Currency</label>
      <.styled_select name={@name} value={@value} options={DocumentFormHelpers.currency_options(assigns, @value)} />
    </div>
    """
  end

  attr(:name, :string, required: true)
  attr(:form, :any, required: true)
  attr(:customer_id, :string, default: nil)
  attr(:party_source, :any, required: true)
  attr(:customer_required, :boolean, default: false)
  attr(:customer_target, :atom, required: true)
  attr(:recover, :string, default: nil)
  attr(:line_items, :list, required: true)
  attr(:items, :list, required: true)
  attr(:line_visible_columns, :list, required: true)
  attr(:line_column_picker_open, :boolean, required: true)
  attr(:classes, :list, required: true)
  attr(:locations, :list, required: true)
  attr(:dimension_class, :string, default: nil)
  attr(:dimension_location, :string, default: nil)
  attr(:dimensions_per_line, :boolean, required: true)
  attr(:calculation, :map, default: nil)
  attr(:calculation_status, :atom, required: true)
  attr(:calculation_stale?, :boolean, required: true)
  slot(:hidden_fields)
  slot(:inner_block, required: true)

  def editor(assigns) do
    assigns = assign(assigns, :prefix, String.replace(assigns.name, "_", "-"))

    ~H"""
    <div class="p-4">
      <.form for={@form} id={"#{@prefix}-form"} phx-window-focus="refresh_editor_options" phx-change="validate" phx-submit="save" phx-auto-recover={@recover} class="space-y-6">
        {render_slot(@hidden_fields)}
        <DocumentLineForm.editor
          prefix={@prefix}
          columns={&LineItemsColumns.invoice_columns/1}
          items={@items}
          classes={@classes}
          locations={@locations}
          dimension_class={@dimension_class}
          dimension_location={@dimension_location}
          dimensions_per_line={@dimensions_per_line}
          line_items={@line_items}
          visible_columns={@line_visible_columns}
          picker_open={@line_column_picker_open}
          currency={@form[:currency].value}
          calculation={@calculation}
          status={@calculation_status}
          stale={@calculation_stale?}
        >
          <DocumentLineForm.party
            type={:customer}
            id="form-customer-select"
            name={"#{@name}[customer_id]"}
            value={@customer_id}
            party_source={@party_source}
            on_select="form_customer_selected"
            target={@customer_target}
            required={@customer_required}
            allow_clear={!@customer_required}
          />
          {render_slot(@inner_block)}
        </DocumentLineForm.editor>
      </.form>
    </div>
    """
  end
end

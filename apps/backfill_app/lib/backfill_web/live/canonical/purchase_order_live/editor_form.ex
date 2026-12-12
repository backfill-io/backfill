# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PurchaseOrderLive.EditorForm do
  @moduledoc false
  use BackfillWeb, :html

  alias BackfillWeb.Components.DocumentLineForm
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.OrderDetailsForm

  # ============================================================================
  # PO Form
  # ============================================================================

  attr(:form, :any, required: true)
  attr(:form_mode, :atom, required: true)
  attr(:line_items, :list, default: [])
  attr(:items, :list, default: [])
  attr(:account_options, :list, default: [])
  attr(:line_visible_columns, :list, required: true)
  attr(:line_column_picker_open, :boolean, default: false)
  attr(:party_source, :any, required: true)
  attr(:classes, :list, default: [])
  attr(:locations, :list, default: [])
  attr(:dimension_class, :string, default: nil)
  attr(:dimension_location, :string, default: nil)
  attr(:dimensions_per_line, :boolean, default: false)
  attr(:calculation, :map, default: nil)
  attr(:calculation_status, :atom, default: :idle)
  attr(:calculation_stale?, :boolean, default: false)

  def po_form(assigns) do
    ~H"""
    <div class="p-4">
      <.form for={@form} id="po-form" phx-window-focus="refresh_editor_options" phx-change="validate" phx-submit="save" class="space-y-6">
        <DocumentLineForm.editor
          prefix="purchase-order"
          columns={&LineItemsColumns.purchase_order_columns/1}
          items={@items}
          accounts={@account_options}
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
            type={:vendor}
            id="form-vendor-select"
            name="po[vendor_id]"
            value={@form[:vendor_id].value}
            party_source={@party_source}
            on_select="form_vendor_selected"
            target={:purchase_order_vendor}
            required
            allow_clear={false}
          />

          <OrderDetailsForm.details kind={:purchase_order} form={@form} />
        </DocumentLineForm.editor>
      </.form>
    </div>
    """
  end
end

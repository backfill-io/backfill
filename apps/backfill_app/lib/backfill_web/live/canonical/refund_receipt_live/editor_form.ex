# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.RefundReceiptLive.EditorForm do
  @moduledoc false
  use BackfillWeb, :html

  alias BackfillWeb.Components.DocumentLineForm
  alias BackfillWeb.Components.LineItemsColumns

  # ============================================================================
  # Form Component
  # ============================================================================

  attr(:form, :any, required: true)
  attr(:form_mode, :atom, required: true)
  attr(:party_source, :any, required: true)
  attr(:line_items, :list, default: [])
  attr(:items, :list, default: [])
  attr(:classes, :list, default: [])
  attr(:locations, :list, default: [])
  attr(:dimension_class, :string, default: nil)
  attr(:dimension_location, :string, default: nil)
  attr(:dimensions_per_line, :boolean, default: false)
  attr(:line_visible_columns, :list, required: true)
  attr(:line_column_picker_open, :boolean, default: false)
  attr(:refund_receipt_form_command_token, :string, required: true)
  attr(:calculation, :map, default: nil)
  attr(:calculation_status, :atom, default: :idle)
  attr(:calculation_stale?, :boolean, default: false)

  def refund_receipt_form(assigns) do
    ~H"""
    <div class="p-4">
      <.form
        for={@form}
        id="refund-receipt-form"
        phx-window-focus="refresh_editor_options" phx-change="validate"
        phx-submit="save"
        phx-auto-recover="recover"
        class="space-y-6"
      >
        <input
          type="hidden"
          name="_refund_receipt_form_command"
          value={@refund_receipt_form_command_token}
        />
        <DocumentLineForm.editor
          prefix="refund-receipt"
          columns={&LineItemsColumns.refund_receipt_columns/1}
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
            name="refund_receipt[customer_id]"
            value={@form[:customer_id].value}
            party_source={@party_source}
            on_select="form_customer_selected"
            target={:refund_receipt_customer}
            allow_clear={true}
          />

          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Refund Details</h3>
            <div class="grid grid-cols-2 gap-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Document Number
                </label>
                <input
                  type="text"
                  name="refund_receipt[document_number]"
                  value={@form[:document_number].value}
                  placeholder="e.g., RR-001"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Status
                </label>
                <.styled_select
                  name="refund_receipt[status]"
                  value={@form[:status].value}
                  options={[
                    {"Pending", "pending"},
                    {"Succeeded", "succeeded"},
                    {"Failed", "failed"},
                    {"Canceled", "canceled"}
                  ]}
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Currency
                </label>
                <.styled_select
                  name="refund_receipt[currency]"
                  value={@form[:currency].value}
                  options={
                    BackfillWeb.Live.Canonical.DocumentFormHelpers.currency_options(
                      assigns,
                      @form[:currency].value
                    )
                  }
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Refund Date
                </label>
                <input
                  type="date"
                  name="refund_receipt[refund_date]"
                  value={@form[:refund_date].value}
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Reason
                </label>
                <input
                  type="text"
                  name="refund_receipt[reason]"
                  value={@form[:reason].value}
                  placeholder="e.g., duplicate, fraudulent, requested_by_customer"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Payment ID
                </label>
                <input
                  type="text"
                  name="refund_receipt[payment_id]"
                  value={@form[:payment_id].value}
                  placeholder="e.g., pi_abc123"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Charge ID
                </label>
                <input
                  type="text"
                  name="refund_receipt[charge_id]"
                  value={@form[:charge_id].value}
                  placeholder="e.g., ch_abc123"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
            </div>
          </div>
        </DocumentLineForm.editor>
      </.form>
    </div>
    """
  end
end

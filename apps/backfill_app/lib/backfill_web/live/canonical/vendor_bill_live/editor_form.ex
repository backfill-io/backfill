# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorBillLive.EditorForm do
  @moduledoc false
  use BackfillWeb, :html

  alias BackfillWeb.Components.DocumentLineForm
  alias BackfillWeb.Components.LineItemsColumns

  # ============================================================================
  # Bill Form Component
  # ============================================================================

  attr(:form, :any, required: true)
  attr(:party_source, :any, required: true)
  attr(:items, :list, required: true)
  attr(:account_options, :list, required: true)
  attr(:line_items, :list, required: true)
  attr(:form_mode, :atom, required: true)
  attr(:line_visible_columns, :list, required: true)
  attr(:line_column_picker_open, :boolean, default: false)
  attr(:calculation, :map, default: nil)
  attr(:calculation_status, :atom, default: :idle)
  attr(:calculation_stale?, :boolean, default: false)
  attr(:vendor_bill_form_command_token, :string, required: true)

  def bill_form(assigns) do
    ~H"""
    <div class="p-6">
      <.form
        for={@form}
        id="bill-form"
        phx-window-focus="refresh_editor_options" phx-change="validate"
        phx-submit="save"
        phx-auto-recover="recover"
        class="space-y-6"
      >
        <input
          type="hidden"
          name="_vendor_bill_form_command"
          value={@vendor_bill_form_command_token}
        />
        <DocumentLineForm.editor
          prefix="vendor-bill"
          columns={&LineItemsColumns.vendor_bill_columns/1}
          items={@items}
          accounts={@account_options}
          line_items={@line_items}
          visible_columns={@line_visible_columns}
          picker_open={@line_column_picker_open}
          currency={@form[:currency].value}
          calculation={@calculation}
          status={@calculation_status}
          stale={@calculation_stale?}
        >
          <%!-- Vendor --%>
          <DocumentLineForm.party
            type={:vendor}
            id="vendor-select"
            name="bill[vendor_id]"
            value={@form[:vendor_id].value}
            party_source={@party_source}
            on_select="vendor_selected"
            target={:vendor_bill_vendor}
            required
          />

          <%!-- Bill Details --%>
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Bill Details</h3>
            <div class="grid grid-cols-2 gap-4">
              <div class="col-span-2">
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Bill Number
                </label>
                <input
                  type="text"
                  name="bill[document_number]"
                  value={@form[:document_number].value}
                  placeholder="e.g., INV-12345"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Currency <span class="text-error">*</span>
                </label>
                <.styled_select
                  name="bill[currency]"
                  value={@form[:currency].value}
                  options={
                    BackfillWeb.Live.Canonical.DocumentFormHelpers.currency_options(
                      assigns,
                      @form[:currency].value
                    )
                  }
                  required
                />
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Bill Date
                </label>
                <input
                  type="date"
                  name="bill[bill_date]"
                  value={@form[:bill_date].value}
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Due Date
                </label>
                <input
                  type="date"
                  name="bill[due_date]"
                  value={@form[:due_date].value}
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>
            </div>
          </div>

          <%!-- Line Items --%>
          <%= for {line, index} <- Enum.with_index(@line_items) do %>
            <input
              type="hidden"
              name={"lines[#{index}][line_key]"}
              value={line["line_key"]}
            />
            <input
              :if={line["line_ref"] not in [nil, ""]}
              type="hidden"
              name={"lines[#{index}][line_ref]"}
              value={line["line_ref"]}
            />
          <% end %>
        </DocumentLineForm.editor>
      </.form>
    </div>
    """
  end
end

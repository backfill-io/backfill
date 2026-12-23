# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ExpenseLive.EditorForm do
  @moduledoc false
  use BackfillWeb, :html

  alias BackfillWeb.Components.DocumentLineForm
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Live.Canonical.Form1099Field

  # ============================================================================
  # Expense Form
  # ============================================================================

  attr(:form, :any, required: true)
  attr(:form_mode, :atom, required: true)
  attr(:expense_account_options, :list, default: [])
  attr(:payment_account_id, :string, default: nil)
  attr(:payment_account_options, :list, default: [])
  attr(:party_source, :any, required: true)
  attr(:selected_vendor_id, :string, default: nil)
  attr(:line_items, :list, default: [])
  attr(:currency, :string, default: nil)
  attr(:classes, :list, default: [])
  attr(:locations, :list, default: [])
  attr(:dimension_class, :string, default: nil)
  attr(:dimension_location, :string, default: nil)
  attr(:dimensions_per_line, :boolean, default: false)
  attr(:line_visible_columns, :list, required: true)
  attr(:line_column_picker_open, :boolean, default: false)
  attr(:removed_line, :map, default: nil)
  attr(:calculation, :map, default: nil)
  attr(:calculation_status, :atom, default: :idle)
  attr(:calculation_stale?, :boolean, default: false)

  def expense_form(assigns) do
    ~H"""
    <div class="p-4">
      <.form for={@form} id="expense-form" phx-change="validate" phx-submit="save" class="space-y-6">
        <DocumentLineForm.editor
          prefix="expense"
          columns={&LineItemsColumns.expense_columns/1}
          accounts={@expense_account_options}
          classes={@classes}
          locations={@locations}
          dimension_class={@dimension_class}
          dimension_location={@dimension_location}
          dimensions_per_line={@dimensions_per_line}
          removed_line={@removed_line}
          line_items={@line_items}
          visible_columns={@line_visible_columns}
          picker_open={@line_column_picker_open}
          currency={@currency}
          calculation={@calculation}
          status={@calculation_status}
          stale={@calculation_stale?}
        >
          <%!-- Vendor --%>
          <DocumentLineForm.party
            type={:vendor}
            id="vendor-select"
            name="expense[vendor_id]"
            value={@selected_vendor_id}
            party_source={@party_source}
            on_select="vendor_selected"
            target={:expense_vendor}
            label="Vendor/Merchant"
          />

          <%!-- Basic Info --%>
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Expense Details</h3>
            <div class="grid grid-cols-2 gap-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Date <span class="text-error">*</span>
                </label>
                <input
                  type="date"
                  name="expense[expense_date]"
                  value={@form[:expense_date].value}
                  required
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Paid From Account
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="payment-account-select"
                  name="expense[payment_account_id]"
                  value={@payment_account_id}
                  options={@payment_account_options}
                  placeholder="Select payment account..."
                  on_select="payment_account_selected"
                />
                <p class="mt-1 text-xs text-base-content/50">
                  Which bank or credit card was used for this expense
                </p>
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Category
                </label>
                <.styled_select
                  name="expense[category]"
                  value={@form[:category].value}
                  options={[
                    {"Travel", "travel"},
                    {"Meals & Entertainment", "meals"},
                    {"Office Supplies", "office"},
                    {"Software & Subscriptions", "software"},
                    {"Equipment", "equipment"},
                    {"Professional Services", "professional"},
                    {"Utilities", "utilities"},
                    {"Marketing & Advertising", "marketing"},
                    {"Other", "other"}
                  ]}
                  prompt="Select category..."
                />
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Currency
                </label>
                <.styled_select
                  name="expense[currency]"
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
                  Tax Amount
                </label>
                <input
                  type="number"
                  name="expense[tax_amount]"
                  value={@form[:tax_amount].value}
                  step="0.01"
                  min="0"
                  placeholder="0.00"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                />
              </div>

              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Payment Method
                </label>
                <.styled_select
                  name="expense[payment_method]"
                  value={@form[:payment_method].value}
                  options={[
                    {"Credit Card", "credit_card"},
                    {"Debit Card", "debit_card"},
                    {"Cash", "cash"},
                    {"Bank Transfer", "bank_transfer"},
                    {"Check", "check"}
                  ]}
                  prompt="Select method..."
                />
              </div>

              <Form1099Field.select
                id="expense-form-1099-type"
                name="expense[form_1099_type]"
                value={@form[:form_1099_type].value}
              />

              <div class="col-span-2">
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Description
                </label>
                <textarea
                  name="expense[description]"
                  rows="3"
                  placeholder="Brief description..."
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                ><%= @form[:description].value %></textarea>
              </div>
            </div>
          </div>
        </DocumentLineForm.editor>
      </.form>
    </div>
    """
  end
end

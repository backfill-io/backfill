# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesReceiptLive.EditorForm do
  @moduledoc false
  use BackfillWeb, :html

  alias BackfillWeb.Components.SalesDocumentForm
  alias BackfillWeb.Components.SearchableSelect

  attr(:form, :any, required: true)
  attr(:revenue_account_id, :string, default: nil)
  attr(:revenue_account_options, :list, default: [])
  attr(:deposit_account_id, :string, default: nil)
  attr(:deposit_account_options, :list, default: [])

  def details(assigns) do
    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-4">Sales Receipt Details</h3>
      <div class="grid grid-cols-2 gap-4">
        <div>
          <label for="sales-receipt-number" class="block text-sm font-medium text-base-content/70 mb-1">
            Receipt Number
          </label>
          <input
            id="sales-receipt-number"
            type="text"
            name="sales_receipt[document_number]"
            value={@form[:document_number].value}
            placeholder="e.g., SR-001"
            class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
          />
        </div>

        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Date <span class="text-error">*</span>
          </label>
          <input
            type="date"
            name="sales_receipt[receipt_date]"
            value={@form[:receipt_date].value}
            required
            class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
          />
        </div>

        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Category
          </label>
          <.styled_select
            name="sales_receipt[category]"
            value={@form[:category].value}
            options={[
              {"Services", "services"},
              {"Product Sales", "product_sales"},
              {"Consulting", "consulting"},
              {"Interest Income", "interest"},
              {"Rental Income", "rental"},
              {"Royalties", "royalties"},
              {"Other Income", "other"}
            ]}
            prompt="Select category..."
          />
        </div>

        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Income Account
          </label>
          <.live_component
            module={SearchableSelect}
            id="revenue-account-select"
            name="sales_receipt[revenue_account_id]"
            value={@revenue_account_id}
            options={@revenue_account_options}
            placeholder="Select income account..."
            on_select="revenue_account_selected"
          />
        </div>

        <SalesDocumentForm.currency name="sales_receipt[currency]" value={@form[:currency].value} />

        <div>
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Deposit To Account
          </label>
          <.live_component
            module={SearchableSelect}
            id="deposit-account-select"
            name="sales_receipt[deposit_account_id]"
            value={@deposit_account_id}
            options={@deposit_account_options}
            placeholder="Select deposit account..."
            on_select="deposit_account_selected"
          />
          <p class="mt-1 text-xs text-base-content/50">
            Which bank account receives this deposit
          </p>
        </div>

        <div class="col-span-2">
          <label class="block text-sm font-medium text-base-content/70 mb-1">
            Description
          </label>
          <textarea
            name="sales_receipt[description]"
            rows="3"
            placeholder="Brief description..."
            class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
          ><%= @form[:description].value %></textarea>
        </div>
      </div>
    </div>
    """
  end
end

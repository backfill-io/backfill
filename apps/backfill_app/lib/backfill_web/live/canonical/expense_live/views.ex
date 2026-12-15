# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ExpenseLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.ExpenseLive.Data
  alias BackfillWeb.Canonical.ExpenseLive.EditorForm
  alias BackfillWeb.Canonical.ExpenseLive.Form
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.ListConfigs.ExpenseListConfig
  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [format_date: 1]
  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.Formatting,
    only: [format_source: 1, format_currency: 2, format_datetime: 1]

  embed_templates("page.html")

  def render(assigns) do
    visible_cols =
      Enum.filter(assigns.all_columns, fn col ->
        col.id in assigns.visible_columns
      end)

    assigns = assign(assigns, :visible_cols, visible_cols)

    page(assigns)
  end

  attr(:expense, :map, required: true)
  attr(:visible_columns, :list, required: true)

  defp expense_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(amount)} compact>
        <.expense_cell expense={@expense} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:expense, :map, required: true)
  attr(:column, :string, required: true)

  defp expense_cell(%{column: "expense_date"} = assigns) do
    ~H"""
    <span>{format_date(@expense.document_date || @expense.expense_date)}</span>
    """
  end

  defp expense_cell(%{column: "merchant"} = assigns) do
    ~H"""
    <span>{@expense.vendor_name || "-"}</span>
    """
  end

  defp expense_cell(%{column: "description"} = assigns) do
    ~H"""
    <span>{truncate_text(@expense.description, 40)}</span>
    """
  end

  defp expense_cell(%{column: "payment_account"} = assigns) do
    ~H"""
    <span class="truncate block max-w-36">
      {if @expense.payment_account, do: @expense.payment_account.name, else: "-"}
    </span>
    """
  end

  defp expense_cell(%{column: "amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_currency(@expense.amount, @expense.currency)}</span>
    """
  end

  defp expense_cell(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@expense.currency}</span>
    """
  end

  defp expense_cell(%{column: "approval_status"} = assigns) do
    ~H"""
    <.status_badge status={@expense.approval_status} />
    """
  end

  defp expense_cell(%{column: "payment_method"} = assigns) do
    ~H"""
    <span>{@expense.payment_method || "-"}</span>
    """
  end

  defp expense_cell(%{column: "payment_method_type"} = assigns) do
    ~H"""
    <span>{@expense.payment_method_type || "-"}</span>
    """
  end

  defp expense_cell(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{format_source(@expense.source_system)}</span>
    """
  end

  defp expense_cell(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-xs text-base-content/60">{format_datetime(@expense.inserted_at)}</span>
    """
  end

  defp expense_cell(assigns) do
    ~H"""
    <span>-</span>
    """
  end

  # ============================================================================
  # Tab Components
  # ============================================================================

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Expense Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Vendor</dt>
            <dd class="font-medium">{@expense.vendor_name || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Expense Date</dt>
            <dd class="font-medium">
              {format_date(@expense.document_date || @expense.expense_date)}
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd class="font-medium">{@expense.currency}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Category</dt>
            <dd class="font-medium">{@expense.category || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Paid From</dt>
            <dd class="font-medium">
              {if @expense.payment_account, do: @expense.payment_account.name, else: "-"}
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Payment Method</dt>
            <dd>{@expense.payment_method || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Source</dt>
            <dd>{format_source(@expense.source_system)}</dd>
          </div>
          <%= if @expense.description do %>
            <div class="col-span-2">
              <dt class="text-base-content/60">Description</dt>
              <dd>{@expense.description}</dd>
            </div>
          <% end %>
        </dl>
      </div>

      <%= if @detail_line_items != [] do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Line Items</h3>
          <div class="detail-line-items">
            <table class="w-full text-sm">
              <thead>
                <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
                  <th class="text-left pb-2">Expense Account</th>
                  <th class="text-left pb-2">Description</th>
                  <th class="text-right pb-2">Amount</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-neutral/50">
                <%= for line <- @detail_line_items do %>
                  <tr>
                    <td class="py-2" data-label="Expense Account">
                      {line["expense_account_code"] || "-"}
                    </td>
                    <td class="py-2" data-label="Description">{line["description"] || "-"}</td>
                    <td class="py-2 text-right font-medium" data-label="Amount">
                      {if line["amount"],
                        do: format_currency(Decimal.new(line["amount"]), @expense.currency),
                        else: "-"}
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  defp receipt_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Receipt</h3>
      </div>
      <form
        id="receipt-upload-form"
        phx-submit="upload_receipt"
        phx-change="validate_receipt_upload"
        class="p-4"
      >
        <.live_file_input upload={@uploads.receipt} class="hidden" />

        <%= if @expense.receipt_storage_path do %>
          <div>
            <div class="flex items-center justify-between">
              <div class="flex items-center gap-3">
                <span class="hero-document-text size-6 text-base-content/50" />
                <div>
                  <p class="text-sm font-medium">{@expense.receipt_filename || "Receipt"}</p>
                  <p class="text-xs text-base-content/50">
                    {@expense.receipt_content_type}
                    <span class="mx-1">&middot;</span>
                    <label
                      for={@uploads.receipt.ref}
                      class="text-primary/70 hover:text-primary cursor-pointer"
                    >
                      Replace
                    </label>
                  </p>
                </div>
              </div>
              <button
                type="button"
                phx-click="download_receipt"
                class="text-primary hover:text-primary/80 text-sm font-medium"
              >
                Download
              </button>
            </div>

            <%= for entry <- @uploads.receipt.entries do %>
              <div class="mt-3 flex items-center gap-3 text-sm">
                <span class="hero-arrow-up-tray size-4 text-base-content/50" />
                <span class="flex-1">{entry.client_name}</span>
                <button
                  type="button"
                  phx-click="cancel_receipt_upload"
                  phx-value-ref={entry.ref}
                  class="text-error/60 hover:text-error"
                >
                  <span class="hero-x-mark size-4" />
                </button>
                <button
                  type="submit"
                  class="px-3 py-1 text-xs font-medium rounded-full bg-primary text-primary-content hover:bg-primary/90"
                >
                  Upload
                </button>
              </div>
              <%= for err <- upload_errors(@uploads.receipt, entry) do %>
                <p class="text-xs text-error mt-1">{Form.upload_error_to_string(err)}</p>
              <% end %>
            <% end %>
          </div>
        <% else %>
          <div
            class="border-2 border-dashed border-neutral rounded-lg p-4 text-center"
            phx-drop-target={@uploads.receipt.ref}
          >
            <%= if Enum.empty?(@uploads.receipt.entries) do %>
              <div class="space-y-1">
                <span class="hero-camera size-8 text-base-content/30 mx-auto" />
                <p class="text-sm text-base-content/60">
                  Drop a receipt here, or
                  <label
                    for={@uploads.receipt.ref}
                    class="text-primary cursor-pointer hover:underline"
                  >
                    browse
                  </label>
                </p>
                <p class="text-xs text-base-content/40">
                  Images or PDF up to 10MB
                </p>
              </div>
            <% else %>
              <%= for entry <- @uploads.receipt.entries do %>
                <div class="flex items-center justify-center gap-3">
                  <span class="text-sm">{entry.client_name}</span>
                  <button
                    type="button"
                    phx-click="cancel_receipt_upload"
                    phx-value-ref={entry.ref}
                    class="text-error/60 hover:text-error"
                  >
                    <span class="hero-x-mark size-4" />
                  </button>
                  <button
                    type="submit"
                    class="px-3 py-1 text-xs font-medium rounded-full bg-primary text-primary-content hover:bg-primary/90"
                  >
                    Upload
                  </button>
                </div>
                <%= for err <- upload_errors(@uploads.receipt, entry) do %>
                  <p class="text-xs text-error mt-2">{Form.upload_error_to_string(err)}</p>
                <% end %>
              <% end %>
            <% end %>
          </div>
        <% end %>
      </form>
    </div>
    """
  end

  defp expense_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.status_badge status={@expense.approval_status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{format_source(@expense.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Category</span>
          <span>{@expense.category || "-"}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Paid From</span>
          <span>{if @expense.payment_account, do: @expense.payment_account.name, else: "-"}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Receipt</span>
          <span>{if @expense.receipt_storage_path, do: "Attached", else: "None"}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@expense.inserted_at)}</span>
        </div>
        <%= if @expense.submitted_at do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Submitted</span>
            <span>{format_datetime(@expense.submitted_at)}</span>
          </div>
        <% end %>
        <%= if @expense.approved_at do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Approved</span>
            <span>{format_datetime(@expense.approved_at)}</span>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  defp truncate_text(nil, _), do: "-"
  defp truncate_text(text, max_len) when byte_size(text) <= max_len, do: text
  defp truncate_text(text, max_len), do: String.slice(text, 0, max_len) <> "..."

  defp bulk_action_label("set_expense_account"), do: "Set Expense Account"
  defp bulk_action_label("set_payment_account"), do: "Set Payment Account"
  defp bulk_action_label(action), do: String.capitalize(action)
end

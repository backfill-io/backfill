# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.DepositLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.DepositLive.EditorForm
  alias BackfillWeb.Components.ActivityTab
  alias BackfillWeb.Components.JournalEntriesTab
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.ListConfigs.DepositListConfig
  alias BackfillWeb.ListViewConfig
  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [format_date: 1]
  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.Formatting,
    only: [format_source: 1, format_datetime: 1, truncate_id: 1]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  # ============================================================================
  # Row Cells
  # ============================================================================

  attr(:deposit, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:accounts, :map, required: true)

  defp deposit_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(total_amount line_count)}>
        <.cell_content deposit={@deposit} column={col_id} accounts={@accounts} />
    </DataTable.cells>
    """
  end

  attr(:deposit, :map, required: true)
  attr(:column, :string, required: true)
  attr(:accounts, :map, required: true)

  defp cell_content(%{column: "deposit_date"} = assigns) do
    ~H"""
    <span>{format_date(@deposit.deposit_date)}</span>
    """
  end

  defp cell_content(%{column: "document_number"} = assigns) do
    ~H"""
    <span class="font-medium">
      {RecordDisplay.label(@deposit)}
    </span>
    """
  end

  defp cell_content(%{column: "deposit_to_account_id"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">
      {get_account_name(@deposit.deposit_to_account_id, @accounts)}
    </span>
    """
  end

  defp cell_content(%{column: "line_count"} = assigns) do
    ~H"""
    <span class="tabular-nums">{@deposit.line_count || 0}</span>
    """
  end

  defp cell_content(%{column: "total_amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">
      {Formatting.format_currency(@deposit.total_amount, @deposit.currency)}
    </span>
    """
  end

  defp cell_content(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@deposit.currency}</span>
    """
  end

  defp cell_content(%{column: "status"} = assigns) do
    ~H"""
    <.status_badge status={@deposit.status} />
    """
  end

  defp cell_content(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{format_source(@deposit.source_system)}</span>
    """
  end

  defp cell_content(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-xs text-base-content/60">{format_datetime(@deposit.inserted_at)}</span>
    """
  end

  defp cell_content(assigns) do
    ~H"""
    <span>-</span>
    """
  end

  # ============================================================================
  # Group Label
  # ============================================================================

  # ============================================================================
  # Tab Components
  # ============================================================================

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Deposit Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Deposit Date</dt>
            <dd class="font-medium">{format_date(@deposit.deposit_date) || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Bank Account</dt>
            <dd class="font-medium">{get_account_name(@deposit.deposit_to_account_id, @accounts)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Document Number</dt>
            <dd class="font-medium">{@deposit.document_number || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd class="font-medium">{@deposit.currency}</dd>
          </div>
          <%= if @deposit.memo do %>
            <div class="col-span-2">
              <dt class="text-base-content/60">Memo</dt>
              <dd>{@deposit.memo}</dd>
            </div>
          <% end %>
          <%= if @deposit.cashback_amount && Decimal.gt?(@deposit.cashback_amount, Decimal.new(0)) do %>
            <div>
              <dt class="text-base-content/60">Cash Back</dt>
              <dd class="font-medium">
                {Formatting.format_currency(@deposit.cashback_amount, @deposit.currency)}
              </dd>
            </div>
          <% end %>
        </dl>
      </div>

      <%= if @deposit_lines && @deposit_lines != [] do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">
            Deposit Lines ({length(@deposit_lines)})
          </h3>
          <table class="w-full text-sm">
            <thead>
              <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
                <th class="text-left pb-2">Type</th>
                <th class="text-left pb-2">Document / Account</th>
                <th class="text-left pb-2">Description</th>
                <th class="text-right pb-2">Amount</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral/50">
              <%= for line <- @deposit_lines do %>
                <tr>
                  <td class="py-2">
                    <span class="badge badge-sm badge-ghost">
                      {format_doc_type(line["source_document_type"])}
                    </span>
                  </td>
                  <td class="py-2">
                    <%= if line["source_document_type"] == "other" do %>
                      {get_account_name(line["account_id"], @accounts)}
                    <% else %>
                      {line["source_document_number"] || line["source_document_id"] || "-"}
                    <% end %>
                  </td>
                  <td class="py-2">{line["description"] || "-"}</td>
                  <td class="py-2 text-right font-medium">
                    {if line["amount"],
                      do:
                        Formatting.format_currency(
                          Decimal.new(to_string(line["amount"])),
                          @deposit.currency
                        ),
                      else: "-"}
                  </td>
                </tr>
              <% end %>
            </tbody>
            <tfoot>
              <tr class="border-t border-neutral font-medium">
                <td colspan={3} class="pt-2 text-right">Total</td>
                <td class="pt-2 text-right">
                  {Formatting.format_currency(@deposit.total_amount, @deposit.currency)}
                </td>
              </tr>
            </tfoot>
          </table>
        </div>
      <% end %>
    </div>
    """
  end

  defp summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.status_badge status={@deposit.status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{format_source(@deposit.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Account</span>
          <span>{get_account_name(@deposit.deposit_to_account_id, @accounts)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Items</span>
          <span>{@deposit.line_count || 0}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@deposit.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{format_datetime(@deposit.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Account Name Lookup
  # ============================================================================

  def get_account_name(nil, _accounts), do: "-"

  def get_account_name(account_id, accounts) when is_binary(account_id) do
    case Map.get(accounts, account_id) do
      nil -> truncate_id(account_id)
      account -> account.name || truncate_id(account_id)
    end
  end

  def get_account_name(_, _), do: "-"

  defp format_doc_type("payment"), do: "Payment"
  defp format_doc_type("sales_receipt"), do: "Sales Receipt"
  defp format_doc_type("other"), do: "Other Funds"
  defp format_doc_type(nil), do: "-"
  defp format_doc_type(type) when is_binary(type), do: String.capitalize(type)
  defp format_doc_type(_), do: "-"
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.Views do
  @moduledoc """
  HEEx view templates and component functions for LedgerExplorerLive.
  """
  use BackfillWeb, :html

  alias Phoenix.LiveView.JS

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Documents.RecordDisplay
  alias Backfill.Ledger.CurrencyResolution
  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.SavedViews
  alias BackfillWeb.Components.Modal
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.LedgerExplorerLive.CurrencyReview
  alias BackfillWeb.LedgerExplorerLive.EntryForm
  alias BackfillWeb.LedgerExplorerLive.PolicyReview
  alias BackfillWeb.LedgerExplorerLive.TrialBalance, as: TrialBalanceView
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  # ============================================================================
  # Main Views
  # ============================================================================

  attr(:modal, :map, default: nil)

  def period_unlock_modal(assigns) do
    ~H"""
    <.portal :if={@modal} id="closed-period-portal" target="body">
      <%!-- Keep the toolbar behind the dialog and flash notifications above it. --%>
      <.focus_wrap id="closed-period-focus" class="relative z-[115]">
        <Modal.modal
          id="closed-period-dialog"
          title="Closed Period"
          subtitle={@modal.reason}
          on_close="close_period_unlock_modal"
          show_close_button={false}
        >
          <%= if @modal.can_override do %>
            <.form id="period-unlock-form" for={%{}} as={:period_unlock} phx-submit="unlock_period_entry">
              <input :if={@modal.action == :approve_policy_draft} type="hidden"
                name="period_unlock[review_token]" value={@modal.review["token"]} />
              <label for="closing-date-password" class="block text-sm font-medium text-base-content/70 mb-1">
                Closing-Date Password
              </label>
              <input
                type="password"
                id="closing-date-password"
                name="period_unlock[password]"
                autocomplete="off"
                required
                class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
              />
            </.form>
          <% else %>
            <p class="text-sm text-base-content/70">
              <%= case @modal.enforcement do %>
                <% :hard_block -> %>
                  Hard block is enabled. Move the entry date after the closed-through date or reopen the period in Settings.
                <% :password -> %>
                  An administrator can override this closing date with the closing-date password.
                <% _ -> %>
                  Review the period close settings and try again.
              <% end %>
            </p>
          <% end %>
          <:footer>
            <button type="button" phx-click="close_period_unlock_modal" class="btn btn-ghost btn-sm">
              {if @modal.can_override, do: "Cancel", else: "Close"}
            </button>
            <button :if={@modal.can_override} type="submit" form="period-unlock-form" class="btn btn-primary btn-sm">
              Override
            </button>
          </:footer>
        </Modal.modal>
      </.focus_wrap>
    </.portal>
    """
  end

  def header_view(assigns) do
    ~H"""
    <div class="px-4 py-3 md:px-6 md:py-4 bg-base-100 border-b border-neutral">
      <div class="flex items-start justify-between gap-3 md:items-center md:gap-4">
        <div class="min-w-0">
          <h1 class="text-lg md:text-xl font-semibold text-base-content">Ledger Explorer</h1>
          <div class="mt-2 inline-flex rounded-lg border border-neutral bg-base-200 p-1">
            <button
              type="button"
              phx-click="view_change"
              phx-value-view="entries"
              class={[
                "px-2 py-1 text-xs rounded-md transition-colors md:px-3 md:py-1.5 md:text-sm",
                @view == :entries && "bg-base-100 text-base-content shadow-sm",
                @view != :entries && "text-base-content/70 hover:text-base-content"
              ]}
            >
              <span class="md:hidden">Entries</span>
              <span class="hidden md:inline">Journal Entries</span>
            </button>
            <button
              type="button"
              phx-click="view_change"
              phx-value-view="trial_balance"
              class={[
                "px-2 py-1 text-xs rounded-md transition-colors md:px-3 md:py-1.5 md:text-sm",
                @view == :trial_balance && "bg-base-100 text-base-content shadow-sm",
                @view != :trial_balance && "text-base-content/70 hover:text-base-content"
              ]}
            >
              <span class="md:hidden">Trial</span>
              <span class="hidden md:inline">Trial Balance</span>
            </button>
          </div>
        </div>

        <div class="flex items-center gap-1.5 md:gap-3">
          <%= if @view == :entries do %>
            <button
              phx-click="export_csv"
              class="btn btn-ghost btn-sm px-2 md:px-3 text-xs"
              title="Export"
            >
              <.icon name="hero-arrow-down-tray" class="size-3.5" />
              <span class="hidden md:inline">Export</span>
            </button>
            <%= if @last_csv_export do %>
              <.link
                href={@last_csv_export.download_url}
                target="_blank"
                class="btn btn-sm px-2 md:px-3 text-xs text-primary bg-primary/10 hover:bg-primary/20"
                title="Download"
              >
                <.icon name="hero-arrow-down-tray" class="size-3.5" />
                <span class="hidden md:inline">Download</span>
              </.link>
            <% end %>
          <% end %>
          <SavedViews.saved_view_selector
            scope={view_to_scope(@view)}
            saved_views={@saved_views}
            selected_view_id={@selected_view_id}
            show_save_modal={@show_save_modal}
            compact={true}
          />
          <.link :if={@view == :entries} patch={~p"/ledger/entries/new?#{@entry_params}"} class="btn btn-primary btn-sm px-2 md:px-4" title="New Entry">
            <.icon name="hero-plus" class="size-4" />
            <span class="hidden md:inline">New Entry</span>
          </.link>
        </div>
      </div>
    </div>
    """
  end

  def trial_balance_view(assigns) do
    ~H"""
    <div class="px-6 py-4 bg-base-100 border-b border-neutral">
      <form phx-change="trial_balance_change" class="flex flex-wrap items-end gap-4">
        <div class="min-w-[180px]">
          <label class="block text-xs font-medium text-base-content/60 mb-1">As of date</label>
          <input
            type="date"
            name="as_of"
            value={Date.to_iso8601(@trial_balance_as_of)}
            class="input input-sm input-bordered w-full"
          />
        </div>

        <%= if @trial_balance_report do %>
          <div class="text-sm text-base-content/60 pb-2">
            <%= if @trial_balance_report.balanced? do %>
              <span class="inline-flex items-center gap-1 text-success">
                <.icon name="hero-check-circle" class="size-4" /> Balanced
              </span>
            <% else %>
              <span class="inline-flex items-center gap-1 text-warning">
                <.icon name="hero-exclamation-triangle" class="size-4" /> Unbalanced
              </span>
            <% end %>
          </div>
        <% end %>
      </form>
    </div>

    <div :if={@currency_notice} class="p-6">
      <ReportComponents.currency_notice notice={@currency_notice} subject="The trial balance" />
    </div>

    <div
      :if={!@currency_notice}
      id="trial-balance-panes"
      phx-hook="ResizablePanes"
      data-resize-storage-key="trial-balance-accounts-pane-pct"
      class="min-h-0 flex-1 flex overflow-hidden"
    >
      <div
        id="trial-balance-accounts"
        data-pane="accounts"
        class={[
          "min-w-0 flex-1 overflow-auto bg-base-100",
          @trial_balance_selected_account && "hidden lg:block"
        ]}
      >
        <%= if is_nil(@trial_balance_report) do %>
          <div class="p-8 text-sm text-base-content/60">
            No trial balance data available.
          </div>
        <% else %>
          <% grouped = TrialBalanceView.group_trial_balance_rows(@trial_balance_report.rows) %>
          <table class="w-full">
            <thead class="sticky top-0 bg-base-200 z-10">
              <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                <th class="px-4 py-3">Account</th>
                <th class="px-4 py-3">Name</th>
                <th class="px-4 py-3 text-right">Debit</th>
                <th class="px-4 py-3 text-right">Credit</th>
              </tr>
            </thead>
            <tbody>
              <%= for {type, rows, subtotals} <- grouped do %>
                <tr class="bg-base-200/60">
                  <td
                    colspan="4"
                    class="px-4 py-2 text-xs font-semibold text-base-content/70 uppercase tracking-wide"
                  >
                    {TrialBalanceView.type_label(type)}
                  </td>
                </tr>
                <%= for row <- rows do %>
                  <tr
                    phx-click={row.account_id && "trial_balance_select_account"}
                    phx-value-account_id={row.account_id}
                    class={[
                      "border-b border-neutral/40",
                      row.account_id &&
                        if(row.account_id == @trial_balance_selected_account,
                          do: "cursor-pointer bg-primary/10",
                          else: "cursor-pointer hover:bg-base-200/40"
                        )
                    ]}
                  >
                    <td class="pl-8 pr-4 py-2.5 font-mono text-sm">
                      {row.account_code || row.account_name || "-"}
                    </td>
                    <td class="px-4 py-2.5 text-sm">{row.account_name || "-"}</td>
                    <td class="px-4 py-2.5 text-sm text-right font-mono">
                      {format_amount(row.debit_total)}
                    </td>
                    <td class="px-4 py-2.5 text-sm text-right font-mono">
                      {format_amount(row.credit_total)}
                    </td>
                  </tr>
                <% end %>
                <tr class="border-b-2 border-neutral">
                  <td colspan="2" class="px-4 py-2 text-xs font-semibold text-base-content/60">
                    Total {TrialBalanceView.type_label(type)}
                  </td>
                  <td class="px-4 py-2 text-sm text-right font-mono font-semibold">
                    {format_amount(subtotals.debits)}
                  </td>
                  <td class="px-4 py-2 text-sm text-right font-mono font-semibold">
                    {format_amount(subtotals.credits)}
                  </td>
                </tr>
              <% end %>
            </tbody>
            <tfoot class="bg-base-200 font-semibold">
              <tr>
                <td colspan="2" class="px-4 py-3 text-sm">Total</td>
                <td class="px-4 py-3 text-sm text-right font-mono">
                  {format_amount(@trial_balance_report.totals.debits)}
                </td>
                <td class="px-4 py-3 text-sm text-right font-mono">
                  {format_amount(@trial_balance_report.totals.credits)}
                </td>
              </tr>
            </tfoot>
          </table>
        <% end %>
      </div>

      <div
        data-resize-handle
        role="separator"
        tabindex="0"
        aria-orientation="vertical"
        aria-label="Resize accounts and Account Activity"
        aria-controls="trial-balance-accounts"
        class="hidden lg:block shrink-0 w-1.5 cursor-col-resize touch-none bg-neutral/30 hover:bg-primary/30 focus-visible:bg-primary/30 focus-visible:outline-none"
      ></div>
      <div
        id="trial-balance-activity"
        class={[
          "min-w-0 flex-1 flex-col overflow-hidden bg-base-100",
          if(@trial_balance_selected_account, do: "flex", else: "hidden lg:flex")
        ]}
      >
        <div class="p-4 border-b border-neutral flex items-center justify-between">
          <div>
            <h2 class="text-sm font-semibold text-base-content">Account Activity</h2>
            <p class="text-xs text-base-content/60">
              <%= if @account_detail do %>
                {TrialBalanceView.display_account_label(@account_detail)} · {@account_detail.total_count} transactions
              <% else %>
                Select an account to view activity
              <% end %>
            </p>
          </div>
          <%= if @trial_balance_selected_account do %>
            <button
              type="button"
              phx-click="trial_balance_clear_account"
              class="text-xs text-base-content/60 hover:text-base-content"
            >
              Clear
            </button>
          <% end %>
        </div>

        <%= if @account_detail do %>
          <%!-- Opening Balance --%>
          <div class="px-3 py-2 bg-base-200/50 border-b border-neutral flex justify-between items-center">
            <span class="text-xs font-medium text-base-content/70">Opening Balance</span>
            <span class="font-mono text-xs font-semibold">
              {format_amount(@account_detail.opening_balance)}
            </span>
          </div>

          <div class="min-h-0 flex-1 overflow-auto">
            <table class="w-full text-sm">
              <thead class="sticky top-0 bg-base-200">
                <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                  <th class="px-3 py-2">Date</th>
                  <th class="px-3 py-2">Transaction</th>
                  <th class="px-3 py-2 text-right">Debit</th>
                  <th class="px-3 py-2 text-right">Credit</th>
                  <th class="px-3 py-2 text-right">Balance</th>
                </tr>
              </thead>
              <tbody>
                <%= for txn <- @account_detail.transactions do %>
                  <tr class="border-b border-neutral hover:bg-base-200/40">
                    <td class="px-3 py-2 font-mono text-xs">{Date.to_string(txn.entry_date)}</td>
                    <td class="px-3 py-2">
                      <.link
                        :if={txn.source_document}
                        navigate={txn.source_document.path}
                        class="block text-xs font-medium text-primary hover:underline"
                      >
                        {txn.source_document.label}
                      </.link>
                      <.link
                        patch={~p"/ledger/entries/#{txn.entry_id}"}
                        class={[
                          "block text-xs hover:underline",
                          if(txn.source_document, do: "text-base-content/70", else: "font-medium text-primary")
                        ]}
                      >
                        Journal entry {RecordDisplay.label(Map.put(txn, :id, txn.entry_id))}
                      </.link>
                      <% memo = if RecordDisplay.reference(txn), do: txn.entry_memo || txn.line_memo, else: txn.line_memo %>
                      <div :if={memo} class="text-xs text-base-content/60">{memo}</div>
                    </td>
                    <td class="px-3 py-2 text-right font-mono text-xs">
                      <%= if txn.debit_amount && Decimal.gt?(txn.debit_amount, 0) do %>
                        <span class="text-success">{format_amount(txn.debit_amount)}</span>
                      <% end %>
                    </td>
                    <td class="px-3 py-2 text-right font-mono text-xs">
                      <%= if txn.credit_amount && Decimal.gt?(txn.credit_amount, 0) do %>
                        <span class="text-error">{format_amount(txn.credit_amount)}</span>
                      <% end %>
                    </td>
                    <td class="px-3 py-2 text-right font-mono text-xs font-medium">
                      {format_amount(txn.running_balance)}
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>

          <%!-- Closing Balance --%>
          <div class="px-3 py-2 bg-base-200/50 border-t border-neutral flex justify-between items-center">
            <span class="text-xs font-medium text-base-content/70">Closing Balance</span>
            <span class="font-mono text-xs font-semibold">
              {format_amount(@account_detail.closing_balance)}
            </span>
          </div>

          <%!-- Pagination --%>
          <%= if @account_detail.total_pages > 1 do %>
            <div class="px-3 py-2 border-t border-neutral flex justify-between items-center bg-base-100">
              <button
                type="button"
                phx-click="account_detail_prev_page"
                disabled={@account_detail.page == 1}
                class={[
                  "text-xs px-2 py-1 rounded",
                  @account_detail.page == 1 && "text-base-content/30 cursor-not-allowed",
                  @account_detail.page != 1 &&
                    "text-base-content/70 hover:text-base-content hover:bg-base-200"
                ]}
              >
                ← Previous
              </button>
              <span class="text-xs text-base-content/60">
                Page {@account_detail.page} of {@account_detail.total_pages}
              </span>
              <button
                type="button"
                phx-click="account_detail_next_page"
                disabled={@account_detail.page == @account_detail.total_pages}
                class={[
                  "text-xs px-2 py-1 rounded",
                  @account_detail.page == @account_detail.total_pages &&
                    "text-base-content/30 cursor-not-allowed",
                  @account_detail.page != @account_detail.total_pages &&
                    "text-base-content/70 hover:text-base-content hover:bg-base-200"
                ]}
              >
                Next →
              </button>
            </div>
          <% end %>
        <% else %>
          <div class="flex-1 flex items-center justify-center text-base-content/40 text-sm">
            Click an account to view activity
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  def entries_view(assigns) do
    active_filter_count =
      [
        if(assigns.date_from || assigns.date_to, do: :date),
        assigns.account_filter,
        assigns.status_filter,
        assigns.import_job_id,
        assigns.search,
        assigns.functional_currency,
        assigns.transaction_currency,
        assigns.currency_status
      ]
      |> Enum.count(fn value -> value not in [nil, ""] end)

    assigns = assign(assigns, :active_filter_count, active_filter_count)

    ~H"""
    <%!-- Filters --%>
    <div class="bg-base-100 border-b border-neutral" id="ledger-entry-filters">
      <div class="flex items-center justify-between gap-2 px-4 py-2 md:hidden">
        <button
          type="button"
          phx-click={JS.toggle(to: "#ledger-entry-filters-body")}
          class="inline-flex items-center gap-2 text-sm font-medium text-base-content/70 hover:text-base-content"
        >
          <.icon name="hero-funnel" class="size-4" />
          <span>Filters</span>
          <span :if={@active_filter_count > 0} class="badge badge-primary badge-sm">
            {@active_filter_count}
          </span>
        </button>
      </div>
      <div id="ledger-entry-filters-body" class="hidden px-4 py-3 md:block md:px-6">
        <.form for={%{}} phx-change="filter_change" class="flex flex-col gap-3 md:flex-row md:flex-wrap md:gap-4 md:items-end">
          <.live_component
            module={DateRangePicker}
            id="ledger-date-picker"
            from_key={:date_from}
            to_key={:date_to}
            from_value={@date_from}
            to_value={@date_to}
            label="Date"
            filter_event="filter_change"
          />
          <div class="flex flex-col gap-1 w-full md:flex-1 md:min-w-[200px] md:max-w-[280px]">
            <label class="text-xs font-medium text-base-content/70">Account</label>
            <.live_component
              module={SearchableSelect}
              id="account-filter"
              name="account"
              value={@account_filter}
              options={filter_account_options(@accounts)}
              placeholder="All accounts"
              allow_clear={true}
              on_select="filter_account_selected"
            />
          </div>
          <.styled_select
            name="status"
            value={@status_filter}
            label="Status"
            options={[{"All Statuses", ""}, {"Draft", "draft"}, {"Posted", "posted"}]}
            wrapper_class="w-full md:flex-1 md:min-w-[120px] md:max-w-[150px]"
          />
          <button
            type="button"
            phx-click="clear_filters"
            class="px-3 py-2 text-sm text-base-content/70 hover:text-base-content"
          >
            Clear
          </button>
        </.form>
      </div>
    </div>

    <%= if @import_job_id || @search || @functional_currency || @transaction_currency do %>
      <div id="ledger-extra-filters" class="mx-6 mt-3 flex flex-wrap items-center gap-2 rounded-lg border border-neutral bg-base-200 px-3 py-2 text-sm text-base-content/70">
        <.icon name="hero-funnel-solid" class="size-4 shrink-0 text-primary" />
        <span :if={@import_job_id}>Filtered to import job records</span>
        <span :if={@search} class="break-all">Memo contains “{@search}”</span>
        <span :if={@functional_currency}>Functional currency {String.upcase(@functional_currency)}</span>
        <span :if={@transaction_currency}>Transaction currency {String.upcase(@transaction_currency)}</span>
        <.link navigate="/ledger" class="ml-auto btn btn-outline btn-xs">
          Clear all filters
        </.link>
      </div>
    <% end %>

    <CurrencyReview.list_notice
      :if={@currency_status == "unresolved" and is_nil(@selected_entry) and is_nil(@panel_mode)}
      review={@currency_review}
      total_count={@total_count}
      actor={@actor}
    />

    <%= if @books_closed_through do %>
      <div class="mx-6 mt-3 flex items-center gap-2 rounded-lg border border-warning/30 bg-warning/10 px-3 py-2 text-sm text-warning">
        <.icon name="hero-lock-closed" class="size-4 shrink-0" />
        <span>Books closed through {Formatting.format_date(@books_closed_through)}</span>
      </div>
    <% end %>

    <%!-- Content --%>
    <div class="flex-1 flex overflow-hidden relative">
      <%!-- Entry List --%>
      <div class={
        [
          "flex flex-col border-r border-neutral bg-base-100 overflow-hidden w-full",
          (@panel_mode || @selected_entry) && "lg:w-1/2"
        ]
      }>
        <div class="flex-1 overflow-y-auto">
          <%= if length(@entries) == 0 do %>
            <div class="flex flex-col items-center justify-center h-64 text-base-content/50">
              <.icon name="hero-document-text" class="size-12 mb-3 opacity-50" />
              <p class="text-sm">No journal entries found</p>
            </div>
          <% else %>
            <table class="w-full">
              <thead class="sticky top-0 bg-base-200 z-10">
                <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                  <th class="px-4 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort_entries" phx-value-field="entry_date">
                    <div class="flex items-center gap-1">
                      Date
                      <.sort_indicator field={:entry_date} sort_by={@sort_by} sort_order={@sort_order} />
                    </div>
                  </th>
                  <th class="px-4 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort_entries" phx-value-field="entry_number">
                    <div class="flex items-center gap-1">
                      Entry #
                      <.sort_indicator field={:entry_number} sort_by={@sort_by} sort_order={@sort_order} />
                    </div>
                  </th>
                  <th class="px-4 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort_entries" phx-value-field="memo">
                    <div class="flex items-center gap-1">
                      Memo
                      <.sort_indicator field={:memo} sort_by={@sort_by} sort_order={@sort_order} />
                    </div>
                  </th>
                  <th class="px-4 py-3 text-right">Debit</th>
                  <th class="px-4 py-3 text-right">Credit</th>
                  <th class="px-4 py-3 cursor-pointer hover:text-base-content select-none" phx-click="sort_entries" phx-value-field="status">
                    <div class="flex items-center gap-1">
                      Status
                      <.sort_indicator field={:status} sort_by={@sort_by} sort_order={@sort_order} />
                    </div>
                  </th>
                </tr>
              </thead>
              <tbody>
                <%= for entry <- @entries do %>
                  <.entry_row
                    entry={entry}
                    selected={@selected_entry && @selected_entry.id == entry.id}
                    books_closed_through={@books_closed_through}
                  />
                <% end %>
              </tbody>
            </table>
          <% end %>
        </div>

        <%!-- Pagination --%>
        <div class="px-4 py-3 border-t border-neutral flex flex-wrap items-center justify-end gap-x-3 gap-y-2 bg-base-100">
          <span class="text-sm text-base-content/60 hidden sm:inline">
            Viewing {(@page - 1) * @per_page + 1}–{min(@page * @per_page, @total_count)} of {@total_count} entries
          </span>
          <span class="text-sm text-base-content/60 sm:hidden">
            {(@page - 1) * @per_page + 1}–{min(@page * @per_page, @total_count)} / {@total_count}
          </span>

          <div class="flex items-center gap-1">
            <button
              type="button"
              phx-click="prev_page"
              disabled={@page == 1}
              class="px-3 py-1.5 text-sm font-medium text-base-content bg-base-200 hover:bg-base-300 rounded-l-full disabled:opacity-50 disabled:cursor-not-allowed"
            >
              Previous
            </button>
            <button
              type="button"
              phx-click="next_page"
              disabled={@page >= @total_pages}
              class="px-3 py-1.5 text-sm font-medium text-base-content bg-base-200 hover:bg-base-300 rounded-r-full disabled:opacity-50 disabled:cursor-not-allowed"
            >
              Next
            </button>
          </div>
        </div>
      </div>

      <%!-- Entry Detail / Form (right pane) --%>
      <%= if @panel_mode do %>
        <DetailPane.detail_pane
          id="ledger-detail-pane"
          title={panel_title(@panel_mode, @editing_entry, @selected_entry)}
          breadcrumbs={[{"Ledger", ~p"/ledger?#{@entry_params}"}]}
          expanded={@detail_expanded}
          on_toggle_expand="toggle_detail_expand"
        >
          <.entry_inline_form
            tenant={@tenant}
            panel_mode={@panel_mode}
            form_data={@form_data}
            form_lines={@form_lines}
            form_errors={@form_errors}
            accounts={@accounts}
            editing_entry={@editing_entry}
            selected_entry={@selected_entry}
            line_account_search={@line_account_search}
            line_account_dropdown_open={@line_account_dropdown_open}
            filtered_line_accounts={@filtered_line_accounts}
            classes={@classes}
            locations={@locations}
            books_closed_through={@books_closed_through}
            journal_entry_form_command={@journal_entry_form_command}
          />
          <:footer>
            <DetailPaneFooter.detail_pane_footer
              form_id="entry-form"
              cancel_path={panel_close_path(@selected_entry, @entry_params)}
              save_label="Save Draft"
              save_close_label="Post Entry"
            />
          </:footer>
        </DetailPane.detail_pane>
      <% else %>
        <%= if @selected_entry do %>
          <DetailPane.detail_pane
            id="ledger-detail-pane"
            title={"Journal Entry • #{RecordDisplay.label(@selected_entry)}"}
            breadcrumbs={[{"Ledger", ~p"/ledger?#{@entry_params}"}]}
            expanded={@detail_expanded}
            on_toggle_expand="toggle_detail_expand"
          >
            <:actions>
              <%= if @selected_entry.status == :draft and @selected_entry.lineage_kind != :policy_run do %>
                <button
                  phx-click="delete_entry"
                  phx-value-id={@selected_entry.id}
                  data-confirm="Delete this draft journal entry? This cannot be undone."
                  class="btn btn-ghost btn-sm text-error"
                >
                  <.icon name="hero-trash" class="size-4" /> Delete
                </button>
                <.link
                  patch={~p"/ledger/entries/#{@selected_entry.id}/edit?#{@entry_params}"}
                  class="btn btn-ghost btn-sm"
                >
                  <.icon name="hero-pencil" class="size-4" /> Edit
                </.link>
                <button
                  phx-click="post_entry"
                  phx-value-id={@selected_entry.id}
                  class="btn btn-primary btn-sm"
                >
                  Post
                </button>
              <% end %>
              <%= if @selected_entry.status == :posted and @selected_entry.lineage_kind != :policy_run do %>
                <button
                  phx-click="reverse_entry"
                  phx-value-id={@selected_entry.id}
                  data-confirm="This will create a reversal entry and mark this entry as reversed. Continue?"
                  class="btn btn-ghost btn-sm text-error"
                >
                  <.icon name="hero-arrow-uturn-left" class="size-4" /> Reverse
                </button>
              <% end %>
              <.link
                :if={@selected_entry.status != :draft or @selected_entry.lineage_kind != :policy_run}
                patch={~p"/ledger/entries/#{@selected_entry.id}/duplicate?#{@entry_params}"}
                class="btn btn-ghost btn-sm"
              >
                <.icon name="hero-document-duplicate" class="size-4" /> Duplicate
              </.link>
            </:actions>
            <%= case @policy_review do %>
              <% {:ok, review} -> %>
                <PolicyReview.details
                  review={review}
                  selected_id={@selected_entry.id}
                  source_document={@selected_entry_source}
                  currency={review.entry.functional_currency || @tenant.functional_currency}
                />
              <% notice -> %>
                <p :if={notice} class="px-6 pt-5 text-sm text-base-content/70" role="status">
                  {notice}
                </p>
                <CurrencyReview.entry_notice
                  :if={@currency_review}
                  review={@currency_review}
                  entry={@selected_entry}
                  actor={@actor}
                />
                <.entry_detail_content
                  entry={@selected_entry}
                  source_document={@selected_entry_source}
                  tenant={@tenant}
                  editing_memo={@editing_memo}
                  books_closed_through={@books_closed_through}
                />
            <% end %>
          </DetailPane.detail_pane>
        <% end %>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Private Components
  # ============================================================================

  defp sort_indicator(assigns) do
    ~H"""
    <%= if @sort_by == @field do %>
      <.icon
        name={if @sort_order == :asc, do: "hero-chevron-up", else: "hero-chevron-down"}
        class="size-3"
      />
    <% else %>
      <.icon name="hero-chevron-up-down" class="size-3 opacity-30" />
    <% end %>
    """
  end

  attr(:entry, :map, required: true)
  attr(:selected, :boolean, default: false)
  attr(:books_closed_through, :any, default: nil)

  defp entry_row(assigns) do
    totals = calculate_entry_totals(assigns.entry)
    unresolved? = CurrencyResolution.unresolved?(assigns.entry)
    assigns = assign(assigns, totals: totals, unresolved?: unresolved?)

    ~H"""
    <tr
      phx-click="select_entry"
      phx-value-id={@entry.id}
      class={[
        "border-b border-neutral cursor-pointer transition-colors",
        @selected && "bg-primary/10",
        !@selected && "hover:bg-base-200"
      ]}
    >
      <td class="px-4 py-3 text-sm text-base-content">
        <div class="flex items-center gap-2">
          <span>{Formatting.format_date(@entry.entry_date)}</span>
          <.closed_period_badge :if={closed_period?(@entry.entry_date, @books_closed_through)} />
        </div>
      </td>
      <td class="px-4 py-3 text-sm text-base-content">
        {RecordDisplay.number(@entry) || "-"}
      </td>
      <td class="px-4 py-3 text-sm text-base-content truncate max-w-[200px]">
        {@entry.memo || "-"}
      </td>
      <td class="px-4 py-3 text-sm text-base-content text-right tabular-nums">
        {if @unresolved?, do: ReportComponents.saved_amount(@totals.debit), else: format_amount(@totals.debit)}
      </td>
      <td class="px-4 py-3 text-sm text-base-content text-right tabular-nums">
        {if @unresolved?, do: ReportComponents.saved_amount(@totals.credit), else: format_amount(@totals.credit)}
      </td>
      <td class="px-4 py-3">
        <%= if @entry.status == :draft and @entry.lineage_kind == :policy_run do %>
          <span class="px-2 py-0.5 text-xs font-medium rounded bg-warning/20 text-warning">Needs approval</span>
        <% else %>
          <.status_badge status={@entry.status} />
        <% end %>
      </td>
    </tr>
    """
  end

  attr(:status, :string, required: true)

  defp status_badge(assigns) do
    ~H"""
    <span class={[
      "px-2 py-0.5 text-xs font-medium rounded",
      @status in [:posted, "posted"] && "bg-success/20 text-success",
      @status in [:draft, "draft"] && "bg-warning/20 text-warning",
      @status not in [:posted, :draft, "posted", "draft"] && "bg-base-300 text-base-content/60"
    ]}>
      {String.capitalize(to_string(@status || "unknown"))}
    </span>
    """
  end

  defp closed_period_badge(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1 rounded bg-warning/10 px-1.5 py-0.5 text-xs font-medium text-warning">
      <.icon name="hero-lock-closed" class="size-3" /> Closed
    </span>
    """
  end

  # ============================================================================
  # Entry Form Component
  # ============================================================================

  attr(:panel_mode, :atom, required: true)
  attr(:form_data, :map, required: true)
  attr(:form_lines, :list, required: true)
  attr(:form_errors, :map, required: true)
  attr(:accounts, :list, required: true)
  attr(:editing_entry, :map, default: nil)
  attr(:selected_entry, :map, default: nil)
  attr(:line_account_search, :map, default: %{})
  attr(:line_account_dropdown_open, :any, default: nil)
  attr(:filtered_line_accounts, :list, default: [])
  attr(:classes, :list, default: [])
  attr(:locations, :list, default: [])
  attr(:books_closed_through, :any, default: nil)
  attr(:tenant, :map, required: true)
  attr(:journal_entry_form_command, :map, default: nil)
  attr(:form_id, :string, default: "entry-form")
  attr(:event_target, :any, default: nil)
  attr(:select_recipient, :any, default: nil)
  attr(:recover_event, :string, default: "recover")

  def entry_inline_form(assigns) do
    {total_debits, total_credits} = calculate_form_totals(assigns.form_lines)
    is_balanced = Decimal.equal?(total_debits, total_credits)
    show_class = assigns.classes != []
    show_location = assigns.locations != []

    form_closed? =
      closed_period_date_string?(assigns.form_data["entry_date"], assigns.books_closed_through)

    assigns =
      assigns
      |> assign(:total_debits, total_debits)
      |> assign(:total_credits, total_credits)
      |> assign(:is_balanced, is_balanced)
      |> assign(:show_class, show_class)
      |> assign(:show_location, show_location)
      |> assign(:form_closed?, form_closed?)
      |> assign(:grid_class, je_grid_class(show_class, show_location))
      |> assign(:label_span, je_label_span(show_class, show_location))

    ~H"""
    <div class="min-w-0">
      <%!-- Form --%>
      <form
        id={@form_id}
        phx-change="validate_form"
        phx-submit="save_entry"
        phx-auto-recover={@recover_event}
        phx-target={@event_target}
        class="min-w-0"
      >
        <input
          type="hidden"
          :if={@journal_entry_form_command}
          name="_journal_entry_form_command"
          value={@journal_entry_form_command.token}
        />
        <input :if={@form_data["currency"]} type="hidden" name="entry[currency]" value={@form_data["currency"]} />
        <div class="p-6 space-y-6">
          <%!-- Entry Details --%>
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <h3 class="text-sm font-medium text-base-content mb-4">Entry Details</h3>
            <div class="space-y-4">
              <div class="grid grid-cols-2 gap-4">
                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Date <span class="text-error">*</span>
                  </label>
                  <input
                    type="date"
                    name="entry[entry_date]"
                    value={@form_data["entry_date"]}
                    class={[
                      "w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none",
                      @form_errors["entry_date"] && "border-error"
                    ]}
                    required
                  />
                  <div
                    :if={@form_closed?}
                    class="mt-2 inline-flex items-center gap-1 rounded bg-warning/10 px-2 py-1 text-xs font-medium text-warning"
                  >
                    <.icon name="hero-lock-closed" class="size-3.5" /> Closed period
                  </div>
                </div>
                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Entry Number
                  </label>
                  <input
                    type="text"
                    name="entry[entry_number]"
                    value={@form_data["entry_number"]}
                    placeholder="Auto-generated if blank"
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none"
                  />
                </div>
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Memo
                </label>
                <input
                  type="text"
                  name="entry[memo]"
                  value={@form_data["memo"]}
                  placeholder="Description of this entry"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Post Mode
                </label>
                <select
                  name="entry[post_mode]"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none"
                >
                  <option value="draft" selected={@form_data["post_mode"] == "draft"}>
                    Save as Draft
                  </option>
                  <option value="post" selected={@form_data["post_mode"] == "post"}>
                    Post Immediately
                  </option>
                </select>
              </div>
            </div>
          </div>

          <%!-- Line Items --%>
          <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
            <div class="flex items-center justify-between mb-4">
              <h3 class="text-sm font-medium text-base-content">Line Items</h3>
              <button
                type="button"
                phx-click="add_line" phx-target={@event_target}
                class="inline-flex items-center gap-1 text-xs text-primary hover:text-primary/80"
              >
                <.icon name="hero-plus" class="size-3.5" /> Add Line
              </button>
            </div>

            <%!-- Header --%>
            <div class="flex items-end gap-2 mb-1 px-1">
              <div class={"flex-1 min-w-0 grid #{@grid_class} gap-2"}>
                <div class="col-span-4 text-xs font-medium text-base-content/60 uppercase tracking-wider">Account</div>
                <div class="col-span-3 text-xs font-medium text-base-content/60 uppercase tracking-wider">Description</div>
                <%= if @show_class do %>
                  <div class="col-span-2 text-xs font-medium text-base-content/60 uppercase tracking-wider">Class</div>
                <% end %>
                <%= if @show_location do %>
                  <div class="col-span-2 text-xs font-medium text-base-content/60 uppercase tracking-wider">Location</div>
                <% end %>
                <div class="col-span-2 text-xs font-medium text-base-content/60 uppercase tracking-wider text-right">Debit</div>
                <div class="col-span-2 text-xs font-medium text-base-content/60 uppercase tracking-wider text-right">Credit</div>
              </div>
              <div class="w-6 shrink-0"></div>
            </div>

            <%!-- Rows --%>
            <div class="space-y-0">
              <%= for {line, index} <- Enum.with_index(@form_lines) do %>
                <% line_dims = line["dimensions"] || %{} %>
                <input type="hidden" name={"lines[#{index}][line_ref]"} value={line["line_ref"]} />
                <input
                  type="hidden"
                  name={"lines[#{index}][_dimensions]"}
                  value={Jason.encode!(line_dims)}
                />
                <div class={[
                  "flex items-center gap-2 py-1.5 border-b border-neutral/20",
                  rem(index, 2) == 1 && "bg-base-200/20"
                ]}>
                  <div class={"flex-1 min-w-0 grid #{@grid_class} gap-2"}>
                    <div class="col-span-4">
                      <.live_component
                        module={SearchableSelect}
                        id={if @select_recipient, do: "#{@form_id}-line-account-#{index}", else: "line-account-#{index}"}
                        notify_component={@select_recipient}
                        float?={true}
                        name={"lines[#{index}][account_id]"}
                        value={line["account_id"]}
                        options={EntryForm.account_options(@accounts)}
                        placeholder="Account..."
                        on_select="line_account_selected"
                        transaction_id={to_string(index)}
                      />
                    </div>
                    <div class="col-span-3">
                      <input
                        type="text"
                        name={"lines[#{index}][memo]"}
                        value={line["memo"]}
                        placeholder="Description"
                        class="w-full px-2 py-1.5 text-sm border border-neutral rounded-lg bg-base-100 focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none"
                      />
                    </div>
                    <%= if @show_class do %>
                      <div class="col-span-2">
                        <.live_component
                          module={SearchableSelect}
                          id={if @select_recipient, do: "#{@form_id}-line-class-#{index}", else: "line-class-#{index}"}
                          notify_component={@select_recipient}
                          float?={true}
                          name={"lines[#{index}][dimension_class]"}
                          value={line_dims["class"]}
                          options={Enum.map(@classes, &%{id: &1.name, name: &1.name})}
                          placeholder="Class..."
                          allow_clear={true}
                          on_select="line_class_selected"
                          transaction_id={to_string(index)}
                        />
                      </div>
                    <% end %>
                    <%= if @show_location do %>
                      <div class="col-span-2">
                        <.live_component
                          module={SearchableSelect}
                          id={if @select_recipient, do: "#{@form_id}-line-location-#{index}", else: "line-location-#{index}"}
                          notify_component={@select_recipient}
                          float?={true}
                          name={"lines[#{index}][dimension_location]"}
                          value={line_dims["location"]}
                          options={Enum.map(@locations, &%{id: &1.name, name: &1.name})}
                          placeholder="Location..."
                          allow_clear={true}
                          on_select="line_location_selected"
                          transaction_id={to_string(index)}
                        />
                      </div>
                    <% end %>
                    <div class="col-span-2">
                      <input
                        type="number"
                        step="0.01"
                        min="0"
                        name={"lines[#{index}][debit_amount]"}
                        value={line["debit_amount"]}
                        placeholder="0.00"
                        class="w-full px-2 py-1.5 text-sm text-right font-mono border border-neutral rounded-lg bg-base-100 focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none"
                      />
                    </div>
                    <div class="col-span-2">
                      <input
                        type="number"
                        step="0.01"
                        min="0"
                        name={"lines[#{index}][credit_amount]"}
                        value={line["credit_amount"]}
                        placeholder="0.00"
                        class="w-full px-2 py-1.5 text-sm text-right font-mono border border-neutral rounded-lg bg-base-100 focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none"
                      />
                    </div>
                  </div>
                  <div class="w-6 shrink-0 flex items-center justify-center">
                    <%= if length(@form_lines) > 1 do %>
                      <button
                        type="button"
                        phx-click="remove_line" phx-target={@event_target}
                        phx-value-index={index}
                        class="p-1 rounded text-base-content/30 hover:text-error hover:bg-error/10 transition"
                      >
                        <.icon name="hero-x-mark" class="size-3.5" />
                      </button>
                    <% end %>
                  </div>
                </div>
              <% end %>
            </div>

            <%!-- Totals --%>
            <div class="mt-3 pt-3 border-t border-neutral">
              <div class="flex items-center gap-2 px-1">
                <div class={"flex-1 min-w-0 grid #{@grid_class} gap-2"}>
                  <div class={"#{@label_span} text-sm font-medium text-base-content"}>Totals</div>
                  <div class={[
                    "col-span-2 text-right font-mono text-sm font-semibold",
                    @is_balanced && "text-success",
                    not @is_balanced && "text-error"
                  ]}>
                    {format_currency(@total_debits, @tenant.functional_currency)}
                  </div>
                  <div class={[
                    "col-span-2 text-right font-mono text-sm font-semibold",
                    @is_balanced && "text-success",
                    not @is_balanced && "text-error"
                  ]}>
                    {format_currency(@total_credits, @tenant.functional_currency)}
                  </div>
                </div>
                <div class="w-6 shrink-0"></div>
              </div>
              <div class="mt-2 px-1 text-xs">
                <%= if @is_balanced do %>
                  <span class="text-success flex items-center gap-1">
                    <.icon name="hero-check-circle" class="size-4" /> Balanced
                  </span>
                <% else %>
                  <span class="text-error flex items-center gap-1">
                    <.icon name="hero-exclamation-circle" class="size-4" />
                    Difference: {format_currency(Decimal.sub(@total_debits, @total_credits), @tenant.functional_currency)}
                  </span>
                <% end %>
              </div>
            </div>
          </div>
        </div>

      </form>
    </div>
    """
  end

  # ============================================================================
  # Entry Detail Content
  # ============================================================================

  attr(:entry, :map, required: true)
  attr(:source_document, :map, required: true)
  attr(:tenant, :map, required: true)
  attr(:editing_memo, :boolean, default: false)
  attr(:books_closed_through, :any, default: nil)

  def entry_detail_content(assigns) do
    totals = calculate_entry_totals(assigns.entry)
    # Saved amounts without a currency are shown plainly, never as company currency.
    unresolved? = CurrencyResolution.unresolved?(assigns.entry)
    currency = if unresolved?, do: nil, else: assigns.tenant.functional_currency

    assigns =
      assign(assigns,
        totals: totals,
        unresolved?: unresolved?,
        currency: currency,
        basis: if(unresolved?, do: "", else: "Functional ")
      )

    ~H"""
    <div class="p-6 space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Entry Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Date</dt>
            <dd class="flex items-center gap-2 font-medium text-base-content">
              <span>{Formatting.format_date(@entry.entry_date)}</span>
              <.closed_period_badge :if={closed_period?(@entry.entry_date, @books_closed_through)} />
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Status</dt>
            <dd class="mt-1"><.status_badge status={@entry.status} /></dd>
          </div>
          <div>
            <dt class="text-base-content/60">Entry Number</dt>
            <dd class="font-medium text-base-content">{RecordDisplay.number(@entry) || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Entry ID</dt>
            <dd class="truncate text-base-content" title={@entry.id}>{@entry.id}</dd>
          </div>
          <%= if @entry.posted_at do %>
            <div>
              <dt class="text-base-content/60">Posted</dt>
              <dd class="font-medium text-base-content">
                {Formatting.format_datetime(@entry.posted_at)}
              </dd>
            </div>
          <% end %>
          <div>
            <dt class="text-base-content/60">Created</dt>
            <dd class="font-medium text-base-content">
              {Formatting.format_datetime(@entry.inserted_at)}
            </dd>
          </div>
        </dl>
      </div>

      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Totals</h3>
        <div class="grid grid-cols-2 gap-4">
          <div>
            <p class="text-xs text-base-content/60 mb-1">{@basis}Debits</p>
            <p class="text-xl font-semibold text-base-content tabular-nums">
              {format_entry_amount(@totals.debit, @currency)}
            </p>
          </div>
          <div>
            <p class="text-xs text-base-content/60 mb-1">{@basis}Credits</p>
            <p class="text-xl font-semibold text-base-content tabular-nums">
              {format_entry_amount(@totals.credit, @currency)}
            </p>
          </div>
        </div>

        <div
          :if={not Decimal.eq?(@totals.debit, @totals.credit)}
          class="mt-4 bg-error/10 border border-error/30 rounded-lg p-4 flex items-center gap-3"
        >
          <.icon name="hero-exclamation-triangle" class="size-5 text-error" />
          <div>
            <p class="text-sm font-medium text-error">Entry is unbalanced</p>
            <p class="text-xs text-error/80">
              Difference: {format_entry_amount(Decimal.sub(@totals.debit, @totals.credit), @currency)}
            </p>
          </div>
        </div>
      </div>

      <%!-- Memo --%>
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <div class="flex items-center justify-between mb-2">
          <h3 class="text-sm font-medium text-base-content">Memo</h3>
          <%= if not @editing_memo and @entry.lineage_kind != :policy_run do %>
            <button phx-click="edit_memo" class="btn btn-ghost btn-xs gap-1">
              <.icon name="hero-pencil" class="size-3" />
              {if @entry.memo, do: "Edit", else: "Add"}
            </button>
          <% end %>
        </div>
        <%= if @editing_memo do %>
          <form phx-submit="update_memo" class="space-y-2">
            <input type="hidden" name="entry_id" value={@entry.id} />
            <textarea
              name="memo"
              rows="3"
              class="textarea textarea-bordered w-full text-sm"
              phx-mounted={Phoenix.LiveView.JS.focus()}
              id="memo-edit"
            >{@entry.memo}</textarea>
            <div class="flex justify-end gap-2">
              <button type="button" phx-click="cancel_edit_memo" class="btn btn-ghost btn-xs">
                Cancel
              </button>
              <button type="submit" class="btn btn-primary btn-xs">Save</button>
            </div>
          </form>
        <% else %>
          <p class="text-sm text-base-content bg-base-100 rounded-lg border border-neutral p-3">
            {@entry.memo || "-"}
          </p>
        <% end %>
      </div>

      <%!-- Lines --%>
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-3">Journal Lines</h3>
        <div class="overflow-hidden rounded-lg border border-neutral">
          <div class="overflow-x-auto">
            <table class="min-w-[720px] w-full">
            <thead class="bg-base-200">
              <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                <th class="px-4 py-2">#</th>
                <th class="px-4 py-2">Account</th>
                <th class="px-4 py-2 text-right">{@basis}Debit</th>
                <th class="px-4 py-2 text-right">{@basis}Credit</th>
                <th class="px-4 py-2">Memo</th>
              </tr>
            </thead>
            <tbody>
              <%= for line <- Enum.sort_by(@entry.lines || [], & &1.line_number) do %>
                <tr class="border-t border-neutral">
                  <td class="px-4 py-2 text-sm text-base-content/50">
                    {line.line_number}
                  </td>
                  <td class="px-4 py-2 text-sm text-base-content">
                    <%= if line.account do %>
                      <div>{line.account.name}</div>
                      <div class="text-xs text-base-content/50 capitalize">{line.account.type}</div>
                    <% else %>
                      <span class="font-mono">{line.account_code}</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-2 text-sm tabular-nums text-right">
                    <% debit = if @unresolved?, do: line.debit_amount, else: line.functional_debit_amount %>
                    <%= if debit && Decimal.gt?(debit, Decimal.new(0)) do %>
                      <span class="text-base-content">{format_entry_amount(debit, @currency)}</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-2 text-sm tabular-nums text-right">
                    <% credit = if @unresolved?, do: line.credit_amount, else: line.functional_credit_amount %>
                    <%= if credit && Decimal.gt?(credit, Decimal.new(0)) do %>
                      <span class="text-base-content">{format_entry_amount(credit, @currency)}</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-2 text-sm text-base-content/70 truncate max-w-[150px]">
                    {line.memo || "-"}
                  </td>
                </tr>
              <% end %>
            </tbody>
            </table>
          </div>
        </div>
      </div>

      <%!-- Posting Chain / Audit Trail --%>
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-3">Posting Chain</h3>
        <div class="space-y-2">
          <.link
            :if={@source_document}
            navigate={@source_document.path}
            class="flex items-center gap-3 p-3 bg-primary/5 rounded-lg border border-primary/30 hover:bg-primary/10"
          >
            <.icon name="hero-document-text" class="size-5 text-primary" />
            <div class="flex-1 min-w-0">
              <p class="text-xs text-base-content/60">Source document</p>
              <p class="text-sm font-medium text-primary">{@source_document.label}</p>
            </div>
            <.icon name="hero-arrow-right" class="size-4 text-primary/60" />
          </.link>

          <%!-- Policy Run (if applicable) --%>
          <%= if @entry.policy do %>
            <div class="flex items-start gap-3 p-3 bg-base-200/50 rounded-lg border border-neutral/50">
              <div class="flex items-center justify-center w-8 h-8 rounded-full bg-accent/20 text-accent flex-shrink-0">
                <.icon name="hero-cog-6-tooth" class="size-4" />
              </div>
              <div class="flex-1 min-w-0">
                <p class="text-sm font-medium text-base-content">Policy Run</p>
                <p class="text-xs text-base-content/60">
                  Status:
                  <span class={policy_run_status_class(@entry.policy.status)}>
                    {@entry.policy.status}
                  </span>
                  · Mode: {@entry.policy.posting_mode || "auto_post"}
                </p>
                <p class="text-xs text-base-content/50 font-mono mt-1">
                  {String.slice(@entry.policy.id, 0, 8)}...
                </p>
              </div>
            </div>
          <% end %>

          <%!-- Canonical Document Version --%>
          <%= if @entry.canonical_document_version do %>
            <div class="flex items-start gap-3 p-3 bg-base-200/50 rounded-lg border border-neutral/50">
              <div class="flex items-center justify-center w-8 h-8 rounded-full bg-info/20 text-info flex-shrink-0">
                <.icon name="hero-document-duplicate" class="size-4" />
              </div>
              <div class="flex-1 min-w-0">
                <p class="text-sm font-medium text-base-content">Canonical Version</p>
                <p class="text-xs text-base-content/60">
                  Type: {@entry.canonical_document_version.document_type} · Status:
                  <span class={
                    version_status_class(@entry.canonical_document_version.document_status)
                  }>
                    {@entry.canonical_document_version.document_status}
                  </span>
                </p>
                <p class="text-xs text-base-content/50 font-mono mt-1">
                  {String.slice(@entry.canonical_document_version.id, 0, 8)}...
                </p>
              </div>
            </div>
          <% end %>

          <%!-- No source chain info --%>
          <%= if !@entry.policy && !@entry.canonical_document_version && !@source_document do %>
            <div class="text-sm text-base-content/50 italic">
              No posting chain information available for this entry.
            </div>
          <% end %>
        </div>
      </div>

      <%!-- Reversal Info --%>
      <%= if @entry.reverses_entry_id do %>
        <div class="bg-warning/10 border border-warning/30 rounded-lg p-4">
          <p class="text-sm font-medium text-warning flex items-center gap-2">
            <.icon name="hero-arrow-uturn-left" class="size-4" /> This entry reverses another entry
          </p>
        </div>
      <% end %>

    </div>
    """
  end

  # ============================================================================
  # Helper Functions
  # ============================================================================

  # Journal entry form grid helpers — base 11 cols, +2 per dimension
  defp je_grid_class(false, false), do: "grid-cols-11"
  defp je_grid_class(true, false), do: "grid-cols-13"
  defp je_grid_class(false, true), do: "grid-cols-13"
  defp je_grid_class(true, true), do: "grid-cols-15"

  defp je_label_span(false, false), do: "col-span-7"
  defp je_label_span(true, false), do: "col-span-9"
  defp je_label_span(false, true), do: "col-span-9"
  defp je_label_span(true, true), do: "col-span-11"

  defp closed_period?(%Date{} = entry_date, %Date{} = closed_through),
    do: Date.compare(entry_date, closed_through) != :gt

  defp closed_period?(_entry_date, _closed_through), do: false

  defp closed_period_date_string?(date_string, %Date{} = closed_through)
       when is_binary(date_string) do
    case Date.from_iso8601(date_string) do
      {:ok, date} -> closed_period?(date, closed_through)
      _ -> false
    end
  end

  defp closed_period_date_string?(_date_string, _closed_through), do: false

  defp calculate_entry_totals(entry) do
    lines = entry.lines || []

    {debit_field, credit_field} =
      if CurrencyResolution.unresolved?(entry),
        do: {:debit_amount, :credit_amount},
        else: {:functional_debit_amount, :functional_credit_amount}

    debit =
      lines
      |> Enum.map(&Map.get(&1, debit_field))
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    credit =
      lines
      |> Enum.map(&Map.get(&1, credit_field))
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    %{debit: debit, credit: credit}
  end

  defp calculate_form_totals(form_lines) do
    Enum.reduce(form_lines, {Decimal.new("0"), Decimal.new("0")}, fn line, {debits, credits} ->
      debit = parse_decimal_for_display(line["debit_amount"])
      credit = parse_decimal_for_display(line["credit_amount"])
      {Decimal.add(debits, debit), Decimal.add(credits, credit)}
    end)
  end

  defp parse_decimal_for_display(nil), do: Decimal.new("0")
  defp parse_decimal_for_display(""), do: Decimal.new("0")

  defp parse_decimal_for_display(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> decimal
      _ -> Decimal.new("0")
    end
  end

  defp parse_decimal_for_display(value), do: Decimal.new(value)

  defp format_amount(%Decimal{} = amount) do
    amount
    |> Decimal.round(2)
    |> CldrNumber.to_string!(format: :standard, fractional_digits: 2)
  end

  defp format_amount(_), do: "0.00"

  defp format_entry_amount(amount, nil), do: ReportComponents.saved_amount(amount)
  defp format_entry_amount(amount, currency), do: format_currency(amount, currency)

  defp format_currency(amount, currency),
    do: Formatting.format_currency(amount, currency)

  defp panel_title(:new, _, _), do: "New Journal Entry"
  defp panel_title(:edit, _, _), do: "Edit Journal Entry"
  defp panel_title(:duplicate, _, _), do: "Duplicate Journal Entry"
  defp panel_title(_, _, _), do: "Journal Entry"

  defp panel_close_path(nil, params), do: ~p"/ledger?#{params}"
  defp panel_close_path(entry, params), do: ~p"/ledger/entries/#{entry.id}?#{params}"

  defp filter_account_options(accounts) do
    BackfillWeb.Helpers.AccountOptions.hierarchical_account_options(accounts)
    |> Enum.map(fn opt ->
      account = Enum.find(accounts, &(&1.id == opt.id))
      code = account && account.code

      display_name =
        case {code, opt.full_name} do
          {nil, name} -> name || ""
          {c, nil} -> c
          {c, name} -> "#{c} - #{name}"
        end

      %{
        id: opt.id,
        name: opt.name,
        depth: opt.depth,
        secondary: opt.secondary,
        full_name: display_name
      }
    end)
  end

  defp policy_run_status_class(:completed), do: "text-success font-medium"
  defp policy_run_status_class(:running), do: "text-info font-medium"
  defp policy_run_status_class(:pending), do: "text-warning font-medium"
  defp policy_run_status_class(:reversed), do: "text-base-content/60"
  defp policy_run_status_class(:superseded), do: "text-base-content/50"
  defp policy_run_status_class(:failed), do: "text-error font-medium"
  defp policy_run_status_class(:pending_reversal), do: "text-warning font-medium"
  defp policy_run_status_class(_), do: "text-base-content/70"

  defp version_status_class(:active), do: "text-success font-medium"
  defp version_status_class(:amended), do: "text-info font-medium"
  defp version_status_class(:voided), do: "text-error font-medium"
  defp version_status_class(:archived), do: "text-base-content/50"
  defp version_status_class(_), do: "text-base-content/70"

  # Public — used by SavedViews module and header_view
  def view_to_scope(:entries), do: :ledger_entries
  def view_to_scope(:trial_balance), do: :ledger_trial_balance
  def view_to_scope(_), do: :ledger_entries
end

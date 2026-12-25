# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterLive.Views do
  @moduledoc """
  HEEx view templates and component functions for AccountRegisterLive.
  """
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Money.Currency
  alias Backfill.Permissions
  alias BackfillWeb.AccountRegisterLive.Data
  alias BackfillWeb.AccountRegisterLive.ReconciliationComponent
  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.Layout
  alias BackfillWeb.Components.ListPage.SavedViews
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  # ============================================================================
  # Main Page View
  # ============================================================================

  def register_page(assigns) do
    assigns =
      assigns
      |> assign(:is_cash_account, Data.is_cash_account?(assigns.account))
      |> assign(
        :can_set_balance?,
        Permissions.permitted_in_tenant?(assigns.actor, assigns.tenant.id, "ledger:write")
      )

    ~H"""
    <div class="h-full flex flex-col bg-base-200 relative">
      <div id="assistant-page-context" phx-hook="AssistantContext" data-assistant-context data-type={if @selected_entry, do: "journal_entry", else: "account"} data-id={(@selected_entry && @selected_entry.id) || (@account && @account.id) || ""}></div>
      <%!-- Header --%>
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center gap-4">
          <div class="flex-1">
            <div class="flex items-center gap-3">
              <h1 class="text-xl font-semibold text-base-content">
                <%= if @account do %>
                  {@account.name}
                <% else %>
                  Account Register
                <% end %>
              </h1>
              <%= if @account do %>
                <span class="font-mono text-sm text-base-content/60">{@account.code}</span>
                <span class={["px-2 py-0.5 text-xs font-medium rounded", type_badge_class(@account.type)]}>
                  {String.capitalize(@account.type || "unknown")}
                </span>
                <%= if @account.slot do %>
                  <span class="px-2 py-0.5 text-xs font-medium rounded bg-info/20 text-info">
                    {String.replace(@account.slot, "_", " ")}
                  </span>
                <% end %>
              <% end %>
            </div>
            <%= if @register do %>
              <p class="text-sm text-base-content/60 mt-1">
                {@register.total_count} journal {if @register.total_count == 1, do: "line", else: "lines"}
                <%= if @show_balance do %>
                  • Opening: {Formatting.format_currency(@register.opening_balance, @tenant.functional_currency)}
                  • Closing: {Formatting.format_currency(@register.closing_balance, @tenant.functional_currency)}
                <% end %>
              </p>
            <% end %>
          </div>

          <%!-- Action buttons --%>
          <%= if @account do %>
            <div class="flex items-center gap-2">
              <%= if @is_cash_account do %>
                <div class="dropdown dropdown-end">
                  <label tabindex="0" class="btn btn-ghost btn-sm">
                    <.icon name="hero-check-badge" class="size-4" /> Reconciliation
                    <.icon name="hero-chevron-down" class="size-3" />
                  </label>
                  <ul tabindex="0" class="dropdown-content z-10 menu p-1 shadow-lg bg-base-100 rounded-lg border border-neutral w-52 mt-1">
                    <li>
                      <button phx-click="start_reconciliation" disabled={@reconciliation != nil} class="text-base-content">
                        <.icon name="hero-play" class="size-4" /> Reconcile account
                      </button>
                    </li>
                    <li>
                      <.link navigate={~p"/reports/reconciliation"} class="text-base-content">
                        <.icon name="hero-clock" class="size-4" /> Recon History
                      </.link>
                    </li>
                  </ul>
                </div>
              <% end %>
              <button
                phx-click="export_csv"
                class="btn btn-ghost btn-sm text-xs"
              >
                <.icon name="hero-arrow-down-tray" class="size-3.5" /> Export
              </button>
              <%= if @last_csv_export do %>
                <.link
                  href={@last_csv_export.download_url}
                  target="_blank"
                  class="btn btn-sm text-xs text-primary bg-primary/10 hover:bg-primary/20"
                >
                  <.icon name="hero-arrow-down-tray" class="size-3.5" /> Download
                </.link>
              <% end %>
              <SavedViews.saved_view_selector
                scope={:account_register}
                saved_views={@saved_views}
                selected_view_id={@selected_view_id}
                show_save_modal={@show_save_modal}
              />
              <button
                :if={@can_set_balance?}
                phx-click="open_set_balance_modal"
                class="btn btn-ghost btn-sm"
              >
                <.icon name="hero-calculator" class="size-4" />
                Set Balance
              </button>
              <%= if @is_cash_account do %>
                <div class="dropdown dropdown-end">
                  <label tabindex="0" class="btn btn-primary">
                    <.icon name="hero-plus" class="size-4" /> New
                    <.icon name="hero-chevron-down" class="size-3" />
                  </label>
                  <ul tabindex="0" class="dropdown-content z-10 menu p-1 shadow-lg bg-base-100 rounded-lg border border-neutral w-48 mt-1">
                    <li>
                      <.link navigate={~p"/ledger/entries/new?prefill_account=#{@account.id}"} class="text-base-content">
                        <.icon name="hero-document-plus" class="size-4" /> Journal Entry
                      </.link>
                    </li>
                    <li>
                      <.link navigate={~p"/expenses/new?payment_account_id=#{@account.id}"} class="text-base-content">
                        <.icon name="hero-minus-circle" class="size-4 text-error" /> Expense
                      </.link>
                    </li>
                    <li>
                      <.link navigate={~p"/sales-receipts/new?deposit_account_id=#{@account.id}"} class="text-base-content">
                        <.icon name="hero-plus-circle" class="size-4 text-success" /> Sales Receipt
                      </.link>
                    </li>
                    <li>
                      <.link navigate={~p"/deposits/new?deposit_to_account_id=#{@account.id}"} class="text-base-content">
                        <.icon name="hero-banknotes" class="size-4 text-success" /> Deposit
                      </.link>
                    </li>
                    <li>
                      <.link navigate={~p"/transfers/new?from_account_id=#{@account.id}"} class="text-base-content">
                        <.icon name="hero-arrows-right-left" class="size-4" /> Transfer
                      </.link>
                    </li>
                  </ul>
                </div>
              <% else %>
                <.link navigate={~p"/ledger/entries/new?prefill_account=#{@account.id}"} class="btn btn-primary">
                  <.icon name="hero-plus" class="size-4" /> New Entry
                </.link>
              <% end %>
            </div>
          <% end %>
        </div>
      </div>

      <%= if @account && (@register || @currency_notice) do %>
        <%= if @books_closed_through do %>
          <div class="px-6 py-2 border-b border-warning/30 bg-warning/10 text-sm text-warning flex items-center gap-2">
            <.icon name="hero-lock-closed" class="size-4" />
            <span>Books closed through {format_date(@books_closed_through)}</span>
          </div>
        <% end %>

        <%!-- Filters --%>
        <div class="px-6 py-3 bg-base-100 border-b border-neutral flex items-end gap-4">
          <.live_component
            module={DateRangePicker}
            id="date-range-picker"
            from_key={:start_date}
            to_key={:end_date}
            from_value={if @start_date == ~D[2000-01-01], do: nil, else: @start_date}
            to_value={@end_date}
            label="Date Range"
            filter_event="date_range_changed"
          />
          <form phx-change="filter_status">
            <.styled_select
              name="status"
              label="Status"
              phx-change="filter_status"
              value={@status_filter}
              options={[
                {"All Statuses", ""},
                {"Posted", "posted"},
                {"Draft", "draft"},
                {"Reversed", "reversed"}
              ]}
            />
          </form>
          <div :if={@register} class="text-sm text-base-content/60 pb-2">
            Page {@register.page} of {@register.total_pages}
          </div>
        </div>

        <div :if={@currency_notice} class="p-6">
          <ReportComponents.currency_notice notice={@currency_notice} subject="This register" />
        </div>

        <%!-- Transactions Table --%>
        <div :if={@register} class="flex-1 overflow-auto">
          <section
            :if={@reconciliation && (@carried_page.entries != [] or @carried_page.number > 1)}
            id="earlier-outstanding"
            aria-labelledby="earlier-outstanding-heading"
            class="border-b border-neutral bg-base-100 px-6 py-4"
          >
            <h2 id="earlier-outstanding-heading" class="font-semibold">Earlier outstanding items</h2>
            <ul class="mt-2 divide-y divide-neutral">
              <li :for={entry <- @carried_page.entries}>
                <label class="flex items-center gap-4 py-2 text-sm">
                  <input
                    type="checkbox"
                    checked={entry.entry_id in @cleared_ids}
                    phx-click="toggle_cleared"
                    phx-value-id={entry.entry_id}
                    class="checkbox checkbox-sm checkbox-success"
                  />
                  <span>{format_date(entry.entry_date)}</span>
                  <span>{entry.line_memo || entry.entry_memo || Formatting.truncate_id(entry.entry_id)}</span>
                  <span class="ml-auto font-mono">{Formatting.format_currency(entry.amount, @tenant.functional_currency)}</span>
                </label>
              </li>
            </ul>
            <nav :if={@carried_page.number > 1 or @carried_page.more?} aria-label="Earlier outstanding pages" class="mt-3 flex items-center gap-3">
              <button type="button" class="btn btn-sm" phx-click="carried_page" phx-value-direction="previous" disabled={@carried_page.number == 1}>Previous</button>
              <span class="text-sm">Page {@carried_page.number}</span>
              <button type="button" class="btn btn-sm" phx-click="carried_page" phx-value-direction="next" disabled={not @carried_page.more?}>Next</button>
            </nav>
          </section>
          <%= if length(@register.transactions) == 0 do %>
            <div class="flex flex-col items-center justify-center h-64 text-base-content/50">
              <.icon name="hero-document-text" class="size-12 mb-3 opacity-50" />
              <p class="text-sm">No journal lines in this date range</p>
            </div>
          <% else %>
            <table class="w-full">
              <thead class="sticky top-0 bg-base-200 z-10">
                <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                  <%= if @reconciliation do %>
                    <th class="px-3 py-3 w-10"></th>
                  <% end %>
                  <th
                    class="px-6 py-3 cursor-pointer select-none hover:text-base-content transition-colors"
                    phx-click="toggle_date_sort"
                  >
                    <span class="inline-flex items-center gap-1">
                      Date
                      <%= if @sort_order == :asc do %>
                        <.icon name="hero-chevron-up" class="size-3" />
                      <% else %>
                        <.icon name="hero-chevron-down" class="size-3" />
                      <% end %>
                    </span>
                  </th>
                  <th class="px-6 py-3">Entry #</th>
                  <th class="px-6 py-3">Memo</th>
                  <th class="px-6 py-3">Status</th>
                  <th class="px-6 py-3 text-right">Debit</th>
                  <th class="px-6 py-3 text-right">Credit</th>
                  <%= if @show_balance do %>
                    <th class="px-6 py-3 text-right">Balance</th>
                  <% end %>
                </tr>
              </thead>
              <tbody class="bg-base-100">
                <%!-- Top Balance Row (only for balance sheet accounts, first page only) --%>
                <%= if @show_balance and @register.page == 1 do %>
                  <tr class="border-b border-neutral bg-base-200/50">
                    <td class="px-6 py-3 text-sm text-base-content/70" colspan={if @reconciliation, do: 7, else: 6}>
                      <%= if @sort_order == :desc do %>
                        Closing Balance as of {format_date(@end_date)}
                      <% else %>
                        Opening Balance as of {format_date(Date.add(@start_date, -1))}
                      <% end %>
                    </td>
                    <td class={"px-6 py-3 text-sm text-base-content text-right #{if @sort_order == :desc, do: "font-bold", else: "font-medium"}"}>
                      {Formatting.format_currency(if(@sort_order == :desc, do: @register.closing_balance, else: @register.opening_balance), @tenant.functional_currency)}
                    </td>
                  </tr>
                <% end %>

                <%!-- Transaction Rows --%>
                <%= for group <- @grouped_transactions do %>
                  <%= case group do %>
                    <% {:active, txn} -> %>
                      <.active_row
                        txn={txn}
                        show_balance={@show_balance}
                        reconciliation={@reconciliation}
                        cleared_ids={@cleared_ids}
                        eligible_ids={@eligible_ids}
                        carried_page_ids={@carried_page.ids}
                        previously_reconciled_ids={@previously_reconciled_ids}
                        books_closed_through={@books_closed_through}
                        functional_currency={@tenant.functional_currency}
                      />
                    <% {:reversed_group, txn, reversal} -> %>
                      <.reversed_row
                        txn={txn}
                        reversal={reversal}
                        previously_reconciled_ids={@previously_reconciled_ids}
                        show_balance={@show_balance}
                        reconciliation={@reconciliation}
                        books_closed_through={@books_closed_through}
                        functional_currency={@tenant.functional_currency}
                      />
                  <% end %>
                <% end %>

                <%!-- Bottom Balance Row (only for balance sheet accounts, last page only) --%>
                <%= if @show_balance and @register.page == @register.total_pages do %>
                  <tr class="border-b border-neutral bg-base-200/50">
                    <td class="px-6 py-3 text-sm text-base-content/70" colspan={if @reconciliation, do: 7, else: 6}>
                      <%= if @sort_order == :desc do %>
                        Opening Balance as of {format_date(Date.add(@start_date, -1))}
                      <% else %>
                        Closing Balance as of {format_date(@end_date)}
                      <% end %>
                    </td>
                    <td class={"px-6 py-3 text-sm text-base-content text-right #{if @sort_order == :desc, do: "font-medium", else: "font-bold"}"}>
                      {Formatting.format_currency(if(@sort_order == :desc, do: @register.opening_balance, else: @register.closing_balance), @tenant.functional_currency)}
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          <% end %>
        </div>

        <%!-- Pagination --%>
        <%= if @register && @register.total_pages > 1 do %>
          <Layout.pagination
            page={@register.page}
            total_pages={@register.total_pages}
            per_page={@register.page_size}
            total_count={@register.total_count}
            record_name="journal lines"
          />
        <% end %>
      <% else %>
        <div class="flex flex-col items-center justify-center h-64 text-base-content/50">
          <.icon name="hero-exclamation-circle" class="size-12 mb-3 opacity-50" />
          <p class="text-sm">Account not found</p>
          <.link navigate={~p"/ledger/accounts"} class="mt-4 text-sm text-primary hover:underline">
            Back to Chart of Accounts
          </.link>
        </div>
      <% end %>

      <%!-- Reconciliation Component --%>
      <%= if @is_cash_account && @account do %>
        <.live_component
          module={ReconciliationComponent}
          id="register-reconciliation"
          tenant={@tenant}
          actor={@actor}
          user_token={@user_token}
          impersonation_token={@impersonation_token}
          account={@account}
          register={@register}
          reconciliation={@reconciliation}
          progress={@reconciliation_progress}
        />
      <% end %>

      <%!-- Journal Entry Detail Pane --%>
      <%= if @selected_entry do %>
        <DetailPane.detail_pane
          id="register-entry-detail"
          title={"Journal Entry • #{RecordDisplay.label(@selected_entry)}"}
          breadcrumbs={[]}
          on_close="close_detail"
        >
          <.entry_detail_content
            entry={@selected_entry}
            books_closed_through={@books_closed_through}
            functional_currency={@tenant.functional_currency}
          />
        </DetailPane.detail_pane>
      <% end %>

      <%!-- View Report Link (shown after completion) --%>
      <%= if @last_completed_reconciliation_id do %>
        <div class="fixed bottom-16 right-6 z-30">
          <.link
            navigate={~p"/reports/reconciliation/#{@last_completed_reconciliation_id}"}
            class="btn btn-primary btn-sm shadow-lg"
          >
            <.icon name="hero-document-text" class="size-4 mr-1" /> View Reconciliation Report
          </.link>
        </div>
      <% end %>

      <%!-- Set Balance Modal --%>
      <%= if @show_set_balance_modal and @can_set_balance? do %>
        <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/50">
          <div class="bg-base-100 rounded-lg shadow-xl w-full max-w-md mx-4" phx-click-away="close_set_balance_modal">
            <div class="px-6 py-4 border-b border-neutral">
              <h3 class="text-lg font-semibold">Set Account Balance</h3>
              <p class="text-sm text-base-content/60 mt-1">
                Enter the actual balance. An adjusting entry will be created.
              </p>
            </div>
            <.form for={%{}} phx-submit="save_set_balance" class="p-6 space-y-4">
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  As of Date <span class="text-error">*</span>
                </label>
                <input
                  type="date"
                  name="as_of_date"
                  aria-label="Register balance as-of date"
                  value={@set_balance_form["as_of_date"]}
                  required
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  phx-change="update_set_balance_form"
                />
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Current Book Balance as of {format_date_label(@set_balance_form["as_of_date"])}
                </label>
                <div class="text-lg font-mono font-semibold">
                  {Formatting.format_currency(@set_balance_current, @tenant.functional_currency)}
                </div>
              </div>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Actual Balance <span class="text-error">*</span>
                </label>
                <input
                  type="number"
                  name="balance"
                  value={@set_balance_form["balance"]}
                  step={Currency.minor_units_to_major!(1, @tenant.functional_currency)}
                  required
                  placeholder="0.00"
                  class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  phx-change="update_set_balance_form"
                />
              </div>
              <%= if @set_balance_form["balance"] != "" do %>
                <div class="p-3 bg-base-200 rounded-lg">
                  <div class="text-sm text-base-content/70">Adjustment amount:</div>
                  <div class="text-lg font-mono font-semibold">
                    {format_adjustment_amount(@set_balance_current, @set_balance_form["balance"], @tenant.functional_currency)}
                  </div>
                </div>
              <% end %>
              <%= if date_string_closed?(@set_balance_form["as_of_date"], @books_closed_through) do %>
                <div class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-sm text-warning">
                  <div class="flex items-center gap-2 font-medium">
                    <.icon name="hero-lock-closed" class="size-4" />
                    Closed period
                  </div>
                  <%= if (@tenant.closing_date_enforcement || :password) == :password do %>
                    <label class="mt-3 block text-sm font-medium text-base-content/70">
                      Closing-Date Password
                    </label>
                    <input
                      type="password"
                      name="period_unlock_password"
                      autocomplete="off"
                      class="mt-1 w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:ring-2 focus:ring-primary"
                    />
                  <% else %>
                    <p class="mt-2 text-warning">Hard block mode rejects locked-period adjustments.</p>
                  <% end %>
                </div>
              <% end %>
              <div class="flex justify-end gap-3 pt-4">
                <button
                  type="button"
                  phx-click="close_set_balance_modal"
                  class="px-4 py-2 text-sm font-medium rounded-lg bg-base-300 hover:bg-base-200"
                >
                  Cancel
                </button>
                <button
                  type="submit"
                  phx-disable-with="Saving..."
                  class="px-4 py-2 text-sm font-medium rounded-lg bg-primary text-primary-content hover:bg-primary/90 disabled:opacity-50"
                >
                  Set Balance
                </button>
              </div>
            </.form>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Row Components
  # ============================================================================

  attr(:txn, :map, required: true)
  attr(:show_balance, :boolean, required: true)
  attr(:reconciliation, :any, default: nil)
  attr(:cleared_ids, :any, required: true)
  attr(:eligible_ids, :any, required: true)
  attr(:carried_page_ids, :any, required: true)
  attr(:previously_reconciled_ids, :any, required: true)
  attr(:books_closed_through, :any, default: nil)
  attr(:functional_currency, :string, required: true)

  def active_row(assigns) do
    is_cleared =
      assigns.reconciliation && MapSet.member?(assigns.cleared_ids, assigns.txn.entry_id)

    assigns = assign(assigns, :is_cleared, is_cleared)

    ~H"""
    <tr
      phx-click="select_entry"
      phx-value-entry-id={@txn.entry_id}
      class={[
        "border-b border-neutral hover:bg-base-200/50 cursor-pointer transition-colors",
        @is_cleared && "bg-success/5"
      ]}
    >
      <%= if @reconciliation do %>
        <td class="px-3 py-3 text-center" phx-click-stop>
          <input
            :if={@txn.entry_id not in @carried_page_ids}
            type="checkbox"
            checked={@is_cleared}
            disabled={not @is_cleared and @txn.entry_id not in @eligible_ids}
            phx-click="toggle_cleared"
            phx-value-id={@txn.entry_id}
            class="checkbox checkbox-sm checkbox-success"
          />
          <span :if={@txn.entry_id in @carried_page_ids} class="text-base-content/60" title="Select in Earlier outstanding items">—</span>
        </td>
      <% end %>
      <td class="px-6 py-3 text-sm text-base-content">
        <div class="flex items-center gap-2">
          <span>{format_date(@txn.entry_date)}</span>
          <.closed_period_badge :if={closed_period?(@txn.entry_date, @books_closed_through)} />
        </div>
      </td>
      <td class="px-6 py-3 text-sm font-mono text-base-content/70">
        {RecordDisplay.number(@txn) || "-"}
      </td>
      <td class="px-6 py-3 text-sm text-base-content max-w-md truncate">
        {@txn.line_memo || @txn.entry_memo || "-"}
      </td>
      <td class="px-6 py-3">
        <div class="flex items-center gap-1.5">
          <span class={["px-2 py-0.5 text-xs font-medium rounded", status_badge_class(@txn.entry_status)]}>
            {@txn.entry_status}
          </span>
          <.reconciled_badge :if={@txn.entry_id in @previously_reconciled_ids} />
        </div>
      </td>
      <td class="px-6 py-3 text-sm text-base-content text-right font-mono">
        <%= if @txn.debit_amount do %>
          {Formatting.format_currency(@txn.debit_amount, @functional_currency)}
        <% end %>
      </td>
      <td class="px-6 py-3 text-sm text-base-content text-right font-mono">
        <%= if @txn.credit_amount do %>
          {Formatting.format_currency(@txn.credit_amount, @functional_currency)}
        <% end %>
      </td>
      <%= if @show_balance do %>
        <td class="px-6 py-3 text-sm font-medium text-base-content text-right font-mono">
          {Formatting.format_currency(@txn.running_balance, @functional_currency)}
        </td>
      <% end %>
    </tr>
    """
  end

  attr(:txn, :map, required: true)
  attr(:reversal, :map, default: nil)
  attr(:previously_reconciled_ids, :any, required: true)
  attr(:show_balance, :boolean, required: true)
  attr(:reconciliation, :any, default: nil)
  attr(:books_closed_through, :any, default: nil)
  attr(:functional_currency, :string, required: true)

  def reversed_row(assigns) do
    base_cols = if assigns.show_balance, do: 7, else: 6
    col_count = if assigns.reconciliation, do: base_cols + 1, else: base_cols
    detail_id = "rev-detail-#{assigns.txn.entry_id}"
    assigns = assign(assigns, col_count: col_count, detail_id: detail_id)

    ~H"""
    <tr
      class="border-b border-neutral opacity-40 hover:opacity-60 cursor-pointer transition-opacity"
      phx-click={Phoenix.LiveView.JS.toggle(to: "##{@detail_id}")}
    >
      <%= if @reconciliation do %>
        <td class="px-3 py-2"></td>
      <% end %>
      <td class="px-6 py-2 text-sm text-base-content/70">
        <div class="flex items-center gap-2">
          <span>{format_date(@txn.entry_date)}</span>
          <.closed_period_badge :if={closed_period?(@txn.entry_date, @books_closed_through)} />
        </div>
      </td>
      <td class="px-6 py-2 text-sm font-mono text-base-content/50">
        {RecordDisplay.number(@txn) || "-"}
      </td>
      <td class="px-6 py-2 text-sm text-base-content/50 max-w-md truncate">
        <span class="line-through">{@txn.line_memo || @txn.entry_memo || "-"}</span>
        <%= if @reversal do %>
          <span class="ml-2 text-xs text-base-content/40">
            &#8627; Reversed
          </span>
        <% end %>
      </td>
      <td class="px-6 py-2">
        <span class="px-2 py-0.5 text-xs font-medium rounded bg-base-300 text-base-content/50 line-through">
          {@txn.entry_status}
        </span>
        <.reconciled_badge :if={@txn.entry_id in @previously_reconciled_ids} />
      </td>
      <td class="px-6 py-2 text-sm text-base-content/50 text-right font-mono line-through">
        <%= if @txn.debit_amount do %>
          {Formatting.format_currency(@txn.debit_amount, @functional_currency)}
        <% end %>
      </td>
      <td class="px-6 py-2 text-sm text-base-content/50 text-right font-mono line-through">
        <%= if @txn.credit_amount do %>
          {Formatting.format_currency(@txn.credit_amount, @functional_currency)}
        <% end %>
      </td>
      <%= if @show_balance do %>
        <td class="px-6 py-2"></td>
      <% end %>
    </tr>
    <%!-- Expandable detail: original + reversal --%>
    <tr id={@detail_id} class="hidden border-b border-neutral bg-base-200/30">
      <td colspan={@col_count} class="px-6 py-3">
        <div class="text-xs text-base-content/50 space-y-1.5 ml-4">
          <div class="flex items-center gap-4">
            <span class="font-medium text-base-content/60">Original:</span>
            <span class="font-mono">{entry_label(@txn)}</span>
            <span>
              DR {if @txn.debit_amount, do: Formatting.format_currency(@txn.debit_amount, @functional_currency), else: "—"}
              / CR {if @txn.credit_amount, do: Formatting.format_currency(@txn.credit_amount, @functional_currency), else: "—"}
            </span>
            <button
              phx-click="select_entry"
              phx-value-entry-id={@txn.entry_id}
              class="text-primary hover:text-primary/80"
            >
              View JE
            </button>
          </div>
          <%= if @reversal do %>
            <div class="flex items-center gap-4">
              <span class="font-medium text-base-content/60">Reversal:</span>
              <span class="font-mono">{entry_label(@reversal)}</span>
              <.reconciled_badge :if={@reversal.entry_id in @previously_reconciled_ids} />
              <span>
                DR {if @reversal.debit_amount, do: Formatting.format_currency(@reversal.debit_amount, @functional_currency), else: "—"}
                / CR {if @reversal.credit_amount, do: Formatting.format_currency(@reversal.credit_amount, @functional_currency), else: "—"}
              </span>
              <button
                phx-click="select_entry"
                phx-value-entry-id={@reversal.entry_id}
                class="text-primary hover:text-primary/80"
              >
                View JE
              </button>
            </div>
          <% end %>
        </div>
      </td>
    </tr>
    """
  end

  defp reconciled_badge(assigns) do
    ~H"""
    <span class="px-1.5 py-0.5 text-xs font-medium rounded bg-success/15 text-success" title="Reconciled">
      R
    </span>
    """
  end

  defp entry_label(txn), do: RecordDisplay.label(Map.put(txn, :id, txn.entry_id))

  # ============================================================================
  # Journal Entry Detail
  # ============================================================================

  attr(:entry, :map, required: true)
  attr(:books_closed_through, :any, default: nil)
  attr(:functional_currency, :string, required: true)

  def entry_detail_content(assigns) do
    totals = calculate_entry_totals(assigns.entry)
    assigns = assign(assigns, :totals, totals)

    ~H"""
    <div class="p-6 space-y-6">
      <%!-- Status and Date --%>
      <div class="flex items-center gap-3">
        <.je_status_badge status={@entry.status} />
        <span class="text-sm font-mono text-base-content/60">
          {Formatting.format_date(@entry.entry_date)}
        </span>
        <.closed_period_badge :if={closed_period?(@entry.entry_date, @books_closed_through)} />
      </div>

      <%!-- Summary --%>
      <div class="grid grid-cols-2 gap-4">
        <div class="bg-base-200 rounded-lg p-4">
          <p class="text-xs text-base-content/60 mb-1">Functional Debits</p>
          <p class="text-xl font-semibold text-base-content font-mono">
            {format_je_amount(@totals.debit, @functional_currency)}
          </p>
        </div>
        <div class="bg-base-200 rounded-lg p-4">
          <p class="text-xs text-base-content/60 mb-1">Functional Credits</p>
          <p class="text-xl font-semibold text-base-content font-mono">
            {format_je_amount(@totals.credit, @functional_currency)}
          </p>
        </div>
      </div>

      <%!-- Balance Check --%>
      <%= if not Decimal.eq?(@totals.debit, @totals.credit) do %>
        <div class="bg-error/10 border border-error/30 rounded-lg p-4 flex items-center gap-3">
          <.icon name="hero-exclamation-triangle" class="size-5 text-error" />
          <div>
            <p class="text-sm font-medium text-error">Entry is unbalanced</p>
            <p class="text-xs text-error/80">
              Difference: {format_je_amount(Decimal.sub(@totals.debit, @totals.credit), @functional_currency)}
            </p>
          </div>
        </div>
      <% end %>

      <%!-- Memo --%>
      <%= if @entry.memo do %>
        <div>
          <h3 class="text-sm font-medium text-base-content/60 mb-2">Memo</h3>
          <p class="text-sm text-base-content bg-base-200 rounded-lg p-3">
            {@entry.memo}
          </p>
        </div>
      <% end %>

      <%!-- Lines --%>
      <div>
        <h3 class="text-sm font-medium text-base-content/60 mb-3">Journal Lines</h3>
        <div class="overflow-hidden rounded-lg border border-neutral">
          <div class="overflow-x-auto">
            <table class="min-w-[720px] w-full">
            <thead class="bg-base-200">
              <tr class="text-left text-xs font-medium text-base-content/60 uppercase">
                <th class="px-4 py-2">#</th>
                <th class="px-4 py-2">Account</th>
                <th class="px-4 py-2 text-right">Functional Debit</th>
                <th class="px-4 py-2 text-right">Functional Credit</th>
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
                      <span class="font-mono text-base-content/50">-</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-2 text-sm font-mono text-right">
                    <%= if line.functional_debit_amount && Decimal.gt?(line.functional_debit_amount, Decimal.new(0)) do %>
                      <span class="text-base-content">{format_je_amount(line.functional_debit_amount, @functional_currency)}</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-2 text-sm font-mono text-right">
                    <%= if line.functional_credit_amount && Decimal.gt?(line.functional_credit_amount, Decimal.new(0)) do %>
                      <span class="text-base-content">{format_je_amount(line.functional_credit_amount, @functional_currency)}</span>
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

      <%!-- Reversal Info --%>
      <%= if @entry.reverses_entry_id do %>
        <div class="bg-warning/10 border border-warning/30 rounded-lg p-4">
          <p class="text-sm font-medium text-warning flex items-center gap-2">
            <.icon name="hero-arrow-uturn-left" class="size-4" /> This entry reverses another entry
          </p>
        </div>
      <% end %>

      <%!-- Metadata --%>
      <div>
        <h3 class="text-sm font-medium text-base-content/60 mb-2">Metadata</h3>
        <dl class="grid grid-cols-2 gap-2 text-sm">
          <dt class="text-base-content/50">Created</dt>
          <dd class="text-base-content font-mono text-xs">
            {Formatting.format_datetime(@entry.inserted_at)}
          </dd>
          <%= if @entry.posted_at do %>
            <dt class="text-base-content/50">Posted</dt>
            <dd class="text-base-content font-mono text-xs">
              {Formatting.format_datetime(@entry.posted_at)}
            </dd>
          <% end %>
          <dt class="text-base-content/50">Entry ID</dt>
          <dd class="text-base-content font-mono text-xs">{@entry.id}</dd>
        </dl>
      </div>

      <%!-- Link to full ledger view --%>
      <div class="pt-2 border-t border-neutral">
        <.link
          navigate={~p"/ledger/entries/#{@entry.id}"}
          class="text-sm text-primary hover:text-primary/80 flex items-center gap-1"
        >
          <.icon name="hero-arrow-top-right-on-square" class="size-4" />
          Open in Ledger
        </.link>
      </div>
    </div>
    """
  end

  defp je_status_badge(assigns) do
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
  # Private Display Helpers
  # ============================================================================

  defp format_date(%Date{} = date), do: Calendar.strftime(date, "%b %d, %Y")
  defp format_date(_), do: "-"

  defp closed_period?(%Date{} = entry_date, %Date{} = closed_through),
    do: Date.compare(entry_date, closed_through) != :gt

  defp closed_period?(_entry_date, _closed_through), do: false

  defp date_string_closed?(date_string, %Date{} = closed_through) when is_binary(date_string) do
    case Date.from_iso8601(date_string) do
      {:ok, date} -> closed_period?(date, closed_through)
      _ -> false
    end
  end

  defp date_string_closed?(_date_string, _closed_through), do: false

  defp type_badge_class(type) do
    case type do
      "asset" -> "bg-info/20 text-info"
      "liability" -> "bg-warning/20 text-warning"
      "equity" -> "bg-secondary/20 text-secondary"
      "revenue" -> "bg-success/20 text-success"
      "expense" -> "bg-error/20 text-error"
      _ -> "bg-base-300 text-base-content/70"
    end
  end

  defp status_badge_class(status) do
    case status do
      :posted -> "bg-success/20 text-success"
      :draft -> "bg-warning/20 text-warning"
      :reversed -> "bg-base-300 text-base-content/50 line-through"
      :pending_reversal -> "bg-error/20 text-error"
      _ -> "bg-base-300 text-base-content/70"
    end
  end

  defp calculate_entry_totals(entry) do
    lines = entry.lines || []

    debit =
      lines
      |> Enum.map(& &1.functional_debit_amount)
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    credit =
      lines
      |> Enum.map(& &1.functional_credit_amount)
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    %{debit: debit, credit: credit}
  end

  defp format_je_amount(%Decimal{} = amount, currency),
    do: Formatting.format_currency(amount, currency)

  defp format_je_amount(_amount, _currency), do: "Unavailable"

  defp format_date_label(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> Calendar.strftime(date, "%b %d, %Y")
      _ -> date_str
    end
  end

  defp format_adjustment_amount(nil, _value, _currency), do: "—"

  defp format_adjustment_amount(current, value, currency) do
    with {:ok, target} <- BalanceAdjustment.cast_target_balance(value, currency),
         {:ok, diff} <- BalanceAdjustment.target_delta(target, current) do
      amount = Formatting.format_currency(diff, currency, show_sign: true)
      if Decimal.equal?(diff, 0), do: amount <> " (no change)", else: amount
    else
      {:error, _reason} -> "—"
    end
  end
end

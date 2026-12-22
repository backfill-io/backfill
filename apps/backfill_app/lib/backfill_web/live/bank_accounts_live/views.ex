# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.Views do
  @moduledoc """
  HEEx view templates for BankAccountsLive.

  Contains the top-level page layouts:
  - `accounts_index_view/1` — bank accounts list page
  - `account_transactions_view/1` — transaction list with detail pane
  """
  use BackfillWeb, :html

  alias BackfillWeb.BankAccountsLive.BulkOperations
  alias BackfillWeb.BankAccountsLive.Components
  alias BackfillWeb.Components.ListPage.BulkActionBar
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout

  import BackfillWeb.Helpers.BankAccounts,
    only: [account_type_bg: 1, account_type_icon: 1, transaction_display_name: 2]

  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2, format_date: 1]

  def accounts_index_view(assigns) do
    ~H"""
    <div class="max-w-7xl mx-auto py-8 px-4">
      <div class="flex items-center justify-between mb-6">
        <div>
          <h1 class="text-xl font-semibold text-base-content">Bank Accounts</h1>
          <p class="text-sm text-base-content/60 mt-1">
            Manage connected bank accounts and track cash flow
          </p>
        </div>
        <div class="flex items-center gap-2">
          <button
            type="button"
            phx-click={JS.dispatch("phx:trigger-upload", detail: %{document_type_hint: "bank_statement"})}
            class="btn btn-ghost"
          >
            <.icon name="hero-document-magnifying-glass" class="size-4 mr-1" /> Scan Statement
          </button>
          <.link navigate={~p"/banking/rules"} class="btn btn-ghost">
            <.icon name="hero-funnel" class="size-4 mr-1" /> Categorization Rules
          </.link>
          <.link
            :if={@is_admin}
            navigate={~p"/ledger/accounts/new?default_sub_type=bank"}
            class="btn btn-ghost"
          >
            <.icon name="hero-plus" class="size-4 mr-1" /> Add Manually
          </.link>
          <button
            :if={@is_admin}
            type="button"
            phx-click="start_linking"
            disabled={@linking}
            class="btn btn-primary"
            id="link-account-btn"
          >
            <%= if @linking do %>
              <span class="loading loading-spinner loading-xs"></span>
            <% else %>
              <.icon name="hero-link" class="size-4 mr-1" />
            <% end %>
            Link Bank
          </button>
        </div>
      </div>

      <%= if @bank_accounts == [] do %>
        <Components.no_account_selected linking={@linking} is_admin={@is_admin} />
      <% else %>
        <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
          <table class="w-full">
            <thead class="bg-base-200/50 text-sm text-base-content/70">
              <tr>
                <th class="px-4 py-3 text-left font-medium">Account</th>
                <th class="px-4 py-3 text-left font-medium">Type</th>
                <th class="px-4 py-3 text-right font-medium">Balance</th>
                <th class="px-4 py-3 text-center font-medium">Status</th>
                <th class="px-4 py-3 text-right font-medium"></th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral">
              <%!-- Linked Bank Accounts --%>
              <%= for account <- @bank_accounts do %>
                <tr
                  class="hover:bg-base-200/30 cursor-pointer"
                  phx-click="select_bank_account"
                  phx-value-id={account.id}
                >
                  <td class="px-4 py-3">
                    <div class="flex items-center gap-3">
                      <div class={[
                        "size-8 rounded flex items-center justify-center shrink-0",
                        account_type_bg(account.account_type)
                      ]}>
                        <.icon name={account_type_icon(account.account_type)} class="size-4" />
                      </div>
                      <div>
                        <div class="font-medium text-base-content">
                          {account.name || account.institution_name}
                        </div>
                        <%= if account.mask do %>
                          <div class="text-xs text-base-content/50">...{account.mask}</div>
                        <% end %>
                      </div>
                    </div>
                  </td>
                  <td class="px-4 py-3">
                    <span class="text-sm">{format_account_type(account.account_type)}</span>
                    <%= if account.status == :active do %>
                      <span class="ml-2 badge badge-xs badge-success">Linked</span>
                    <% else %>
                      <span class="ml-2 badge badge-xs badge-ghost">Disconnected</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-3 text-right font-mono text-sm">
                    <%= if account.current_balance do %>
                      {format_currency(account.current_balance, account.currency)}
                    <% else %>
                      <span class="text-base-content/40">—</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-3 text-center">
                    <span class={[
                      "px-2 py-1 rounded text-xs font-medium",
                      account.status == :active && "bg-success/20 text-success",
                      account.status != :active && "bg-base-300 text-base-content/50"
                    ]}>
                      {if account.status == :active, do: "Active", else: "Inactive"}
                    </span>
                  </td>
                  <td class="px-4 py-3 text-right">
                    <div class="flex items-center justify-end gap-1">
                      <%= if account.gl_account_id do %>
                        <.link navigate={~p"/ledger/accounts/#{account.gl_account_id}?from=banking"} class="btn btn-ghost btn-sm" title="View Register">
                          <.icon name="hero-book-open" class="size-4" />
                        </.link>
                      <% end %>
                      <.link navigate={~p"/banking/#{account.id}/edit"} class="btn btn-ghost btn-sm" title="Settings">
                        <.icon name="hero-cog-6-tooth" class="size-4" />
                      </.link>
                      <.link navigate={~p"/banking/#{account.id}"} class="btn btn-ghost btn-sm" title="View Transactions">
                        <.icon name="hero-arrow-right" class="size-4" />
                      </.link>
                    </div>
                  </td>
                </tr>
              <% end %>

              <%!-- GL Accounts (bank/credit_card sub_types) --%>
              <%= for gl_account <- @unlinked_gl_accounts do %>
                <% account_kind = gl_account.sub_type || gl_account.slot %>
                <tr
                  class="hover:bg-base-200/30 cursor-pointer"
                  phx-click="select_gl_account"
                  phx-value-id={gl_account.id}
                >
                  <td class="px-4 py-3">
                    <div class="flex items-center gap-3">
                      <div class={[
                        "size-8 rounded flex items-center justify-center shrink-0",
                        gl_account_type_bg(account_kind)
                      ]}>
                        <.icon name={gl_account_type_icon(account_kind)} class="size-4" />
                      </div>
                      <div>
                        <div class="font-medium text-base-content">
                          {gl_account.name}
                        </div>
                        <div class="text-xs text-base-content/50">{gl_account.code || "No code"}</div>
                      </div>
                    </div>
                  </td>
                  <td class="px-4 py-3">
                    <span class="text-sm">{format_sub_type(account_kind)}</span>
                  </td>
                  <td class="px-4 py-3 text-right font-mono text-sm">
                    <span class="text-base-content/40">—</span>
                  </td>
                  <td class="px-4 py-3 text-center">
                    <span class="px-2 py-1 rounded text-xs font-medium bg-success/20 text-success">
                      Active
                    </span>
                  </td>
                  <td class="px-4 py-3 text-right">
                    <div class="flex items-center justify-end gap-1">
                      <.link navigate={~p"/ledger/accounts/#{gl_account.id}/edit"} class="btn btn-ghost btn-sm" title="Settings">
                        <.icon name="hero-cog-6-tooth" class="size-4" />
                      </.link>
                      <.link navigate={~p"/ledger/accounts/#{gl_account.id}?from=banking"} class="btn btn-ghost btn-sm" title="View Register">
                        <.icon name="hero-book-open" class="size-4" />
                      </.link>
                    </div>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      <% end %>
    </div>
    """
  end

  defp gl_account_type_bg("bank"), do: "bg-info/20 text-info"
  defp gl_account_type_bg("credit_card"), do: "bg-warning/20 text-warning"
  defp gl_account_type_bg(_), do: "bg-base-300 text-base-content/70"

  defp gl_account_type_icon("bank"), do: "hero-building-library"
  defp gl_account_type_icon("credit_card"), do: "hero-credit-card"
  defp gl_account_type_icon(_), do: "hero-banknotes"

  defp format_sub_type("bank"), do: "Bank Account"
  defp format_sub_type("credit_card"), do: "Credit Card"
  defp format_sub_type(nil), do: "—"
  defp format_sub_type(sub_type), do: sub_type |> String.replace("_", " ") |> String.capitalize()

  defp format_account_type("checking"), do: "Checking"
  defp format_account_type("savings"), do: "Savings"
  defp format_account_type("credit_card"), do: "Credit Card"
  defp format_account_type("money_market"), do: "Money Market"
  defp format_account_type(nil), do: "—"
  defp format_account_type(other), do: other |> String.replace("_", " ") |> String.capitalize()

  def account_transactions_view(assigns) do
    ~H"""
    <.bulk_transaction_issue
      :if={@bulk_issue}
      transaction={@bulk_issue.transaction}
      message={@bulk_issue.message}
      status={@status_filter}
    />
    <ListPageLayout.list_page_layout
      title={account_display_name(@selected_account)}
      total_count={length(@transactions)}
      selected_count={MapSet.size(@selected_ids)}
      show_detail={@selected_transaction != nil}
      show_pagination={false}
      record_name="transactions"
    >
      <:header_actions>
        <.link
          :if={@is_admin}
          navigate={~p"/banking/#{@selected_account.id}/edit"}
          class="btn btn-sm btn-ghost"
        >
          <.icon name="hero-cog-6-tooth" class="size-5" /> Settings
        </.link>
        <%= if @selected_account.gl_account_id do %>
          <.link
            navigate={~p"/ledger/accounts/#{@selected_account.gl_account_id}?from=banking"}
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-book-open" class="size-5" /> Register
          </.link>
        <% end %>
        <.link navigate={~p"/banking/rules"} class="btn btn-ghost btn-sm">
          <.icon name="hero-funnel" class="size-4 mr-1" /> Categorization Rules
        </.link>
        <div class="dropdown dropdown-end">
          <label tabindex="0" class="btn btn-ghost btn-sm">
            <.icon name="hero-check-badge" class="size-4" /> Reconciliation
            <.icon name="hero-chevron-down" class="size-3" />
          </label>
          <ul tabindex="0" class="dropdown-content z-10 menu p-1 shadow-lg bg-base-100 rounded-lg border border-neutral w-52 mt-1">
            <li>
              <button phx-click="start_reconciliation" disabled={@reconciliation != nil} class="text-base-content">
                <.icon name="hero-play" class="size-4" /> Start Reconciliation
              </button>
            </li>
            <li>
              <.link navigate={~p"/reports/reconciliation"} class="text-base-content">
                <.icon name="hero-clock" class="size-4" /> Recon History
              </.link>
            </li>
          </ul>
        </div>
        <%= if @is_admin do %>
          <%= if @selected_account.status == :active do %>
            <button
              type="button"
              phx-click="sync_transactions"
              phx-value-account_id={@selected_account.id}
              disabled={@syncing_account_id != nil}
              class="btn btn-primary"
            >
              <%= if @syncing_account_id == @selected_account.id do %>
                <span class="loading loading-spinner loading-sm"></span>
              <% else %>
                <.icon name="hero-arrow-path" class="size-5" />
              <% end %>
              Sync
            </button>
          <% else %>
            <button
              type="button"
              id="relink-account-btn"
              phx-click="start_linking"
              disabled={@linking}
              class="btn btn-primary"
            >
              <%= if @linking do %>
                <span class="loading loading-spinner loading-xs"></span>
              <% else %>
                <.icon name="hero-link" class="size-5" />
              <% end %>
              Re-link
            </button>
          <% end %>
        <% end %>
      </:header_actions>

      <:title_tabs>
        <Components.status_pills status={@status_filter} counts={@status_counts} account_id={@selected_account.id} />
      </:title_tabs>

      <:filters>
        <Components.date_range_filter
          date_from={@date_from}
          date_to={@date_to}
          transaction_type_filter={@transaction_type_filter}
          customer_filter={@customer_filter}
          vendor_filter={@vendor_filter}
          category_filter={@category_filter}
          customers={@customers}
          vendors={@vendors}
          expense_accounts={@expense_accounts}
          revenue_accounts={@revenue_accounts}
          transfer_accounts={@transfer_accounts}
        />
      </:filters>

      <:table>
        <Components.transaction_data_table
          transactions={@transactions}
          amount_change_tasks={@amount_change_tasks}
          selected_id={@selected_transaction_id}
          selected_ids={@selected_ids}
          show_detail={@selected_transaction != nil}
          reconciliation={@reconciliation}
          customers={@customers}
          vendors={@vendors}
          expense_accounts={@expense_accounts}
          revenue_accounts={@revenue_accounts}
          transfer_accounts={@transfer_accounts}
          sort_field={@sort_field}
          sort_dir={@sort_direction}
          status_filter={@status_filter}
        />
      </:table>

      <:detail>
        <%= if @selected_transaction do %>
          <Components.transaction_detail_pane
            transaction={@selected_transaction}
            amount_change={@amount_change_tasks[@selected_transaction.id]}
            tenant={@tenant}
            actor={@actor}
            form={@categorize_form}
            active_tab={@active_tab}
            detail_expanded={@detail_expanded}
            expense_accounts={@expense_accounts}
            revenue_accounts={@revenue_accounts}
            transfer_accounts={@transfer_accounts}
            customers={@customers}
            vendors={@vendors}
            matching_invoices={@matching_invoices}
            selected_invoices={@selected_invoices}
            invoice_allocations={@invoice_allocations}
            matching_bills={@matching_bills}
            selected_bills={@selected_bills}
            bill_allocations={@bill_allocations}
          />
        <% end %>
      </:detail>

      <:bulk_actions>
        <BulkActionBar.bulk_action_bar
          :if={is_nil(@bulk_post)}
          selected_count={MapSet.size(@selected_ids)}
          actions={BulkOperations.bulk_actions_for_status(@status_filter)}
        />
      </:bulk_actions>
    </ListPageLayout.list_page_layout>
    """
  end

  defp bulk_transaction_issue(assigns) do
    ~H"""
    <div id="bulk-transaction-issue" class="toast toast-top toast-end z-[120]" role="alert">
      <div class="flex w-80 max-w-[calc(100vw-2rem)] gap-3 rounded-xl border border-error/50 bg-base-100 p-4 text-sm shadow-lg sm:w-96">
        <.icon name="hero-exclamation-circle" class="size-5 shrink-0 text-error" />
        <div class="min-w-0 flex-1">
          <p class="line-clamp-2 font-semibold wrap-anywhere">{transaction_display_name(@transaction, "Transaction")}</p>
          <p class="text-base-content/70">
            {format_currency(@transaction.amount, @transaction.currency)} · {format_date(@transaction.posted_at)}
          </p>
          <p class="mt-2">{@message}</p>
          <.link
            id="review-bulk-transaction"
            patch={~p"/banking/#{@transaction.bank_account_id}/transactions/#{@transaction.id}?status=#{@status}"}
            class="mt-2 inline-block font-semibold text-primary underline underline-offset-2"
          >
            Review transaction
          </.link>
        </div>
        <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click="dismiss_bulk_issue" aria-label="Dismiss">
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </div>
    """
  end

  defp account_display_name(account) do
    name = account.name || account.institution_name || "Account"
    if account.mask, do: "#{name} ...#{account.mask}", else: name
  end
end

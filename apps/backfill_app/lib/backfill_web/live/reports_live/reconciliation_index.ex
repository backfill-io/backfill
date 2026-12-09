# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.ReconciliationIndex do
  @moduledoc """
  Reconciliation history index page.

  Lists all completed reconciliations across all accounts with links
  to individual reconciliation reports.
  """
  use BackfillWeb, :live_view

  alias Backfill.Banking.ReconciliationReport
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  import BackfillWeb.Helpers.Formatting,
    only: [format_currency: 2, format_date: 1, format_datetime: 1]

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_page, :financial_reports)
      |> assign(:page_title, "Reconciliation Reports")
      |> assign(:reconciliations, [])

    {:ok, socket}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, if(connected?(socket), do: load_reconciliations(socket), else: socket)}
  end

  defp load_reconciliations(socket) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case ReconciliationReport.list_completed(tenant.id, actor) do
      {:ok, reconciliations} ->
        assign(socket, :reconciliations, reconciliations)

      {:error, _} ->
        assign(socket, :reconciliations, [])
    end
  end

  defp report_account(%{bank_account_id: nil, gl_account: account}), do: account
  defp report_account(%{bank_account: account}), do: account

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200" id="reconciliation-index">
      <%!-- Header --%>
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between gap-4">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Financial Reports</h1>
            <ReportComponents.report_tabs active={:reconciliation} />
          </div>
        </div>
      </div>

      <%!-- Content --%>
      <div class="flex-1 overflow-y-auto p-6">
        <%= if @reconciliations != [] do %>
          <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
            <table class="w-full text-sm">
              <thead class="bg-base-200/50">
                <tr class="text-left text-xs text-base-content/60 uppercase">
                  <th class="px-6 py-3">Account</th>
                  <th class="px-6 py-3">Statement Period</th>
                  <th class="px-6 py-3 text-right">Statement Balance</th>
                  <th class="px-6 py-3 text-center">Items</th>
                  <th class="px-6 py-3">Completed</th>
                  <th class="px-6 py-3"></th>
                </tr>
              </thead>
              <tbody>
                <%= for recon <- @reconciliations do %>
                  <tr
                    class="border-t border-neutral hover:bg-base-200/50 cursor-pointer transition-colors"
                    phx-click={JS.navigate(~p"/reports/reconciliation/#{recon.id}")}
                  >
                    <td class="px-6 py-3 font-medium text-base-content">
                      <%= if account = report_account(recon) do %>
                        {account.name}
                      <% else %>
                        <span class="text-base-content/50">Unknown Account</span>
                      <% end %>
                    </td>
                    <td class="px-6 py-3 text-base-content/70">
                      {format_date(recon.statement_start_date)} — {format_date(recon.statement_end_date)}
                    </td>
                    <td class="px-6 py-3 text-right font-mono">
                      {format_currency(recon.statement_ending_balance, recon.statement_currency)}
                    </td>
                    <td class="px-6 py-3 text-center">
                      {recon.transaction_count || length(recon.reconciled_transaction_ids || [])}
                    </td>
                    <td class="px-6 py-3 text-base-content/70">
                      {format_datetime(recon.completed_at)}
                    </td>
                    <td class="px-6 py-3 text-right">
                      <span class="inline-flex items-center gap-1.5 text-sm text-primary font-medium">
                        View Report <.icon name="hero-arrow-right" class="size-4" />
                      </span>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        <% else %>
          <div class="flex min-h-80 flex-col items-center justify-center rounded-lg border border-neutral bg-base-100 px-6 py-16 text-center text-base-content/50">
            <.icon name="hero-clipboard-document-list" class="size-12 mb-3 opacity-50" />
            <p class="text-sm">No completed reconciliations yet</p>
            <p class="mt-1 max-w-sm text-xs text-base-content/40">
              Complete a reconciliation from a bank or credit card account register to see it here.
            </p>
          </div>
        <% end %>
      </div>
    </div>
    """
  end
end

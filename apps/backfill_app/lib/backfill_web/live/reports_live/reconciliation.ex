# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.Reconciliation do
  @moduledoc """
  Individual reconciliation report page.

  Shows a full-page reconciliation report with cleared/outstanding transactions
  and PDF export.
  """
  use BackfillWeb, :live_view

  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias BackfillWeb.BrowserApi
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  import BackfillWeb.Helpers.Formatting,
    only: [format_currency: 2, format_date: 1, format_datetime: 1]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       tenant: socket.assigns.selected_tenant,
       current_page: :financial_reports,
       page_title: "Reconciliation Report",
       report: nil
     )}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) do
    case ReconciliationReport.read(socket.assigns.tenant.id, socket.assigns[:actor], id) do
      {:ok, report} ->
        {:noreply,
         assign(socket, report: report, page_title: "Reconciliation • #{report.account_name}")}

      {:error, reason} ->
        {:noreply, unavailable(socket, reason)}
    end
  end

  defp unavailable(socket, reason) do
    message =
      case reason do
        :unresolved_currency -> "Ledger currency is unresolved for this statement period"
        :missing_feed_valuation -> "Valuation is unavailable for this bank statement"
        _ -> "Reconciliation not found"
      end

    socket
    |> assign(report: nil, page_title: "Reconciliation Report")
    |> put_flash(:error, message)
    |> push_navigate(to: ~p"/reports/reconciliation")
  end

  @impl true
  def handle_event("export_pdf", _, %{assigns: %{report: nil}} = socket),
    do: {:noreply, put_flash(socket, :error, "No report to export")}

  def handle_event("export_pdf", _, socket) do
    %{tenant: tenant, report: %{id: id}} = socket.assigns

    with {:ok, actor} <-
           BrowserApi.refresh_actor(
             socket.assigns[:actor],
             socket.assigns[:user_token],
             socket.assigns[:impersonation_token]
           ),
         {:ok, report} <- ReconciliationReport.read(tenant.id, actor, id) do
      export_pdf(assign(socket, actor: actor, report: report), tenant, report)
    else
      {:error, reason} ->
        {:noreply, unavailable(socket, reason)}
    end
  end

  defp export_pdf(socket, tenant, report) do
    case ReportExport.export_reconciliation_pdf(tenant, report, company_name: tenant.name || "") do
      {:ok, export_id, file_name, download_name} ->
        url = ExportDownloads.pdf_download_url(tenant.id, export_id, file_name, download_name)

        {:noreply,
         socket
         |> push_event("download_url", %{url: url})
         |> put_flash(:success, "PDF exported")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to generate PDF: #{inspect(reason)}")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200" id="reconciliation-report" phx-hook="DownloadUrl">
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
        <%= if @report do %>
          <div class="mb-4">
            <.link navigate={~p"/reports/reconciliation"} class="text-sm text-primary hover:text-primary/80 flex items-center gap-1">
              <.icon name="hero-arrow-left" class="size-4" /> Back to Reconciliation History
            </.link>
          </div>

          <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
            <%!-- Report Header --%>
            <div class="px-6 py-4 border-b border-neutral relative">
              <div class="text-center">
                <h2 class="text-lg font-bold text-base-content">{if @report.draft?, do: "Draft Reconciliation Report", else: "Reconciliation Report"}</h2>
                <p class="text-sm text-base-content/70 mt-0.5">
                  {@report.account_name}
                </p>
                <p class="text-sm text-base-content/60 mt-0.5">
                  {format_date(@report.statement_start_date)} to {format_date(@report.statement_end_date)}
                </p>
              </div>
              <div class="mt-4 flex justify-center lg:absolute lg:right-6 lg:top-4 lg:mt-0 lg:justify-end">
                <button
                  phx-click="export_pdf"
                  class="flex shrink-0 items-center gap-2 whitespace-nowrap rounded-full bg-base-200 px-3 py-1.5 text-sm font-medium text-base-content transition-colors hover:bg-base-300"
                >
                  <.icon name="hero-document-arrow-down" class="size-4" />
                  Export PDF
                </button>
              </div>
            </div>

            <div class="p-6 space-y-6">
              <%!-- Statement Balance --%>
              <div class="flex justify-between items-center bg-base-200 rounded-lg p-4">
                <span class="text-sm font-medium">Statement Ending Balance</span>
                <span class="font-mono font-bold text-lg">
                  {format_currency(@report.statement_balance, @report.statement_currency)}
                </span>
              </div>

              <p :if={is_nil(@report.outstanding_transactions) and @report.cleared_transactions != []} class="text-sm text-base-content/60">
                Cleared items show the current details of the bank transactions saved with this reconciliation.
              </p>
              <.statement_lines
                title={if @report.gl?, do: "Cleared Journal Lines", else: "Cleared Transactions"}
                rows={@report.cleared_transactions}
                currency={@report.statement_currency}
                total={@report.cleared_total}
                missing={@report.missing_count}
                empty_text="No cleared transactions"
              />
              <.statement_lines
                title={if @report.gl?, do: "Outstanding Journal Lines", else: "Outstanding Items"}
                rows={@report.outstanding_transactions}
                currency={@report.statement_currency}
                empty_text="No outstanding items"
              />

              <div class="border border-neutral/30 rounded-lg p-4 space-y-2">
                <h3 class="text-sm font-semibold text-base-content/70 mb-3">Summary</h3>
                <div :for={{label, amount, currency} <- @report.summary} class="flex justify-between text-sm">
                  <span class="text-base-content/60">{label}</span>
                  <span class="font-mono">{format_currency(amount, currency)}</span>
                </div>
                <div class="flex justify-between text-sm border-t border-neutral/30 pt-2">
                  <span class="font-medium">Difference</span>
                  <span class={["font-mono font-bold", if(@report.balanced?, do: "text-success", else: "text-error")]}>
                    {format_currency(@report.difference, @report.statement_currency)}
                  </span>
                </div>
              </div>

              <%!-- Metadata --%>
              <div class="text-sm text-base-content/60 space-y-1">
                <%= if @report.adjustment_je_id do %>
                  <p>Adjustment Entry: <span class="text-base-content font-mono">{String.slice(@report.adjustment_je_id, 0, 8)}</span></p>
                <% end %>
                <%= if @report.completed_at do %>
                  <p>Completed: <span class="text-base-content">{format_datetime(@report.completed_at)}</span></p>
                <% end %>
              </div>
            </div>
          </div>
        <% else %>
          <div class="bg-base-100 border border-neutral rounded-lg flex flex-col items-center justify-center py-16 text-base-content/50">
            <.icon name="hero-exclamation-circle" class="size-12 mb-3 opacity-50" />
            <p class="text-sm">Reconciliation not found</p>
            <.link navigate={~p"/reports/reconciliation"} class="mt-4 text-sm text-primary hover:underline">
              Back to Reconciliation History
            </.link>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  attr(:title, :string, required: true)
  attr(:rows, :any, required: true)
  attr(:currency, :string, required: true)
  attr(:empty_text, :string, required: true)
  attr(:total, :any, default: nil)
  attr(:missing, :integer, default: 0)

  defp statement_lines(assigns) do
    ~H"""
    <div>
      <h3 class="text-sm font-semibold text-base-content/70 mb-2">
        {@title}<%= if @rows do %> ({length(@rows) + @missing})<% end %>
      </h3>
      <p :if={is_nil(@rows)} class="text-sm text-base-content/60">
        Outstanding items were not recorded with this bank reconciliation.
      </p>
      <p :if={@rows == [] and @missing == 0} class="text-sm text-base-content/50 italic">{@empty_text}</p>
      <p :if={@missing > 0} class="text-sm text-base-content/60">
        Saved transactions with unavailable details: {@missing}
      </p>
      <div :if={is_list(@rows) and @rows != []} class="border border-neutral/30 rounded-lg overflow-hidden">
        <table class="w-full text-sm">
          <thead class="bg-base-200/50">
            <tr class="text-left text-xs text-base-content/60 uppercase">
              <th class="px-4 py-2">Date</th>
              <th class="px-4 py-2">Memo</th>
              <th class="px-4 py-2 text-right">Amount</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows} class="border-t border-neutral/20">
              <td class="px-4 py-1.5 text-base-content/70">{format_date(row.entry_date)}</td>
              <td class="px-4 py-1.5 truncate max-w-[400px]">{row.line_memo || row.entry_memo || "-"}</td>
              <td class={["px-4 py-1.5 text-right font-mono", Decimal.negative?(row.amount) && "text-error"]}>
                <%= if currency = Map.get(row, :currency, @currency) do %>
                  {format_currency(row.amount, currency)}
                <% else %>
                  Amount unavailable
                <% end %>
              </td>
            </tr>
          </tbody>
          <tfoot :if={@total}>
            <tr class="border-t border-neutral/30 bg-base-200/30">
              <td colspan="2" class="px-4 py-2 font-medium text-sm">Cleared Total</td>
              <td class="px-4 py-2 text-right font-mono font-medium">{format_currency(@total, @currency)}</td>
            </tr>
          </tfoot>
        </table>
      </div>
    </div>
    """
  end
end

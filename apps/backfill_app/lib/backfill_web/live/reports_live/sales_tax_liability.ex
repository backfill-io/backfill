# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.SalesTaxLiability do
  @moduledoc """
  Sales Tax Liability report page.
  """
  use BackfillWeb, :live_view

  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias Backfill.Ledger.Reports.ReportPeriod
  alias Backfill.Ledger.Reports.SalesTaxLiability, as: SalesTaxLiabilityReport
  alias Backfill.Ledger.Reports.SalesTaxLiabilityParams
  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.FilterPanel
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents
  alias BackfillWeb.ReportsLive.SalesTaxLiabilityComponents

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_page, :financial_reports)
      |> assign(:page_title, "Sales Tax Liability")
      |> assign(:report_period_preset, :this_month)
      |> assign(:start_date, nil)
      |> assign(:end_date, nil)
      |> assign(:report, nil)
      |> assign(:sort_by, :jurisdiction)
      |> assign(:sort_dir, :asc)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    preset = ReportPeriod.parse_preset(params["preset"])
    sort_by = SalesTaxLiabilityParams.sort_by(params["sort_by"])
    sort_dir = SalesTaxLiabilityParams.sort_dir(params["sort_dir"])
    today = Date.utc_today()
    {start_date, end_date} = SalesTaxLiabilityParams.date_range(preset, params, today)

    socket =
      socket
      |> assign(:report_period_preset, preset)
      |> assign(:sort_by, sort_by)
      |> assign(:sort_dir, sort_dir)
      |> assign(:start_date, start_date)
      |> assign(:end_date, end_date)
      |> ReportComponents.load_totals([report: nil], &load_report/1)

    {:noreply, socket}
  end

  @impl true
  def handle_event("preset_change", %{"preset" => preset_str}, socket) do
    params = SalesTaxLiabilityParams.build_url_params(socket.assigns, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/sales-tax-liability?#{params}")}
  end

  @impl true
  def handle_event("date_change", params, socket) do
    url_params =
      SalesTaxLiabilityParams.build_url_params(socket.assigns, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/sales-tax-liability?#{url_params}")}
  end

  @impl true
  def handle_event("sort", %{"column" => column}, socket) do
    col = SalesTaxLiabilityParams.sort_by(column)

    new_dir =
      if socket.assigns.sort_by == col and socket.assigns.sort_dir == :asc, do: :desc, else: :asc

    params =
      SalesTaxLiabilityParams.build_url_params(socket.assigns, %{
        sort_by: Atom.to_string(col),
        sort_dir: Atom.to_string(new_dir)
      })

    {:noreply, push_patch(socket, to: ~p"/reports/sales-tax-liability?#{params}")}
  end

  @impl true
  def handle_event("export_csv", _, socket) do
    report = socket.assigns.report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant

      {:ok, export_id, file_name} = ReportExport.export_sales_tax_liability(tenant, report)
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      {:noreply,
       socket
       |> push_event("download_url", %{url: download_url})
       |> put_flash(:success, "CSV exported")}
    end
  end

  @impl true
  def handle_info({"preset_selected", %{id: preset_str}}, socket) do
    params = SalesTaxLiabilityParams.build_url_params(socket.assigns, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/sales-tax-liability?#{params}")}
  end

  @impl true
  def handle_info({"report_date_changed", params}, socket) do
    url_params =
      SalesTaxLiabilityParams.build_url_params(socket.assigns, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/sales-tax-liability?#{url_params}")}
  end

  defp load_report(socket) do
    case {socket.assigns.start_date, socket.assigns.end_date} do
      {%Date{} = start_date, %Date{} = end_date} ->
        report =
          SalesTaxLiabilityReport.generate(
            socket.assigns.tenant.id,
            start_date,
            end_date,
            sort_by: socket.assigns.sort_by,
            sort_dir: socket.assigns.sort_dir
          )

        assign(socket, :report, report)

      _ ->
        assign(socket, :report, nil)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200" id="sales-tax-liability-report" phx-hook="DownloadUrl">
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between gap-4">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Financial Reports</h1>
            <ReportComponents.report_tabs active={:sales_tax_liability} preset={ReportPeriod.preset_to_param(@report_period_preset)} />
          </div>
        </div>
      </div>

      <FilterPanel.filter_panel id="sales-tax-liability-report-filters" label="Report Controls">
        <div class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4">
          <div class="min-w-[200px]">
            <label class="block text-xs font-medium text-base-content/60 mb-1">Report Period</label>
            <.live_component
              module={SearchableSelect}
              id="report-period-select"
              name="report_period"
              value={ReportPeriod.preset_to_param(@report_period_preset)}
              options={ReportComponents.preset_options()}
              placeholder="Search periods..."
              on_select="preset_selected"
              allow_clear={false}
            />
          </div>

          <.live_component
            module={DateRangePicker}
            id="report-date-range"
            from_key={:start_date}
            to_key={:end_date}
            from_value={SalesTaxLiabilityParams.date_to_string(@start_date)}
            to_value={SalesTaxLiabilityParams.date_to_string(@end_date)}
            label="Date Range"
            filter_event="report_date_changed"
          />
        </div>
      </FilterPanel.filter_panel>

      <div class="flex-1 overflow-y-auto p-6">
        <ReportComponents.currency_notice entry_count={@currency_notice} />
        <SalesTaxLiabilityComponents.tax_report
          :if={!@currency_notice}
          report={@report}
          company_name={@tenant.name}
          start_date={@start_date}
          end_date={@end_date}
          sort_by={@sort_by}
          sort_dir={@sort_dir}
        />
      </div>
    </div>
    """
  end
end

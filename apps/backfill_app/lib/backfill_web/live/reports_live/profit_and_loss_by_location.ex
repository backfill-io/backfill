# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.ProfitAndLossByLocation do
  @moduledoc """
  P&L by Location report — columnar income statement with one column per location.
  """
  use BackfillWeb, :live_view

  alias Backfill.Ledger.Reports.ReportPeriod
  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.FilterPanel
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents
  alias BackfillWeb.ReportsLive.ProfitAndLossByDimension, as: ByDimension

  @route_path "/reports/profit-and-loss-by-location"

  @impl true
  def mount(params, _session, socket) do
    socket =
      socket
      |> ByDimension.mount_common(params)
      |> assign(:dimension_key, "location")
      |> assign(:page_title, "Profit & Loss by Location")

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = ByDimension.handle_params_common(socket, params, @route_path)
    {:noreply, socket}
  end

  # Event handlers delegate to shared module

  @impl true
  def handle_event("preset_change", params, socket),
    do: ByDimension.handle_preset_change(socket, params)

  @impl true
  def handle_event("method_change", params, socket),
    do: ByDimension.handle_method_change(socket, params)

  @impl true
  def handle_event("date_change", params, socket),
    do: ByDimension.handle_date_change(socket, params)

  @impl true
  def handle_info({"preset_selected", data}, socket),
    do: ByDimension.handle_preset_selected(socket, data)

  @impl true
  def handle_info({"report_date_changed", params}, socket),
    do: ByDimension.handle_report_date_changed(socket, params)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200">
      <%!-- Header --%>
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between gap-4">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Financial Reports</h1>
            <ReportComponents.report_tabs
              active={:profit_and_loss_by_location}
              preset={ReportPeriod.preset_to_param(@report_period_preset)}
              method={Atom.to_string(@accounting_method)}
            />
          </div>
        </div>
      </div>

      <%!-- Controls Bar --%>
      <FilterPanel.filter_panel id="profit-and-loss-by-location-report-filters" label="Report Controls">
        <div class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4">
          <div class="min-w-[200px]">
            <label class="block text-xs font-medium text-base-content/60 mb-1">Report Period</label>
            <.live_component
              module={SearchableSelect}
              id="report-period-select"
              name="report_period"
              value={ReportPeriod.preset_to_param(@report_period_preset)}
              options={ByDimension.preset_options()}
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
            from_value={date_to_string(@start_date)}
            to_value={date_to_string(@end_date)}
            label="Date Range"
            filter_event="report_date_changed"
          />

          <ReportComponents.accounting_method_notice />
        </div>
      </FilterPanel.filter_panel>

      <%!-- Report Body --%>
      <div class="flex-1 overflow-y-auto p-6">
        <ReportComponents.currency_notice entry_count={@currency_notice} />
        <ByDimension.columnar_report
          :if={!@currency_notice}
          report={@dimension_report}
          company_name={@tenant.name}
          start_date={@start_date}
          end_date={@end_date}
          accounting_method={@accounting_method}
          dimension_key={@dimension_key}
          page_title={@page_title}
        />
      </div>
    </div>
    """
  end

  defp date_to_string(nil), do: nil
  defp date_to_string(%Date{} = d), do: Date.to_iso8601(d)
end

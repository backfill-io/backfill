# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.ReportsLive.CashFlow do
  @moduledoc """
  Statement of Cash Flows report page.
  """
  use BackfillWeb, :live_view

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Ledger.Reports.CashFlowClassificationError
  alias Backfill.Ledger.Reports.CashFlowStatement
  alias Backfill.Ledger.Reports.DimensionFilter
  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias Backfill.Ledger.Reports.ReportPeriod
  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.FilterPanel
  alias BackfillWeb.Components.Reports.DimensionFilter, as: DimensionFilterComponent
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads
  alias BackfillWeb.Helpers.DimensionLoader
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant

    {classes, locations} =
      if connected?(socket) do
        DimensionLoader.load_classes_and_locations(tenant.id, actor: socket.assigns[:actor])
      else
        {[], []}
      end

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_page, :financial_reports)
      |> assign(:page_title, "Statement of Cash Flows")
      |> assign(:report_period_preset, :this_month)
      |> assign(:start_date, nil)
      |> assign(:end_date, nil)
      |> assign(:accounting_method, :accrual)
      |> assign(:cash_flow_report, nil)
      |> assign(:cash_flow_error, nil)
      |> assign(:collapsed_sections, MapSet.new())
      |> assign(:classes, classes)
      |> assign(:locations, locations)
      |> assign(:dimension_class, nil)
      |> assign(:dimension_location, nil)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    preset = ReportPeriod.parse_preset(params["preset"])
    dimensions = DimensionFilter.extract_dimension_params(params)
    today = Date.utc_today()

    socket =
      socket
      |> ReportComponents.assign_accounting_method(params)
      |> assign(:report_period_preset, preset)
      |> assign(:dimension_class, dimensions["class"])
      |> assign(:dimension_location, dimensions["location"])
      |> compute_dates(preset, params, today)
      |> ReportComponents.load_totals(
        [cash_flow_report: nil, cash_flow_error: nil],
        &maybe_load_report/1
      )

    {:noreply, socket}
  end

  defp compute_dates(socket, preset, params, today) do
    {start_date, end_date} = ReportPeriod.range_from_params(preset, params, today)

    socket
    |> assign(:start_date, start_date)
    |> assign(:end_date, end_date)
  end

  @impl true
  def handle_event("preset_change", %{"preset" => preset_str}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/cash-flow?#{params}")}
  end

  @impl true
  def handle_event("method_change", %{"method" => method}, socket) do
    params = build_url_params(socket, %{method: method})
    {:noreply, push_patch(socket, to: ~p"/reports/cash-flow?#{params}")}
  end

  @impl true
  def handle_event("toggle_section", %{"section" => section}, socket) do
    case section do
      "operating" ->
        {:noreply, toggle_section(socket, :operating)}

      "investing" ->
        {:noreply, toggle_section(socket, :investing)}

      "financing" ->
        {:noreply, toggle_section(socket, :financing)}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("export_cash_flow_csv", _, socket) do
    report = socket.assigns.cash_flow_report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant
      {:ok, export_id, file_name} = ReportExport.export_cash_flow_statement(tenant, report)
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      {:noreply,
       socket
       |> push_event("download_url", %{url: download_url})
       |> put_flash(:success, "CSV exported")}
    end
  end

  @impl true
  def handle_event("export_cash_flow_pdf", _, socket) do
    report = socket.assigns.cash_flow_report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant

      case ReportExport.export_cash_flow_statement_pdf(tenant, report,
             company_name: tenant.name || ""
           ) do
        {:ok, export_id, file_name, download_name} ->
          download_url =
            ExportDownloads.pdf_download_url(tenant.id, export_id, file_name, download_name)

          {:noreply,
           socket
           |> push_event("download_url", %{url: download_url})
           |> put_flash(:success, "PDF exported")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to generate PDF: #{inspect(reason)}")}
      end
    end
  end

  @impl true
  def handle_info({"preset_selected", %{id: preset_str}}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/cash-flow?#{params}")}
  end

  @impl true
  def handle_info({"report_date_changed", params}, socket) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/cash-flow?#{url_params}")}
  end

  @impl true
  def handle_info({"dimension_class_selected", %{id: value}}, socket) do
    params = build_url_params(socket, %{dimension_class: value})
    {:noreply, push_patch(socket, to: ~p"/reports/cash-flow?#{params}")}
  end

  @impl true
  def handle_info({"dimension_location_selected", %{id: value}}, socket) do
    params = build_url_params(socket, %{dimension_location: value})
    {:noreply, push_patch(socket, to: ~p"/reports/cash-flow?#{params}")}
  end

  defp maybe_load_report(socket) do
    if connected?(socket) do
      load_report(socket)
    else
      assign(socket, :cash_flow_report, nil)
    end
  end

  defp toggle_section(socket, section) do
    collapsed = socket.assigns.collapsed_sections

    new_collapsed =
      if MapSet.member?(collapsed, section) do
        MapSet.delete(collapsed, section)
      else
        MapSet.put(collapsed, section)
      end

    assign(socket, :collapsed_sections, new_collapsed)
  end

  defp load_report(socket) do
    case {socket.assigns.start_date, socket.assigns.end_date} do
      {%Date{} = start_date, %Date{} = end_date} ->
        dimensions = ReportComponents.build_dimensions(socket.assigns)

        report =
          CashFlowStatement.generate(
            socket.assigns.tenant.id,
            start_date,
            end_date,
            accounting_method: socket.assigns.accounting_method,
            dimensions: dimensions,
            assert_reconciled?: false
          )

        assign(socket, cash_flow_report: report, cash_flow_error: nil)

      _ ->
        assign(socket, cash_flow_report: nil, cash_flow_error: nil)
    end
  rescue
    error in CashFlowClassificationError ->
      assign(socket,
        cash_flow_report: nil,
        cash_flow_error: "#{Exception.message(error)} Journal entry: #{error.entry_id}."
      )
  end

  defp build_url_params(socket, overrides) do
    base = %{
      preset:
        Map.get(
          overrides,
          :preset,
          ReportPeriod.preset_to_param(socket.assigns.report_period_preset)
        ),
      method: Map.get(overrides, :method, Atom.to_string(socket.assigns.accounting_method))
    }

    base =
      if Map.get(
           overrides,
           :preset,
           ReportPeriod.preset_to_param(socket.assigns.report_period_preset)
         ) == "custom" do
        base
        |> maybe_put(
          :start,
          Map.get(overrides, :start, date_to_string(socket.assigns.start_date))
        )
        |> maybe_put(:end, Map.get(overrides, :end, date_to_string(socket.assigns.end_date)))
      else
        base
      end

    base =
      base
      |> maybe_put(
        :dimension_class,
        Map.get(overrides, :dimension_class, socket.assigns.dimension_class)
      )
      |> maybe_put(
        :dimension_location,
        Map.get(overrides, :dimension_location, socket.assigns.dimension_location)
      )

    base
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Map.new()
  end

  defp date_to_string(nil), do: nil
  defp date_to_string(%Date{} = d), do: Date.to_iso8601(d)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200" id="financial-reports" phx-hook="DownloadUrl">
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between gap-4">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Financial Reports</h1>
            <ReportComponents.report_tabs active={:cash_flow} preset={ReportPeriod.preset_to_param(@report_period_preset)} method={Atom.to_string(@accounting_method)} />
          </div>
        </div>
      </div>

      <FilterPanel.filter_panel id="cash-flow-report-filters" label="Report Controls">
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
            from_value={date_to_string(@start_date)}
            to_value={date_to_string(@end_date)}
            label="Date Range"
            filter_event="report_date_changed"
          />

          <ReportComponents.accounting_method_notice />

          <DimensionFilterComponent.dimension_filter
            classes={@classes}
            locations={@locations}
            selected_class={@dimension_class}
            selected_location={@dimension_location}
          />
        </div>
      </FilterPanel.filter_panel>

      <div class="flex-1 overflow-y-auto p-6">
        <div :if={@cash_flow_error} id="cash-flow-classification-error" role="alert" class="alert alert-warning">
          {@cash_flow_error}
        </div>
        <ReportComponents.currency_notice entry_count={@currency_notice} />
        <.cash_flow_report
          :if={!@cash_flow_error and !@currency_notice}
          report={@cash_flow_report}
          company_name={@tenant.name}
          start_date={@start_date}
          end_date={@end_date}
          accounting_method={@accounting_method}
          collapsed_sections={@collapsed_sections}
        />
      </div>
    </div>
    """
  end

  attr(:report, :map)
  attr(:company_name, :string)
  attr(:start_date, :any)
  attr(:end_date, :any)
  attr(:accounting_method, :atom)
  attr(:collapsed_sections, :any)

  defp cash_flow_report(%{report: nil} = assigns) do
    ~H"""
    <div id="cash-flow-report-empty" class="bg-base-100 border border-neutral rounded-lg p-8 text-sm text-base-content/60">
      Select a date range to view the Statement of Cash Flows.
    </div>
    """
  end

  defp cash_flow_report(assigns) do
    ~H"""
    <div id="cash-flow-report" class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
      <div class="px-6 py-4 border-b border-neutral relative">
        <div class="text-center">
          <h2 class="text-lg font-bold text-base-content">Statement of Cash Flows</h2>
          <p class="text-sm text-base-content/70 mt-0.5">{@company_name}</p>
          <p class="text-sm text-base-content/60 mt-0.5">
            {format_date_range(@start_date, @end_date)}
            <span class="ml-2 text-xs px-2 py-0.5 rounded-full bg-base-200">
              {if @accounting_method == :cash, do: "Cash Basis", else: "Accrual Basis"}
            </span>
          </p>
        </div>
        <div class="mt-4 flex flex-wrap items-center justify-center gap-2 lg:absolute lg:right-6 lg:top-4 lg:mt-0 lg:justify-end lg:gap-3">
          <%= if @report.reconciled? do %>
            <span id="cash-flow-reconciled-badge" class="inline-flex shrink-0 items-center gap-1.5 rounded-lg bg-success/10 px-2.5 py-1 text-sm font-medium text-success">
              <.icon name="hero-check-circle" class="size-4" />
              Reconciled
            </span>
          <% else %>
            <span id="cash-flow-unreconciled-badge" class="inline-flex shrink-0 items-center gap-1.5 rounded-lg bg-warning/10 px-2.5 py-1 text-sm font-medium text-warning">
              <.icon name="hero-exclamation-triangle" class="size-4" />
              Unreconciled
            </span>
          <% end %>
          <button
            id="cash-flow-export-csv"
            phx-click="export_cash_flow_csv"
            class="flex shrink-0 items-center gap-2 whitespace-nowrap rounded-full bg-base-200 px-3 py-1.5 text-sm font-medium text-base-content transition-colors hover:bg-base-300"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" />
            Export CSV
          </button>
          <button
            id="cash-flow-export-pdf"
            phx-click="export_cash_flow_pdf"
            class="flex shrink-0 items-center gap-2 whitespace-nowrap rounded-full bg-base-200 px-3 py-1.5 text-sm font-medium text-base-content transition-colors hover:bg-base-300"
          >
            <.icon name="hero-document-arrow-down" class="size-4" />
            Export PDF
          </button>
        </div>
      </div>

      <table class="w-full text-sm mt-4">
        <thead>
          <tr class="border-y border-neutral bg-base-200/50">
            <th class="px-6 py-2 text-left font-medium text-base-content/70">Activity</th>
            <th class="px-6 py-2 text-right font-medium text-base-content/70 w-44">Amount</th>
          </tr>
        </thead>
        <tbody>
          <.section_header title="Operating Activities" section_key={:operating} collapsed_sections={@collapsed_sections} />
          <%= if not section_collapsed?(:operating, @collapsed_sections) do %>
            <.line_row label="Net Income" amount={@report.net_income} depth={1} />
            <.row_group title="Non-Cash Adjustments" rows={@report.operating.adjustments} />
            <.row_group title="Working Capital Changes" rows={@report.operating.working_capital} />
          <% end %>
          <.subtotal_row label="Net Cash Provided by Operating Activities" amount={@report.operating.total} />

          <.section_header title="Investing Activities" section_key={:investing} collapsed_sections={@collapsed_sections} />
          <%= if not section_collapsed?(:investing, @collapsed_sections) do %>
            <.activity_rows rows={@report.investing.rows} />
          <% end %>
          <.subtotal_row label="Net Cash Provided by Investing Activities" amount={@report.investing.total} />

          <.section_header title="Financing Activities" section_key={:financing} collapsed_sections={@collapsed_sections} />
          <%= if not section_collapsed?(:financing, @collapsed_sections) do %>
            <.activity_rows rows={@report.financing.rows} />
          <% end %>
          <.subtotal_row label="Net Cash Provided by Financing Activities" amount={@report.financing.total} />

          <.total_row label="Net Change in Cash" amount={@report.net_change_in_cash} />
          <.line_row label="Beginning Cash" amount={@report.beginning_cash} depth={0} />
          <.total_row label="Ending Cash" amount={@report.ending_cash} />
          <.line_row label="Reconciliation Difference" amount={@report.reconciliation_difference} depth={0} />
        </tbody>
      </table>
    </div>
    """
  end

  attr(:title, :string, required: true)
  attr(:section_key, :atom, required: true)
  attr(:collapsed_sections, :any, required: true)

  defp section_header(assigns) do
    collapsed = MapSet.member?(assigns.collapsed_sections, assigns.section_key)
    assigns = assign(assigns, :collapsed, collapsed)

    ~H"""
    <tr
      class="bg-base-200/30 cursor-pointer hover:bg-base-200/50"
      phx-click="toggle_section"
      phx-value-section={@section_key}
    >
      <td colspan="2" class="px-6 py-2 font-bold text-base-content text-sm uppercase tracking-wide flex items-center gap-2">
        <.icon
          name={if @collapsed, do: "hero-chevron-right", else: "hero-chevron-down"}
          class="size-4 text-base-content/50"
        />
        {@title}
      </td>
    </tr>
    """
  end

  attr(:title, :string, required: true)
  attr(:rows, :list, required: true)

  defp row_group(%{rows: []} = assigns), do: ~H""

  defp row_group(assigns) do
    ~H"""
    <tr class="border-b border-neutral/30">
      <td colspan="2" class="px-6 py-2 pl-10 font-semibold text-base-content">
        {@title}
      </td>
    </tr>
    <.activity_rows rows={@rows} depth={2} />
    """
  end

  attr(:rows, :list, required: true)
  attr(:depth, :integer, default: 1)

  defp activity_rows(%{rows: []} = assigns) do
    ~H"""
    <.line_row label="No activity" amount={Decimal.new(0)} depth={@depth} muted={true} />
    """
  end

  defp activity_rows(assigns) do
    ~H"""
    <%= for row <- @rows do %>
      <.line_row label={row.account_name || ""} amount={row.amount} depth={@depth} />
    <% end %>
    """
  end

  attr(:label, :string, required: true)
  attr(:amount, :any, required: true)
  attr(:depth, :integer, default: 0)
  attr(:muted, :boolean, default: false)

  defp line_row(assigns) do
    ~H"""
    <tr class="border-b border-neutral/20 hover:bg-base-200">
      <td class={[
        "px-6 py-1.5 text-base-content",
        indent_class(@depth),
        @muted && "text-base-content/50"
      ]}>
        {@label}
      </td>
      <td class={[
        "px-6 py-1.5 text-right font-mono text-base-content",
        @muted && "text-base-content/50"
      ]}>
        {format_amount(@amount)}
      </td>
    </tr>
    """
  end

  attr(:label, :string, required: true)
  attr(:amount, :any, required: true)

  defp subtotal_row(assigns) do
    ~H"""
    <tr class="bg-base-200/40 border-b border-neutral/50 hover:bg-base-200">
      <td class="px-6 py-1.5 font-semibold text-base-content">{@label}</td>
      <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/30">
        {format_amount(@amount)}
      </td>
    </tr>
    """
  end

  attr(:label, :string, required: true)
  attr(:amount, :any, required: true)

  defp total_row(assigns) do
    ~H"""
    <tr class="bg-base-200/60 border-b border-neutral hover:bg-base-200">
      <td class="px-6 py-1.5 font-bold text-base-content">{@label}</td>
      <td class="px-6 py-1.5 text-right font-mono font-bold text-base-content border-t-2 border-neutral">
        {format_amount(@amount)}
      </td>
    </tr>
    """
  end

  defp section_collapsed?(section_key, collapsed_sections) do
    MapSet.member?(collapsed_sections, section_key)
  end

  defp indent_class(0), do: ""
  defp indent_class(1), do: "pl-10"
  defp indent_class(2), do: "pl-16"
  defp indent_class(3), do: "pl-22"
  defp indent_class(n) when n >= 4, do: "pl-28"

  defp format_amount(%Decimal{} = amount) do
    amount
    |> Decimal.round(2)
    |> CldrNumber.to_string!(format: :standard, fractional_digits: 2)
  end

  defp format_amount(_), do: "0.00"

  defp format_date_range(nil, _), do: "-"
  defp format_date_range(_, nil), do: "-"

  defp format_date_range(%Date{} = start_date, %Date{} = end_date) do
    start_month = Calendar.strftime(start_date, "%B")
    end_month = Calendar.strftime(end_date, "%B")

    cond do
      start_date.year != end_date.year ->
        "#{start_month} #{start_date.year} - #{end_month} #{end_date.year}"

      start_date.month == end_date.month ->
        "#{start_month} #{start_date.day}-#{end_date.day}, #{start_date.year}"

      true ->
        "#{start_month} #{start_date.day} - #{end_month} #{end_date.day}, #{start_date.year}"
    end
  end
end

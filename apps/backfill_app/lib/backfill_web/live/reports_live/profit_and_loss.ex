# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.ProfitAndLoss do
  @moduledoc """
  Profit & Loss report page.

  Provides date range presets, accrual basis, hierarchical sections,
  and CSV/PDF export.
  """
  use BackfillWeb, :live_view

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Ledger.Reports.DimensionFilter
  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias Backfill.Ledger.Reports.IncomeStatement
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
        DimensionLoader.load_classes_and_locations(tenant.id,
          actor: socket.assigns[:actor]
        )
      else
        {[], []}
      end

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_page, :financial_reports)
      |> assign(:page_title, "Profit & Loss")
      |> assign(:report_period_preset, :this_month)
      |> assign(:start_date, nil)
      |> assign(:end_date, nil)
      |> assign(:accounting_method, :accrual)
      |> assign(:pnl_report, nil)
      |> assign(:comparison_mode, :none)
      |> assign(:comparison_report, nil)
      |> assign(:comparison_start_date, nil)
      |> assign(:comparison_end_date, nil)
      |> assign(:collapsed_sections, MapSet.new())
      |> assign(:collapsed_accounts, MapSet.new())
      |> assign(:classes, classes)
      |> assign(:locations, locations)
      |> assign(:dimension_class, nil)
      |> assign(:dimension_location, nil)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    preset = ReportPeriod.parse_preset(params["preset"])
    comparison_mode = ReportPeriod.parse_comparison(params["compare"])
    dimensions = DimensionFilter.extract_dimension_params(params)
    today = Date.utc_today()

    socket =
      socket
      |> ReportComponents.assign_accounting_method(params)
      |> assign(:report_period_preset, preset)
      |> assign(:comparison_mode, comparison_mode)
      |> assign(:dimension_class, dimensions["class"])
      |> assign(:dimension_location, dimensions["location"])
      |> compute_dates(preset, params, today)
      |> load_report()

    {:noreply, socket}
  end

  defp compute_dates(socket, preset, params, today) do
    {start_date, end_date} = ReportPeriod.range_from_params(preset, params, today)

    socket
    |> assign(:start_date, start_date)
    |> assign(:end_date, end_date)
  end

  # Event Handlers

  @impl true
  def handle_event("preset_change", %{"preset" => preset_str}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{params}")}
  end

  @impl true
  def handle_event("method_change", %{"method" => method}, socket) do
    params = build_url_params(socket, %{method: method})
    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{params}")}
  end

  @impl true
  def handle_event("date_change", params, socket) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{url_params}")}
  end

  @impl true
  def handle_event("toggle_section", %{"section" => section}, socket) do
    section_atom = String.to_existing_atom(section)
    collapsed = socket.assigns.collapsed_sections

    new_collapsed =
      if MapSet.member?(collapsed, section_atom) do
        MapSet.delete(collapsed, section_atom)
      else
        MapSet.put(collapsed, section_atom)
      end

    {:noreply, assign(socket, :collapsed_sections, new_collapsed)}
  end

  @impl true
  def handle_event("toggle_account", %{"account-id" => account_id}, socket) do
    collapsed = socket.assigns.collapsed_accounts

    new_collapsed =
      if MapSet.member?(collapsed, account_id) do
        MapSet.delete(collapsed, account_id)
      else
        MapSet.put(collapsed, account_id)
      end

    {:noreply, assign(socket, :collapsed_accounts, new_collapsed)}
  end

  @impl true
  def handle_event("export_pnl_csv", _, socket) do
    report = socket.assigns.pnl_report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant

      opts =
        if socket.assigns.comparison_report do
          [comparison: socket.assigns.comparison_report]
        else
          []
        end

      {:ok, export_id, file_name} = ReportExport.export_income_statement(tenant, report, opts)
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      {:noreply,
       socket
       |> push_event("download_url", %{url: download_url})
       |> put_flash(:success, "CSV exported")}
    end
  end

  @impl true
  def handle_event("export_pnl_pdf", _, socket) do
    report = socket.assigns.pnl_report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant

      case ReportExport.export_income_statement_pdf(tenant, report,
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

  # LiveComponent callbacks

  @impl true
  def handle_info({"preset_selected", %{id: preset_str}}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{params}")}
  end

  @impl true
  def handle_info({"report_date_changed", params}, socket) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{url_params}")}
  end

  @impl true
  def handle_info({"comparison_selected", %{id: compare_str}}, socket) do
    compare_param = if compare_str == "none", do: nil, else: compare_str
    params = build_url_params(socket, %{compare: compare_param})
    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{params}")}
  end

  @impl true
  def handle_info({"dimension_class_selected", %{id: value}}, socket) do
    params = build_url_params(socket, %{dimension_class: value})
    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{params}")}
  end

  @impl true
  def handle_info({"dimension_location_selected", %{id: value}}, socket) do
    params = build_url_params(socket, %{dimension_location: value})
    {:noreply, push_patch(socket, to: ~p"/reports/profit-and-loss?#{params}")}
  end

  # Data loading

  defp load_report(socket) do
    case {socket.assigns.start_date, socket.assigns.end_date} do
      {%Date{} = start_date, %Date{} = end_date} ->
        dimensions = ReportComponents.build_dimensions(socket.assigns)

        report =
          IncomeStatement.generate(
            socket.assigns.tenant.id,
            start_date,
            end_date,
            accounting_method: socket.assigns.accounting_method,
            dimensions: dimensions
          )

        socket = assign(socket, :pnl_report, report)
        load_comparison(socket, start_date, end_date)

      _ ->
        socket
        |> assign(:pnl_report, nil)
        |> assign(:comparison_report, nil)
        |> assign(:comparison_start_date, nil)
        |> assign(:comparison_end_date, nil)
    end
  end

  defp load_comparison(socket, _start_date, _end_date)
       when socket.assigns.comparison_mode == :none do
    socket
    |> assign(:comparison_report, nil)
    |> assign(:comparison_start_date, nil)
    |> assign(:comparison_end_date, nil)
  end

  defp load_comparison(socket, start_date, end_date) do
    mode = socket.assigns.comparison_mode
    dimensions = ReportComponents.build_dimensions(socket.assigns)

    {comp_start, comp_end} = ReportPeriod.comparison_range(mode, start_date, end_date)

    comp_report =
      IncomeStatement.generate(
        socket.assigns.tenant.id,
        comp_start,
        comp_end,
        accounting_method: socket.assigns.accounting_method,
        dimensions: dimensions
      )

    socket
    |> assign(:comparison_report, comp_report)
    |> assign(:comparison_start_date, comp_start)
    |> assign(:comparison_end_date, comp_end)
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
         ) ==
           "custom" do
        base
        |> maybe_put(
          :start,
          Map.get(overrides, :start, date_to_string(socket.assigns.start_date))
        )
        |> maybe_put(:end, Map.get(overrides, :end, date_to_string(socket.assigns.end_date)))
      else
        base
      end

    compare_val =
      Map.get(
        overrides,
        :compare,
        ReportPeriod.comparison_to_param(socket.assigns.comparison_mode)
      )

    base = maybe_put(base, :compare, compare_val)

    # Dimension filters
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

  # Merge comparison data into a report section's rows tree
  defp merge_section(current_section, comp_section) do
    comp_map = flatten_to_map(comp_section.rows)

    merged_rows = merge_tree(current_section.rows, comp_map)

    comp_total = comp_section.total || Decimal.new(0)

    %{
      current_section
      | rows: merged_rows,
        total:
          enrich_amount(
            current_section.total,
            comp_total
          )
    }
  end

  defp merge_tree(rows, comp_map) do
    Enum.map(rows, fn node ->
      comp_node = Map.get(comp_map, node.account_id)

      comp_amount =
        if comp_node, do: ReportComponents.node_own_amount(comp_node), else: Decimal.new(0)

      comp_children_total = if comp_node, do: comp_node[:children_total], else: nil

      merged_children = merge_tree(Map.get(node, :children, []), comp_map)

      node
      |> Map.put(:children, merged_children)
      |> Map.put(:comp_amount, comp_amount)
      |> Map.put(
        :comp_children_total,
        comp_children_total || Decimal.new(0)
      )
    end)
  end

  defp flatten_to_map(rows) do
    Enum.reduce(rows, %{}, fn node, acc ->
      acc = Map.put(acc, node.account_id, node)

      Map.get(node, :children, [])
      |> flatten_to_map()
      |> Map.merge(acc)
    end)
  end

  defp enrich_amount(current, comp) do
    current = current || Decimal.new(0)
    comp = comp || Decimal.new(0)
    dollar_change = Decimal.sub(current, comp)

    pct_change =
      if Decimal.eq?(comp, 0) do
        nil
      else
        comp
        |> then(&Decimal.div(dollar_change, &1))
        |> Decimal.mult(100)
        |> Decimal.round(1)
      end

    %{current: current, comp: comp, dollar_change: dollar_change, pct_change: pct_change}
  end

  defp date_to_string(nil), do: nil
  defp date_to_string(%Date{} = d), do: Date.to_iso8601(d)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Render

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200" id="financial-reports" phx-hook="DownloadUrl">
      <%!-- Header --%>
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between gap-4">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Financial Reports</h1>
            <ReportComponents.report_tabs active={:profit_and_loss} preset={ReportPeriod.preset_to_param(@report_period_preset)} method={Atom.to_string(@accounting_method)} />
          </div>
        </div>
      </div>

      <%!-- Controls Bar --%>
      <FilterPanel.filter_panel id="profit-and-loss-report-filters" label="Report Controls">
        <div class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4">
          <%!-- Period Preset (Searchable) --%>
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

          <%!-- Date Range Picker --%>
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

          <%!-- Compare To --%>
          <div class="min-w-[200px]">
            <label class="block text-xs font-medium text-base-content/60 mb-1">Compare to</label>
            <.live_component
              module={SearchableSelect}
              id="comparison-select"
              name="comparison"
              value={ReportPeriod.comparison_to_param(@comparison_mode) || "none"}
              options={comparison_options()}
              placeholder="Select comparison..."
              on_select="comparison_selected"
              allow_clear={false}
            />
          </div>

          <%!-- Dimension Filters --%>
          <DimensionFilterComponent.dimension_filter
            classes={@classes}
            locations={@locations}
            selected_class={@dimension_class}
            selected_location={@dimension_location}
          />
        </div>
      </FilterPanel.filter_panel>

      <%!-- Report Body --%>
      <div class="flex-1 overflow-y-auto p-6">
        <.pnl_report
          report={@pnl_report}
          company_name={@tenant.name}
          start_date={@start_date}
          end_date={@end_date}
          accounting_method={@accounting_method}
          collapsed_sections={@collapsed_sections}
          collapsed_accounts={@collapsed_accounts}
          comparison_mode={@comparison_mode}
          comparison_report={@comparison_report}
          comparison_start_date={@comparison_start_date}
          comparison_end_date={@comparison_end_date}
        />
      </div>
    </div>
    """
  end

  # P&L Report Component

  attr(:report, :map)
  attr(:company_name, :string)
  attr(:start_date, :any)
  attr(:end_date, :any)
  attr(:accounting_method, :atom)
  attr(:collapsed_sections, :any)
  attr(:collapsed_accounts, :any)
  attr(:comparison_mode, :atom, default: :none)
  attr(:comparison_report, :map, default: nil)
  attr(:comparison_start_date, :any, default: nil)
  attr(:comparison_end_date, :any, default: nil)

  defp pnl_report(%{report: nil} = assigns) do
    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg p-8 text-sm text-base-content/60">
      Select a date range to view the Profit & Loss report.
    </div>
    """
  end

  defp pnl_report(assigns) do
    comparing = assigns.comparison_mode != :none and assigns.comparison_report != nil

    # When comparing, merge each section with comparison data
    {income, cogs, expenses, other_income, other_expenses, gross_profit, net_operating_income,
     net_other_income, net_income} =
      if comparing do
        comp = assigns.comparison_report

        {
          merge_section(assigns.report.income, comp.income),
          merge_section(assigns.report.cogs, comp.cogs),
          merge_section(assigns.report.expenses, comp.expenses),
          merge_section(assigns.report.other_income, comp.other_income),
          merge_section(assigns.report.other_expenses, comp.other_expenses),
          enrich_amount(assigns.report.gross_profit, comp.gross_profit),
          enrich_amount(assigns.report.net_operating_income, comp.net_operating_income),
          enrich_amount(assigns.report.net_other_income, comp.net_other_income),
          enrich_amount(assigns.report.net_income, comp.net_income)
        }
      else
        {
          assigns.report.income,
          assigns.report.cogs,
          assigns.report.expenses,
          assigns.report.other_income,
          assigns.report.other_expenses,
          assigns.report.gross_profit,
          assigns.report.net_operating_income,
          assigns.report.net_other_income,
          assigns.report.net_income
        }
      end

    assigns =
      assigns
      |> assign(:comparing, comparing)
      |> assign(:income, income)
      |> assign(:cogs, cogs)
      |> assign(:expenses, expenses)
      |> assign(:other_income, other_income)
      |> assign(:other_expenses, other_expenses)
      |> assign(:gross_profit, gross_profit)
      |> assign(:net_operating_income, net_operating_income)
      |> assign(:net_other_income, net_other_income)
      |> assign(:net_income, net_income)

    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
      <%!-- Report Header --%>
      <div class="px-6 py-4 border-b border-neutral relative">
        <div class="text-center">
          <h2 class="text-lg font-bold text-base-content">Profit & Loss</h2>
          <p class="text-sm text-base-content/70 mt-0.5">{@company_name}</p>
          <p class="text-sm text-base-content/60 mt-0.5">
            {format_date_range(@start_date, @end_date)}
            <%= if @comparing do %>
              <span class="ml-1">vs. {format_date_range(@comparison_start_date, @comparison_end_date)}</span>
            <% end %>
            <span class="ml-2 text-xs px-2 py-0.5 rounded-full bg-base-200">
              {if @accounting_method == :cash, do: "Cash Basis", else: "Accrual Basis"}
            </span>
          </p>
        </div>
        <div class="mt-4 flex flex-wrap items-center justify-center gap-2 lg:absolute lg:right-6 lg:top-4 lg:mt-0 lg:justify-end lg:gap-3">
          <button
            id="pnl-export-csv"
            phx-click="export_pnl_csv"
            class="flex shrink-0 items-center gap-2 whitespace-nowrap rounded-full bg-base-200 px-3 py-1.5 text-sm font-medium text-base-content transition-colors hover:bg-base-300"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" />
            Export CSV
          </button>
          <button
            id="pnl-export-pdf"
            phx-click="export_pnl_pdf"
            class="flex shrink-0 items-center gap-2 whitespace-nowrap rounded-full bg-base-200 px-3 py-1.5 text-sm font-medium text-base-content transition-colors hover:bg-base-300"
          >
            <.icon name="hero-document-arrow-down" class="size-4" />
            Export PDF
          </button>
        </div>
      </div>

      <%!-- Report Table --%>
      <table class="w-full text-sm">
        <thead>
          <tr class="border-b border-neutral bg-base-200/50">
            <th class="px-6 py-2 text-left font-medium text-base-content/70">Account</th>
            <th class="px-6 py-2 text-right font-medium text-base-content/70 w-36">Total</th>
            <%= if @comparing do %>
              <th class="px-6 py-2 text-right font-medium text-base-content/70 w-36">Prior Period</th>
              <th class="px-6 py-2 text-right font-medium text-base-content/70 w-32">$ Change</th>
              <th class="px-6 py-2 text-right font-medium text-base-content/70 w-28">% Change</th>
            <% end %>
          </tr>
        </thead>
        <tbody>
          <%!-- Income Section --%>
          <.report_section
            title="Income"
            section_key={:income}
            rows={@income.rows}
            total={@income.total}
            collapsed_sections={@collapsed_sections}
            collapsed_accounts={@collapsed_accounts}
            comparing={@comparing}
            favorable={:positive}
          />

          <%!-- COGS Section --%>
          <%= if not Enum.empty?(@cogs.rows) do %>
            <.report_section
              title="Cost of Goods Sold"
              section_key={:cogs}
              rows={@cogs.rows}
              total={@cogs.total}
              collapsed_sections={@collapsed_sections}
              collapsed_accounts={@collapsed_accounts}
              comparing={@comparing}
              favorable={:negative}
            />
          <% end %>

          <%!-- Gross Profit --%>
          <.subtotal_row label="Gross Profit" amount={@gross_profit} comparing={@comparing} favorable={:positive} />

          <%!-- Expenses Section --%>
          <.report_section
            title="Expenses"
            section_key={:expenses}
            rows={@expenses.rows}
            total={@expenses.total}
            collapsed_sections={@collapsed_sections}
            collapsed_accounts={@collapsed_accounts}
            comparing={@comparing}
            favorable={:negative}
          />

          <%!-- Net Operating Income --%>
          <.subtotal_row label="Net Operating Income" amount={@net_operating_income} comparing={@comparing} favorable={:positive} />

          <%!-- Other Income --%>
          <%= if not Enum.empty?(@other_income.rows) do %>
            <.report_section
              title="Other Income"
              section_key={:other_income}
              rows={@other_income.rows}
              total={@other_income.total}
              collapsed_sections={@collapsed_sections}
              collapsed_accounts={@collapsed_accounts}
              comparing={@comparing}
              favorable={:positive}
            />
          <% end %>

          <%!-- Other Expenses --%>
          <%= if not Enum.empty?(@other_expenses.rows) do %>
            <.report_section
              title="Other Expenses"
              section_key={:other_expenses}
              rows={@other_expenses.rows}
              total={@other_expenses.total}
              collapsed_sections={@collapsed_sections}
              collapsed_accounts={@collapsed_accounts}
              comparing={@comparing}
              favorable={:negative}
            />
          <% end %>

          <%!-- Net Other Income --%>
          <%= if not Enum.empty?(@other_income.rows) or not Enum.empty?(@other_expenses.rows) do %>
            <.subtotal_row label="Net Other Income" amount={@net_other_income} comparing={@comparing} favorable={:positive} />
          <% end %>

          <%!-- Net Income --%>
          <.total_row label="Net Income" amount={@net_income} comparing={@comparing} favorable={:positive} />
        </tbody>
      </table>
    </div>
    """
  end

  # Shared Report Components

  attr(:title, :string, required: true)
  attr(:section_key, :atom, required: true)
  attr(:rows, :list, required: true)
  attr(:total, :any, required: true)
  attr(:collapsed_sections, :any, required: true)
  attr(:collapsed_accounts, :any, default: MapSet.new())
  attr(:base_depth, :integer, default: 0)
  attr(:comparing, :boolean, default: false)
  attr(:favorable, :atom, default: :positive)

  defp report_section(assigns) do
    collapsed = MapSet.member?(assigns.collapsed_sections, assigns.section_key)
    pruned_rows = ReportComponents.prune_zero_nodes(assigns.rows)

    assigns =
      assigns
      |> assign(:collapsed, collapsed)
      |> assign(:pruned_rows, pruned_rows)

    ~H"""
    <%!-- Section Header --%>
    <tr
      class="cursor-pointer hover:bg-base-200 border-b border-neutral/30"
      phx-click="toggle_section"
      phx-value-section={@section_key}
    >
      <td class={"px-6 py-2 font-semibold text-base-content flex items-center gap-2 #{ReportComponents.indent_class(@base_depth)}"}>
        <.icon
          name={if @collapsed, do: "hero-chevron-right", else: "hero-chevron-down"}
          class="size-3.5 text-base-content/50"
        />
        {@title}
      </td>
      <td class="px-6 py-2"></td>
      <%= if @comparing do %>
        <td class="px-6 py-2"></td>
        <td class="px-6 py-2"></td>
        <td class="px-6 py-2"></td>
      <% end %>
    </tr>

    <%!-- Section Rows --%>
    <%= if not @collapsed do %>
      <%= for node <- @pruned_rows do %>
        <.account_tree_row node={node} depth={@base_depth + 1} collapsed_accounts={@collapsed_accounts} comparing={@comparing} favorable={@favorable} />
      <% end %>
      <%!-- Section Subtotal --%>
      <tr class="border-b border-neutral/50 hover:bg-base-200">
        <td class={"px-6 py-1.5 font-semibold text-base-content #{ReportComponents.indent_class(@base_depth + 1)}"}>
          Total {@title}
        </td>
        <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/30">
          {format_enriched_amount(@total, :current)}
        </td>
        <%= if @comparing do %>
          <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content/60 border-t border-neutral/30">
            {format_enriched_amount(@total, :comp)}
          </td>
          <td class={"px-6 py-1.5 text-right font-mono font-semibold border-t border-neutral/30 #{change_color(@total, @favorable)}"}>
            {format_enriched_change(@total)}
          </td>
          <td class={"px-6 py-1.5 text-right font-mono font-semibold border-t border-neutral/30 #{change_color(@total, @favorable)}"}>
            {format_enriched_pct(@total)}
          </td>
        <% end %>
      </tr>
    <% end %>
    """
  end

  attr(:node, :map, required: true)
  attr(:depth, :integer, default: 1)
  attr(:collapsed_accounts, :any, required: true)
  attr(:comparing, :boolean, default: false)
  attr(:favorable, :atom, default: :positive)

  defp account_tree_row(%{node: %{children: children}} = assigns) when children != [] do
    collapsed = MapSet.member?(assigns.collapsed_accounts, assigns.node.account_id)
    own_amount = ReportComponents.node_own_amount(assigns.node)
    show_own = not Decimal.eq?(own_amount, Decimal.new(0))

    assigns =
      assigns
      |> assign(:collapsed, collapsed)
      |> assign(:own_amount, own_amount)
      |> assign(:show_own, show_own)

    ~H"""
    <%!-- Parent account header --%>
    <tr
      class="cursor-pointer border-b border-neutral/20 hover:bg-base-200"
      phx-click="toggle_account"
      phx-value-account-id={@node.account_id}
    >
      <td class={"px-6 py-1.5 text-base-content font-semibold #{ReportComponents.indent_class(@depth)} flex items-center gap-1.5"}>
        <.icon
          name={if @collapsed, do: "hero-chevron-right", else: "hero-chevron-down"}
          class="size-3 text-base-content/40"
        />
        {@node.display_name || @node.account_name}
      </td>
      <td class="px-6 py-1.5 text-right font-mono text-base-content">
        <%= if @collapsed do %>
          {format_amount(@node.children_total)}
        <% end %>
      </td>
      <%= if @comparing do %>
        <td class="px-6 py-1.5 text-right font-mono text-base-content/60">
          <%= if @collapsed do %>
            {format_amount(Map.get(@node, :comp_children_total, Decimal.new(0)))}
          <% end %>
        </td>
        <td class="px-6 py-1.5"></td>
        <td class="px-6 py-1.5"></td>
      <% end %>
    </tr>
    <%!-- Children + subtotal when expanded --%>
    <%= if not @collapsed do %>
      <%= if @show_own do %>
        <tr class="border-b border-neutral/20 hover:bg-base-200">
          <td class={"px-6 py-1.5 text-base-content #{ReportComponents.indent_class(@depth + 1)} flex items-center gap-1.5"}>
            <span class="size-3 shrink-0"></span>
            {@node.display_name || @node.account_name}
          </td>
          <td class="px-6 py-1.5 text-right font-mono text-base-content">
            {format_amount(@own_amount)}
          </td>
          <%= if @comparing do %>
            <.comparison_cells
              current={@own_amount}
              comp={Map.get(@node, :comp_amount, Decimal.new(0))}
              favorable={@favorable}
            />
          <% end %>
        </tr>
      <% end %>
      <%= for child <- @node.children do %>
        <.account_tree_row node={child} depth={@depth + 1} collapsed_accounts={@collapsed_accounts} comparing={@comparing} favorable={@favorable} />
      <% end %>
      <%!-- "Total for X" subtotal row --%>
      <tr class="border-b border-neutral/30 hover:bg-base-200">
        <td class={"px-6 py-1.5 font-semibold text-base-content #{ReportComponents.indent_class(@depth)} flex items-center gap-1.5"}>
          <span class="size-3 shrink-0"></span>
          Total for {@node.display_name || @node.account_name}
        </td>
        <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/20">
          {format_amount(@node.children_total)}
        </td>
        <%= if @comparing do %>
          <.comparison_cells
            current={@node.children_total}
            comp={Map.get(@node, :comp_children_total, Decimal.new(0))}
            favorable={@favorable}
            bold={true}
          />
        <% end %>
      </tr>
    <% end %>
    """
  end

  defp account_tree_row(assigns) do
    ~H"""
    <tr class="border-b border-neutral/20 hover:bg-base-200">
      <td class={"px-6 py-1.5 text-base-content #{ReportComponents.indent_class(@depth)} flex items-center gap-1.5"}>
        <span class="size-3 shrink-0"></span>
        {@node.display_name || @node.account_name}
      </td>
      <td class="px-6 py-1.5 text-right font-mono text-base-content">
        {format_amount(Map.get(@node, :amount, Map.get(@node, :balance, Decimal.new(0))))}
      </td>
      <%= if @comparing do %>
        <.comparison_cells
          current={Map.get(@node, :amount, Map.get(@node, :balance, Decimal.new(0)))}
          comp={Map.get(@node, :comp_amount, Decimal.new(0))}
          favorable={@favorable}
        />
      <% end %>
    </tr>
    """
  end

  attr(:label, :string, required: true)
  attr(:amount, :any, required: true)
  attr(:comparing, :boolean, default: false)
  attr(:favorable, :atom, default: :positive)

  defp subtotal_row(assigns) do
    ~H"""
    <tr class="bg-base-200/40 border-b border-neutral/50 hover:bg-base-200">
      <td class="px-6 py-1.5 font-semibold text-base-content">{@label}</td>
      <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/30">
        {format_enriched_amount(@amount, :current)}
      </td>
      <%= if @comparing do %>
        <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content/60 border-t border-neutral/30">
          {format_enriched_amount(@amount, :comp)}
        </td>
        <td class={"px-6 py-1.5 text-right font-mono font-semibold border-t border-neutral/30 #{change_color(@amount, @favorable)}"}>
          {format_enriched_change(@amount)}
        </td>
        <td class={"px-6 py-1.5 text-right font-mono font-semibold border-t border-neutral/30 #{change_color(@amount, @favorable)}"}>
          {format_enriched_pct(@amount)}
        </td>
      <% end %>
    </tr>
    """
  end

  attr(:label, :string, required: true)
  attr(:amount, :any, required: true)
  attr(:comparing, :boolean, default: false)
  attr(:favorable, :atom, default: :positive)

  defp total_row(assigns) do
    ~H"""
    <tr class="bg-base-200/60 border-b border-neutral hover:bg-base-200">
      <td class="px-6 py-1.5 font-bold text-base-content">{@label}</td>
      <td class="px-6 py-1.5 text-right font-mono font-bold text-base-content border-t-2 border-neutral">
        {format_enriched_amount(@amount, :current)}
      </td>
      <%= if @comparing do %>
        <td class="px-6 py-1.5 text-right font-mono font-bold text-base-content/60 border-t-2 border-neutral">
          {format_enriched_amount(@amount, :comp)}
        </td>
        <td class={"px-6 py-1.5 text-right font-mono font-bold border-t-2 border-neutral #{change_color(@amount, @favorable)}"}>
          {format_enriched_change(@amount)}
        </td>
        <td class={"px-6 py-1.5 text-right font-mono font-bold border-t-2 border-neutral #{change_color(@amount, @favorable)}"}>
          {format_enriched_pct(@amount)}
        </td>
      <% end %>
    </tr>
    """
  end

  # Comparison cell component — renders the 3 extra columns for a single row
  attr(:current, :any, required: true)
  attr(:comp, :any, required: true)
  attr(:favorable, :atom, required: true)
  attr(:bold, :boolean, default: false)

  defp comparison_cells(assigns) do
    enriched = enrich_amount(assigns.current, assigns.comp)
    assigns = assign(assigns, :enriched, enriched)

    ~H"""
    <td class={"px-6 py-1.5 text-right font-mono text-base-content/60 #{if @bold, do: "font-semibold border-t border-neutral/20"}"}>
      {format_amount(@comp)}
    </td>
    <td class={"px-6 py-1.5 text-right font-mono #{if @bold, do: "font-semibold border-t border-neutral/20"} #{change_color(@enriched, @favorable)}"}>
      {format_enriched_change(@enriched)}
    </td>
    <td class={"px-6 py-1.5 text-right font-mono #{if @bold, do: "font-semibold border-t border-neutral/20"} #{change_color(@enriched, @favorable)}"}>
      {format_enriched_pct(@enriched)}
    </td>
    """
  end

  # Helpers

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
        "#{start_month} - #{end_month}, #{start_date.year}"
    end
  end

  # Enriched amount formatters — handle both plain Decimals (no comparison) and enriched maps

  defp format_enriched_amount(%{current: amount}, :current),
    do: format_amount(amount)

  defp format_enriched_amount(%{comp: amount}, :comp), do: format_amount(amount)
  defp format_enriched_amount(amount, :current), do: format_amount(amount)
  defp format_enriched_amount(_, :comp), do: ""

  defp format_enriched_change(%{dollar_change: change}) do
    formatted = format_amount(Decimal.abs(change))

    cond do
      Decimal.gt?(change, 0) -> "+#{formatted}"
      Decimal.lt?(change, 0) -> "-#{formatted}"
      true -> formatted
    end
  end

  defp format_enriched_change(_), do: ""

  defp format_enriched_pct(%{pct_change: nil}), do: "\u2014"

  defp format_enriched_pct(%{pct_change: pct}) do
    abs_pct = Decimal.abs(pct) |> Decimal.round(1) |> Decimal.to_string()

    cond do
      Decimal.gt?(pct, 0) -> "+#{abs_pct}%"
      Decimal.lt?(pct, 0) -> "-#{abs_pct}%"
      true -> "#{abs_pct}%"
    end
  end

  defp format_enriched_pct(_), do: ""

  # Color logic: green for favorable changes, red for unfavorable
  # :positive means increases are good (revenue, income)
  # :negative means decreases are good (expenses, COGS)
  defp change_color(%{dollar_change: change}, favorable) do
    cond do
      Decimal.eq?(change, 0) -> "text-base-content"
      Decimal.gt?(change, 0) and favorable == :positive -> "text-success"
      Decimal.gt?(change, 0) and favorable == :negative -> "text-error"
      Decimal.lt?(change, 0) and favorable == :positive -> "text-error"
      Decimal.lt?(change, 0) and favorable == :negative -> "text-success"
      true -> "text-base-content"
    end
  end

  defp change_color(_, _), do: "text-base-content"

  defp comparison_options do
    ReportPeriod.comparison_modes()
    |> Enum.map(fn mode ->
      %{
        id: ReportPeriod.comparison_to_param(mode) || "none",
        name: ReportPeriod.comparison_label(mode)
      }
    end)
  end
end

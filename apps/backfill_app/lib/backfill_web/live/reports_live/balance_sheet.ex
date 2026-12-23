# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.BalanceSheet do
  @moduledoc """
  Balance Sheet report page.

  Provides as-of date presets, accrual basis, hierarchical sections,
  and CSV/PDF export.
  """
  use BackfillWeb, :live_view

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Ledger.Reports.BalanceSheet, as: BalanceSheetReport
  alias Backfill.Ledger.Reports.DimensionFilter
  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias Backfill.Ledger.Reports.ReportPeriod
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
      |> assign(:page_title, "Balance Sheet")
      |> assign(:report_period_preset, :this_month)
      |> assign(:as_of_date, nil)
      |> assign(:accounting_method, :accrual)
      |> assign(:balance_sheet_report, nil)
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
    dimensions = DimensionFilter.extract_dimension_params(params)
    today = Date.utc_today()

    socket =
      socket
      |> ReportComponents.assign_accounting_method(params)
      |> assign(:report_period_preset, preset)
      |> assign(:dimension_class, dimensions["class"])
      |> assign(:dimension_location, dimensions["location"])
      |> compute_dates(preset, params, today)
      |> ReportComponents.load_totals([balance_sheet_report: nil], &load_report/1)

    {:noreply, socket}
  end

  defp compute_dates(socket, :custom, params, _today) do
    as_of = ReportPeriod.parse_date(params["as_of"])
    assign(socket, :as_of_date, as_of)
  end

  defp compute_dates(socket, preset, _params, today) do
    as_of = ReportPeriod.as_of_date_for(preset, today)
    assign(socket, :as_of_date, as_of)
  end

  # Event Handlers

  @impl true
  def handle_event("preset_change", %{"preset" => preset_str}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/balance-sheet?#{params}")}
  end

  @impl true
  def handle_event("method_change", %{"method" => method}, socket) do
    params = build_url_params(socket, %{method: method})
    {:noreply, push_patch(socket, to: ~p"/reports/balance-sheet?#{params}")}
  end

  @impl true
  def handle_event("date_change", params, socket) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        as_of: params["as_of_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/balance-sheet?#{url_params}")}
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
  def handle_event("export_balance_sheet_csv", _, socket) do
    report = socket.assigns.balance_sheet_report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant
      {:ok, export_id, file_name} = ReportExport.export_balance_sheet(tenant, report)
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      {:noreply,
       socket
       |> push_event("download_url", %{url: download_url})
       |> put_flash(:success, "CSV exported")}
    end
  end

  @impl true
  def handle_event("export_balance_sheet_pdf", _, socket) do
    report = socket.assigns.balance_sheet_report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant

      case ReportExport.export_balance_sheet_pdf(tenant, report, company_name: tenant.name || "") do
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
    {:noreply, push_patch(socket, to: ~p"/reports/balance-sheet?#{params}")}
  end

  @impl true
  def handle_info({"dimension_class_selected", %{id: value}}, socket) do
    params = build_url_params(socket, %{dimension_class: value})
    {:noreply, push_patch(socket, to: ~p"/reports/balance-sheet?#{params}")}
  end

  @impl true
  def handle_info({"dimension_location_selected", %{id: value}}, socket) do
    params = build_url_params(socket, %{dimension_location: value})
    {:noreply, push_patch(socket, to: ~p"/reports/balance-sheet?#{params}")}
  end

  # Data loading

  defp load_report(socket) do
    case socket.assigns.as_of_date do
      %Date{} = as_of_date ->
        dimensions = ReportComponents.build_dimensions(socket.assigns)

        report =
          BalanceSheetReport.generate(
            socket.assigns.tenant.id,
            as_of_date,
            assert_balanced?: false,
            accounting_method: socket.assigns.accounting_method,
            dimensions: dimensions
          )

        assign(socket, :balance_sheet_report, report)

      _ ->
        assign(socket, :balance_sheet_report, nil)
    end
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
        maybe_put(
          base,
          :as_of,
          Map.get(overrides, :as_of, date_to_string(socket.assigns.as_of_date))
        )
      else
        base
      end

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
            <ReportComponents.report_tabs active={:balance_sheet} preset={ReportPeriod.preset_to_param(@report_period_preset)} method={Atom.to_string(@accounting_method)} />
          </div>
        </div>
      </div>

      <%!-- Controls Bar --%>
      <FilterPanel.filter_panel id="balance-sheet-report-filters" label="Report Controls">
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

          <%!-- As-of Date --%>
          <form phx-change="date_change" class="flex items-end gap-3">
            <div class="min-w-[140px]">
              <label class="block text-xs font-medium text-base-content/60 mb-1">As of</label>
              <input
                type="date"
                name="as_of_date"
                aria-label="Balance sheet as-of date"
                value={date_to_string(@as_of_date)}
                class="input input-sm input-bordered w-full"
              />
            </div>
          </form>

          <ReportComponents.accounting_method_notice />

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
        <ReportComponents.currency_notice entry_count={@currency_notice} />
        <.balance_sheet_report
          :if={!@currency_notice}
          report={@balance_sheet_report}
          company_name={@tenant.name}
          as_of_date={@as_of_date}
          accounting_method={@accounting_method}
          collapsed_sections={@collapsed_sections}
          collapsed_accounts={@collapsed_accounts}
        />
      </div>
    </div>
    """
  end

  # Balance Sheet Report Component

  attr(:report, :map)
  attr(:company_name, :string)
  attr(:as_of_date, :any)
  attr(:accounting_method, :atom)
  attr(:collapsed_sections, :any)
  attr(:collapsed_accounts, :any)

  defp balance_sheet_report(%{report: nil} = assigns) do
    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg p-8 text-sm text-base-content/60">
      Select a date to view the Balance Sheet.
    </div>
    """
  end

  defp balance_sheet_report(assigns) do
    report = assigns.report
    as = report.asset_sections
    ls = report.liability_sections
    eq = Map.delete(report.equity_sections, :net_income)

    assigns =
      assigns
      |> assign(
        :current_asset_sections,
        bs_filter_sections(as, [:bank, :accounts_receivable, :other_current_asset])
      )
      |> assign(
        :current_asset_total,
        bs_sum_sections(as, [:bank, :accounts_receivable, :other_current_asset])
      )
      |> assign(:fixed_asset_rows, bs_section_rows(as, :fixed_asset))
      |> assign(:fixed_asset_total, bs_sum_sections(as, [:fixed_asset]))
      |> assign(:other_asset_rows, bs_section_rows(as, :other_asset))
      |> assign(:other_asset_total, bs_sum_sections(as, [:other_asset]))
      |> assign(
        :current_liability_sections,
        bs_filter_sections(ls, [:accounts_payable, :credit_card, :other_current_liability])
      )
      |> assign(
        :current_liability_total,
        bs_sum_sections(ls, [:accounts_payable, :credit_card, :other_current_liability])
      )
      |> assign(:long_term_rows, bs_section_rows(ls, :long_term_liability))
      |> assign(:long_term_total, bs_sum_sections(ls, [:long_term_liability]))
      |> assign(:equity_rows, eq |> bs_merge_equity_rows() |> ReportComponents.prune_zero_nodes())

    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
      <div class="px-6 py-4 border-b border-neutral relative">
        <div class="text-center">
          <h2 class="text-lg font-bold text-base-content">Balance Sheet</h2>
          <p class="text-sm text-base-content/70 mt-0.5">{@company_name}</p>
          <p class="text-sm text-base-content/60 mt-0.5">
            As of {format_date(@as_of_date)}
            <span class="ml-2 text-xs px-2 py-0.5 rounded-full bg-base-200">
              {if @accounting_method == :cash, do: "Cash Basis", else: "Accrual Basis"}
            </span>
          </p>
        </div>
        <div class="mt-4 flex flex-wrap items-center justify-center gap-2 lg:absolute lg:right-6 lg:top-4 lg:mt-0 lg:justify-end lg:gap-3">
          <%= if @report.balanced? do %>
            <span class="inline-flex shrink-0 items-center gap-1.5 rounded-lg bg-success/10 px-2.5 py-1 text-sm font-medium text-success">
              <.icon name="hero-check-circle" class="size-4" />
              Balanced
            </span>
          <% else %>
            <span class="inline-flex shrink-0 items-center gap-1.5 rounded-lg bg-warning/10 px-2.5 py-1 text-sm font-medium text-warning">
              <.icon name="hero-exclamation-triangle" class="size-4" />
              Unbalanced
            </span>
          <% end %>
          <button
            id="balance-sheet-export-csv"
            phx-click="export_balance_sheet_csv"
            class="flex shrink-0 items-center gap-2 whitespace-nowrap rounded-full bg-base-200 px-3 py-1.5 text-sm font-medium text-base-content transition-colors hover:bg-base-300"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" />
            Export CSV
          </button>
          <button
            id="balance-sheet-export-pdf"
            phx-click="export_balance_sheet_pdf"
            class="flex shrink-0 items-center gap-2 whitespace-nowrap rounded-full bg-base-200 px-3 py-1.5 text-sm font-medium text-base-content transition-colors hover:bg-base-300"
          >
            <.icon name="hero-document-arrow-down" class="size-4" />
            Export PDF
          </button>
        </div>
      </div>

      <table class="w-full text-sm">
        <thead>
          <tr class="border-b border-neutral bg-base-200/50">
            <th class="px-6 py-2 text-left font-medium text-base-content/70">Account</th>
            <th class="px-6 py-2 text-right font-medium text-base-content/70 w-36">Balance</th>
          </tr>
        </thead>
        <tbody>
          <%!-- ASSETS --%>
          <.bs_header section_key={:assets} collapsed_sections={@collapsed_sections}>
            Assets
          </.bs_header>
          <%= if not bs_collapsed?(:assets, @collapsed_sections) do %>
            <%!-- Current Assets --%>
            <%= if @current_asset_sections != [] do %>
              <.bs_group_header
                section_key={:current_assets}
                total={@current_asset_total}
                collapsed_sections={@collapsed_sections}
              >
                Current Assets
              </.bs_group_header>
              <%= if not bs_collapsed?(:current_assets, @collapsed_sections) do %>
                <%= for {key, section} <- @current_asset_sections do %>
                  <.report_section
                    title={humanize_section(key)}
                    section_key={key}
                    rows={section.rows}
                    total={section.total}
                    collapsed_sections={@collapsed_sections}
                    collapsed_accounts={@collapsed_accounts}
                    base_depth={1}
                  />
                <% end %>
              <% end %>
              <.bs_subtotal_row label="Total Current Assets" amount={@current_asset_total} depth={1} />
            <% end %>

            <%!-- Fixed Assets --%>
            <%= if @fixed_asset_rows != [] do %>
              <.report_section
                title="Fixed Assets"
                section_key={:fixed_assets}
                rows={@fixed_asset_rows}
                total={@fixed_asset_total}
                collapsed_sections={@collapsed_sections}
                collapsed_accounts={@collapsed_accounts}
              />
            <% end %>

            <%!-- Other Assets --%>
            <%= if @other_asset_rows != [] do %>
              <.report_section
                title="Other Assets"
                section_key={:other_assets}
                rows={@other_asset_rows}
                total={@other_asset_total}
                collapsed_sections={@collapsed_sections}
                collapsed_accounts={@collapsed_accounts}
              />
            <% end %>
          <% end %>
          <.total_row label="Total Assets" amount={@report.total_assets} />

          <%!-- LIABILITIES AND EQUITY --%>
          <.bs_header section_key={:liabilities_and_equity} collapsed_sections={@collapsed_sections}>
            Liabilities and Equity
          </.bs_header>
          <%= if not bs_collapsed?(:liabilities_and_equity, @collapsed_sections) do %>
            <%!-- Liabilities --%>
            <.bs_group_header
              section_key={:liabilities}
              total={@report.total_liabilities}
              collapsed_sections={@collapsed_sections}
            >
              Liabilities
            </.bs_group_header>
            <%= if not bs_collapsed?(:liabilities, @collapsed_sections) do %>
              <%!-- Current Liabilities --%>
              <%= if @current_liability_sections != [] do %>
                <.bs_group_header
                  section_key={:current_liabilities}
                  total={@current_liability_total}
                  collapsed_sections={@collapsed_sections}
                  depth={1}
                >
                  Current Liabilities
                </.bs_group_header>
                <%= if not bs_collapsed?(:current_liabilities, @collapsed_sections) do %>
                  <%= for {key, section} <- @current_liability_sections do %>
                    <.report_section
                      title={humanize_section(key)}
                      section_key={key}
                      rows={section.rows}
                      total={section.total}
                      collapsed_sections={@collapsed_sections}
                      collapsed_accounts={@collapsed_accounts}
                      base_depth={2}
                    />
                  <% end %>
                <% end %>
                <.bs_subtotal_row label="Total Current Liabilities" amount={@current_liability_total} depth={2} />
              <% end %>

              <%!-- Long-Term Liabilities --%>
              <%= if @long_term_rows != [] do %>
                <.report_section
                  title="Long-Term Liabilities"
                  section_key={:long_term_liabilities}
                  rows={@long_term_rows}
                  total={@long_term_total}
                  collapsed_sections={@collapsed_sections}
                  collapsed_accounts={@collapsed_accounts}
                  base_depth={1}
                />
              <% end %>
            <% end %>
            <.total_row label="Total Liabilities" amount={@report.total_liabilities} />

            <%!-- Equity --%>
            <.bs_group_header
              section_key={:equity}
              total={@report.total_equity}
              collapsed_sections={@collapsed_sections}
            >
              Equity
            </.bs_group_header>
            <%= if not bs_collapsed?(:equity, @collapsed_sections) do %>
              <%= for node <- @equity_rows do %>
                <.account_tree_row node={node} depth={1} collapsed_accounts={@collapsed_accounts} />
              <% end %>
              <%= for row <- BalanceSheetReport.earnings_rows(@report) do %>
                <tr class="border-b border-neutral/20">
                  <td class="px-6 py-1.5 pl-10 text-base-content">{row.account_name}</td>
                  <td class="px-6 py-1.5 text-right font-mono text-base-content">
                    {format_amount(row.balance)}
                  </td>
                </tr>
              <% end %>
            <% end %>
            <.total_row label="Total Equity" amount={@report.total_equity} />
          <% end %>
          <.total_row
            label="Total Liabilities and Equity"
            amount={Decimal.add(@report.total_liabilities, @report.total_equity)}
          />
        </tbody>
      </table>
    </div>
    """
  end

  # Balance Sheet components

  slot(:inner_block, required: true)
  attr(:section_key, :atom, required: true)
  attr(:collapsed_sections, :any, required: true)

  defp bs_header(assigns) do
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
        {render_slot(@inner_block)}
      </td>
    </tr>
    """
  end

  slot(:inner_block, required: true)
  attr(:section_key, :atom, required: true)
  attr(:total, :any, required: true)
  attr(:collapsed_sections, :any, required: true)
  attr(:depth, :integer, default: 0)

  defp bs_group_header(assigns) do
    collapsed = MapSet.member?(assigns.collapsed_sections, assigns.section_key)
    assigns = assign(assigns, :collapsed, collapsed)

    ~H"""
    <tr
      class="cursor-pointer hover:bg-base-200 border-b border-neutral/30"
      phx-click="toggle_section"
      phx-value-section={@section_key}
    >
      <td class={"px-6 py-2 font-bold text-base-content flex items-center gap-1.5 #{ReportComponents.indent_class(@depth)}"}>
        <.icon
          name={if @collapsed, do: "hero-chevron-right", else: "hero-chevron-down"}
          class="size-3.5 text-base-content/50"
        />
        {render_slot(@inner_block)}
      </td>
      <td class="px-6 py-2"></td>
    </tr>
    """
  end

  attr(:label, :string, required: true)
  attr(:amount, :any, required: true)
  attr(:depth, :integer, default: 0)

  defp bs_subtotal_row(assigns) do
    ~H"""
    <tr class="border-b border-neutral/50 hover:bg-base-200">
      <td class={"px-6 py-1.5 font-semibold text-base-content #{ReportComponents.indent_class(@depth)}"}>
        {@label}
      </td>
      <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/30">
        {format_amount(@amount)}
      </td>
    </tr>
    """
  end

  defp bs_collapsed?(section_key, collapsed_sections) do
    MapSet.member?(collapsed_sections, section_key)
  end

  defp bs_filter_sections(sections, keys) do
    Enum.flat_map(keys, fn key ->
      case Map.get(sections, key) do
        %{rows: rows, total: total} = section ->
          if rows != [] or not Decimal.eq?(total, Decimal.new(0)), do: [{key, section}], else: []

        _ ->
          []
      end
    end)
  end

  defp bs_sum_sections(sections, keys) do
    Enum.reduce(keys, Decimal.new(0), fn key, acc ->
      case Map.get(sections, key) do
        %{total: total} -> Decimal.add(acc, total)
        _ -> acc
      end
    end)
  end

  defp bs_section_rows(sections, key) do
    case Map.get(sections, key) do
      %{rows: rows} -> rows
      _ -> []
    end
  end

  defp bs_merge_equity_rows(equity_sections) do
    [:opening_balance, :owner_equity, :retained_earnings]
    |> Enum.flat_map(fn key ->
      case Map.get(equity_sections, key) do
        %{rows: rows} -> rows
        _ -> []
      end
    end)
  end

  # Shared Report Components

  attr(:title, :string, required: true)
  attr(:section_key, :atom, required: true)
  attr(:rows, :list, required: true)
  attr(:total, :any, required: true)
  attr(:collapsed_sections, :any, required: true)
  attr(:collapsed_accounts, :any, default: MapSet.new())
  attr(:base_depth, :integer, default: 0)

  defp report_section(assigns) do
    collapsed = MapSet.member?(assigns.collapsed_sections, assigns.section_key)
    pruned_rows = ReportComponents.prune_zero_nodes(assigns.rows)

    assigns =
      assigns
      |> assign(:collapsed, collapsed)
      |> assign(:pruned_rows, pruned_rows)

    ~H"""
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
    </tr>

    <%= if not @collapsed do %>
      <%= for node <- @pruned_rows do %>
        <.account_tree_row node={node} depth={@base_depth + 1} collapsed_accounts={@collapsed_accounts} />
      <% end %>
      <tr class="border-b border-neutral/50 hover:bg-base-200">
        <td class={"px-6 py-1.5 font-semibold text-base-content #{ReportComponents.indent_class(@base_depth + 1)}"}>
          Total {@title}
        </td>
        <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/30">
          {format_amount(@total)}
        </td>
      </tr>
    <% end %>
    """
  end

  attr(:node, :map, required: true)
  attr(:depth, :integer, default: 1)
  attr(:collapsed_accounts, :any, required: true)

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
    </tr>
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
        </tr>
      <% end %>
      <%= for child <- @node.children do %>
        <.account_tree_row node={child} depth={@depth + 1} collapsed_accounts={@collapsed_accounts} />
      <% end %>
      <tr class="border-b border-neutral/30 hover:bg-base-200">
        <td class={"px-6 py-1.5 font-semibold text-base-content #{ReportComponents.indent_class(@depth)} flex items-center gap-1.5"}>
          <span class="size-3 shrink-0"></span>
          Total for {@node.display_name || @node.account_name}
        </td>
        <td class="px-6 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/20">
          {format_amount(@node.children_total)}
        </td>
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

  # Helpers

  defp format_amount(%Decimal{} = amount) do
    amount
    |> Decimal.round(2)
    |> CldrNumber.to_string!(format: :standard, fractional_digits: 2)
  end

  defp format_amount(_), do: "0.00"

  defp format_date(nil), do: "-"
  defp format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d, %Y")

  defp humanize_section(:bank), do: "Bank"
  defp humanize_section(:accounts_receivable), do: "Accounts Receivable"
  defp humanize_section(:other_current_asset), do: "Other Current Assets"
  defp humanize_section(:fixed_asset), do: "Fixed Assets"
  defp humanize_section(:other_asset), do: "Other Assets"
  defp humanize_section(:accounts_payable), do: "Accounts Payable"
  defp humanize_section(:credit_card), do: "Credit Card"
  defp humanize_section(:other_current_liability), do: "Other Current Liabilities"
  defp humanize_section(:long_term_liability), do: "Long-Term Liabilities"
  defp humanize_section(:owner_equity), do: "Owner's Equity"
  defp humanize_section(:retained_earnings), do: "Retained Earnings"
  defp humanize_section(:opening_balance), do: "Opening Balance"
  defp humanize_section(:net_income), do: "Net Income"

  defp humanize_section(key),
    do: key |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()
end

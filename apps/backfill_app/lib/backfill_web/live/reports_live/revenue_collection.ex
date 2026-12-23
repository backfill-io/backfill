# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.RevenueCollection do
  @moduledoc """
  Revenue Collection report page.

  Compares expected revenue (invoices due) vs received revenue (payments)
  in a date range, grouped by customer, with collection metrics.
  """
  use BackfillWeb, :live_view

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias Backfill.Ledger.Reports.ReportPeriod
  alias Backfill.Ledger.Reports.RevenueCollection, as: RevenueReport
  alias Backfill.Ledger.Reports.UnsupportedCurrencyError
  alias BackfillWeb.Components.DateRangePicker
  alias BackfillWeb.Components.FilterPanel
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant

    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_page, :financial_reports)
      |> assign(:page_title, "Revenue Collection")
      |> assign(:report_period_preset, :this_month)
      |> assign(:start_date, nil)
      |> assign(:end_date, nil)
      |> assign(:report, nil)
      |> assign(:sort_by, :total_invoiced)
      |> assign(:sort_dir, :desc)
      |> assign(:expanded_customers, MapSet.new())

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    preset = ReportPeriod.parse_preset(params["preset"])
    sort_by = parse_sort_by(params["sort_by"])
    sort_dir = parse_sort_dir(params["sort_dir"])
    today = Date.utc_today()

    socket =
      socket
      |> assign(:report_period_preset, preset)
      |> assign(:sort_by, sort_by)
      |> assign(:sort_dir, sort_dir)
      |> compute_dates(preset, params, today)
      |> load_report()

    {:noreply, socket}
  end

  defp parse_sort_by("customer_name"), do: :customer_name
  defp parse_sort_by("total_received"), do: :total_received
  defp parse_sort_by("outstanding"), do: :outstanding
  defp parse_sort_by("collection_rate"), do: :collection_rate
  defp parse_sort_by("avg_days_to_pay"), do: :avg_days_to_pay
  defp parse_sort_by("on_time_pct"), do: :on_time_pct
  defp parse_sort_by(_), do: :total_invoiced

  defp parse_sort_dir("asc"), do: :asc
  defp parse_sort_dir(_), do: :desc

  defp compute_dates(socket, :custom, params, _today) do
    start_date = parse_date_param(params["start"])
    end_date = parse_date_param(params["end"])

    socket
    |> assign(:start_date, start_date)
    |> assign(:end_date, end_date)
  end

  defp compute_dates(socket, preset, _params, today) do
    {start_date, end_date} = ReportPeriod.date_range_for(preset, today)

    socket
    |> assign(:start_date, start_date)
    |> assign(:end_date, end_date)
  end

  defp parse_date_param(nil), do: nil
  defp parse_date_param(""), do: nil

  defp parse_date_param(str) when is_binary(str) do
    case Date.from_iso8601(str) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  # Event Handlers

  @impl true
  def handle_event("preset_change", %{"preset" => preset_str}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/revenue-collection?#{params}")}
  end

  @impl true
  def handle_event("date_change", params, socket) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/revenue-collection?#{url_params}")}
  end

  @impl true
  def handle_event("sort", %{"column" => column}, socket) do
    col = String.to_existing_atom(column)

    new_dir =
      if socket.assigns.sort_by == col and socket.assigns.sort_dir == :asc, do: :desc, else: :asc

    params =
      build_url_params(socket, %{sort_by: Atom.to_string(col), sort_dir: Atom.to_string(new_dir)})

    {:noreply, push_patch(socket, to: ~p"/reports/revenue-collection?#{params}")}
  end

  @impl true
  def handle_event("toggle_customer", %{"customer-id" => customer_id}, socket) do
    expanded = socket.assigns.expanded_customers

    new_expanded =
      if MapSet.member?(expanded, customer_id) do
        MapSet.delete(expanded, customer_id)
      else
        MapSet.put(expanded, customer_id)
      end

    {:noreply, assign(socket, :expanded_customers, new_expanded)}
  end

  @impl true
  def handle_event("export_revenue_collection_csv", _, socket) do
    report = socket.assigns.report

    if is_nil(report) do
      {:noreply, put_flash(socket, :error, "No report to export")}
    else
      tenant = socket.assigns.tenant

      {:ok, export_id, file_name} = ReportExport.export_revenue_collection(tenant, report)
      download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

      {:noreply,
       socket
       |> push_event("download_url", %{url: download_url})
       |> put_flash(:success, "CSV exported")}
    end
  end

  # LiveComponent callbacks

  @impl true
  def handle_info({"preset_selected", %{id: preset_str}}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/revenue-collection?#{params}")}
  end

  @impl true
  def handle_info({"report_date_changed", params}, socket) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply, push_patch(socket, to: ~p"/reports/revenue-collection?#{url_params}")}
  end

  # Data loading

  defp load_report(socket) do
    case {socket.assigns.start_date, socket.assigns.end_date} do
      {%Date{} = start_date, %Date{} = end_date} ->
        report =
          RevenueReport.generate(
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
  rescue
    error in UnsupportedCurrencyError ->
      socket
      |> assign(:report, nil)
      |> put_flash(:error, Exception.message(error))
  end

  defp build_url_params(socket, overrides) do
    base = %{
      preset:
        Map.get(
          overrides,
          :preset,
          ReportPeriod.preset_to_param(socket.assigns.report_period_preset)
        )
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

    sort_by = Map.get(overrides, :sort_by, Atom.to_string(socket.assigns.sort_by))
    sort_dir = Map.get(overrides, :sort_dir, Atom.to_string(socket.assigns.sort_dir))

    base =
      if sort_by != "total_invoiced" or sort_dir != "desc" do
        base |> Map.put(:sort_by, sort_by) |> Map.put(:sort_dir, sort_dir)
      else
        base
      end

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
    <div class="h-full flex flex-col bg-base-200" id="revenue-collection-report" phx-hook="DownloadUrl">
      <%!-- Header --%>
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between gap-4">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Financial Reports</h1>
            <ReportComponents.report_tabs active={:revenue_collection} preset={ReportPeriod.preset_to_param(@report_period_preset)} />
          </div>
        </div>
      </div>

      <%!-- Controls Bar --%>
      <FilterPanel.filter_panel id="revenue-collection-report-filters" label="Report Controls">
        <div class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4">
          <%!-- Period Preset --%>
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
        </div>
      </FilterPanel.filter_panel>

      <%!-- Report Body --%>
      <div class="flex-1 overflow-y-auto p-6">
        <.revenue_report
          report={@report}
          company_name={@tenant.name}
          start_date={@start_date}
          end_date={@end_date}
          sort_by={@sort_by}
          sort_dir={@sort_dir}
          expanded_customers={@expanded_customers}
        />
      </div>
    </div>
    """
  end

  # Revenue Collection Report Component

  attr(:report, :map)
  attr(:company_name, :string)
  attr(:start_date, :any)
  attr(:end_date, :any)
  attr(:sort_by, :atom)
  attr(:sort_dir, :atom)
  attr(:expanded_customers, :any)

  defp revenue_report(%{report: nil} = assigns) do
    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg p-8 text-sm text-base-content/60">
      Select a date range to view the Revenue Collection Report.
    </div>
    """
  end

  defp revenue_report(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Summary Cards --%>
      <div class="grid grid-cols-1 md:grid-cols-4 gap-4">
        <.summary_card
          label={"Total Expected (#{@report.reporting_currency})"}
          value={format_currency(@report.total_expected)}
        />
        <.summary_card
          label={"Total Received (#{@report.reporting_currency})"}
          value={format_currency(@report.total_received)}
        />
        <.summary_card
          label="Collection Rate"
          value={"#{Float.round(@report.collection_rate, 1)}%"}
          color={collection_rate_color(@report.collection_rate)}
        />
        <.summary_card label="Avg Days to Pay" value={format_days(@report.avg_days_to_pay)} />
      </div>

      <%!-- Revenue Table --%>
      <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
        <div class="px-6 py-4 border-b border-neutral flex items-center justify-between">
          <div>
            <h2 class="text-lg font-bold text-base-content">Revenue Collection Report</h2>
            <p class="text-sm text-base-content/70 mt-0.5">
              {@company_name} &mdash; {format_date_range(@start_date, @end_date)}
            </p>
            <p id="revenue-collection-basis" class="text-sm text-base-content/70 mt-1">
              Invoiced less receipts compares invoices due in this period with all payments received
              in the period, including unapplied payments. It excludes credit memos.
            </p>
          </div>
          <button
            phx-click="export_revenue_collection_csv"
            class="px-3 py-1.5 text-sm font-medium text-base-content bg-base-200 hover:bg-base-300 rounded-full transition-colors flex items-center gap-2"
          >
            <.icon name="hero-document-arrow-down" class="size-4" />
            Export CSV
          </button>
        </div>

        <table class="w-full text-sm">
          <thead>
            <tr class="border-b border-neutral bg-base-200/50">
              <.sort_header column={:customer_name} label="Customer" sort_by={@sort_by} sort_dir={@sort_dir} align="left" />
              <.sort_header column={:total_invoiced} label={"Invoiced (#{@report.reporting_currency})"} sort_by={@sort_by} sort_dir={@sort_dir} />
              <.sort_header column={:total_received} label={"Received (#{@report.reporting_currency})"} sort_by={@sort_by} sort_dir={@sort_dir} />
              <.sort_header column={:outstanding} label={"Invoiced less receipts (#{@report.reporting_currency})"} sort_by={@sort_by} sort_dir={@sort_dir} />
              <.sort_header column={:collection_rate} label="Collection %" sort_by={@sort_by} sort_dir={@sort_dir} />
              <.sort_header column={:avg_days_to_pay} label="Days to Pay" sort_by={@sort_by} sort_dir={@sort_dir} />
              <.sort_header column={:on_time_pct} label="On-Time %" sort_by={@sort_by} sort_dir={@sort_dir} />
            </tr>
          </thead>
          <tbody>
            <%= if @report.rows == [] do %>
              <tr>
                <td colspan="7" class="px-6 py-8 text-center text-base-content/50">
                  No invoices or payments found in this period.
                </td>
              </tr>
            <% else %>
              <%= for row <- @report.rows do %>
                <.customer_row row={row} expanded={MapSet.member?(@expanded_customers, row.customer_id || "unassigned")} />
              <% end %>
            <% end %>
          </tbody>
          <%= if @report.rows != [] do %>
            <tfoot>
              <tr class="bg-base-200/60 border-t-2 border-neutral font-bold">
                <td class="px-6 py-2 text-left text-base-content">Total</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@report.total_expected)}</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@report.total_received)}</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@report.total_outstanding)}</td>
                <td class={"px-6 py-2 text-right font-mono #{collection_rate_color(@report.collection_rate)}"}>{Float.round(@report.collection_rate, 1)}%</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_days(@report.avg_days_to_pay)}</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_pct(@report.on_time_pct)}</td>
              </tr>
            </tfoot>
          <% end %>
        </table>
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)
  attr(:color, :string, default: nil)

  defp summary_card(assigns) do
    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg px-5 py-4">
      <p class="text-xs font-medium text-base-content/60 uppercase tracking-wide">{@label}</p>
      <p class={"mt-1 text-2xl font-bold #{@color || "text-base-content"}"}>{@value}</p>
    </div>
    """
  end

  attr(:column, :atom, required: true)
  attr(:label, :string, required: true)
  attr(:sort_by, :atom, required: true)
  attr(:sort_dir, :atom, required: true)
  attr(:align, :string, default: "right")

  defp sort_header(assigns) do
    active = assigns.column == assigns.sort_by

    assigns =
      assigns
      |> assign(:active, active)
      |> assign(
        :icon,
        if(active and assigns.sort_dir == :desc, do: "hero-chevron-down", else: "hero-chevron-up")
      )

    ~H"""
    <th
      class={"px-6 py-2 font-medium text-base-content/70 cursor-pointer hover:text-base-content select-none #{if @align == "left", do: "text-left", else: "text-right w-28"}"}
      phx-click="sort"
      phx-value-column={@column}
    >
      <span class="inline-flex items-center gap-1">
        {@label}
        <%= if @active do %>
          <.icon name={@icon} class="size-3" />
        <% end %>
      </span>
    </th>
    """
  end

  attr(:row, :map, required: true)
  attr(:expanded, :boolean, required: true)

  defp customer_row(assigns) do
    ~H"""
    <tr
      class="border-b border-neutral/30 cursor-pointer hover:bg-base-200"
      phx-click="toggle_customer"
      phx-value-customer-id={@row.customer_id || "unassigned"}
    >
      <td class="px-6 py-2 text-left text-base-content font-medium">
        <span class="inline-flex items-center gap-2">
          <.icon
            name={if @expanded, do: "hero-chevron-down", else: "hero-chevron-right"}
            class="size-3.5 text-base-content/50"
          />
          {@row.customer_name}
          <span class="text-xs text-base-content/50">
            ({@row.invoice_count}inv / {@row.payment_count}pay)
          </span>
        </span>
      </td>
      <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@row.total_invoiced)}</td>
      <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@row.total_received)}</td>
      <td class={"px-6 py-2 text-right font-mono #{outstanding_color(@row.outstanding)}"}>{format_currency(@row.outstanding)}</td>
      <td class={"px-6 py-2 text-right font-mono #{collection_rate_color(@row.collection_rate)}"}>{Float.round(@row.collection_rate, 1)}%</td>
      <td class="px-6 py-2 text-right font-mono text-base-content">{format_days(@row.avg_days_to_pay)}</td>
      <td class="px-6 py-2 text-right font-mono text-base-content">{format_pct(@row.on_time_pct)}</td>
    </tr>
    <%= if @expanded do %>
      <tr class="border-b border-neutral/20 bg-base-200/30">
        <td colspan="7" class="px-6 py-3 pl-14">
          <div class="grid grid-cols-2 gap-4 text-xs text-base-content/70">
            <div>
              <span class="font-medium">Invoices:</span> {@row.invoice_count}
              &middot; <span class="font-medium">Total Invoiced:</span> {format_currency(@row.total_invoiced)}
            </div>
            <div>
              <span class="font-medium">Payments:</span> {@row.payment_count}
              &middot; <span class="font-medium">Total Received:</span> {format_currency(@row.total_received)}
            </div>
          </div>
        </td>
      </tr>
    <% end %>
    """
  end

  # Helpers

  defp format_currency(%Decimal{} = amount) do
    amount
    |> Decimal.round(2)
    |> CldrNumber.to_string!(format: :standard, fractional_digits: 2)
  end

  defp format_currency(_), do: "0.00"

  defp format_days(nil), do: "-"
  defp format_days(val) when is_float(val), do: "#{Float.round(val, 1)}"
  defp format_days(val), do: to_string(val)

  defp format_pct(nil), do: "-"
  defp format_pct(val) when is_float(val), do: "#{Float.round(val, 1)}%"
  defp format_pct(val), do: "#{val}%"

  defp collection_rate_color(rate) when rate >= 90.0, do: "text-success"
  defp collection_rate_color(rate) when rate >= 50.0, do: "text-warning"
  defp collection_rate_color(_), do: "text-error"

  defp outstanding_color(%Decimal{} = amount) do
    if Decimal.gt?(amount, Decimal.new(0)), do: "text-warning", else: "text-base-content"
  end

  defp outstanding_color(_), do: "text-base-content"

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
end

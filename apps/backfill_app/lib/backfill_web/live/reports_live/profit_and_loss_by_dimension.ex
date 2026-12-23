# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.ProfitAndLossByDimension do
  @moduledoc """
  Shared logic and rendering for the columnar P&L by Class / P&L by Location
  reports.  Each wrapper LiveView sets the dimension key and page title.
  """

  use Phoenix.Component

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Ledger.Reports.IncomeStatementByDimension
  alias Backfill.Ledger.Reports.ReportPeriod
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  import Phoenix.LiveView, only: [push_patch: 2]

  # ---------------------------------------------------------------------------
  # Mount
  # ---------------------------------------------------------------------------

  def mount_common(socket, _params) do
    tenant = socket.assigns.selected_tenant

    socket
    |> Phoenix.Component.assign(:tenant, tenant)
    |> Phoenix.Component.assign(:current_page, :financial_reports)
    |> Phoenix.Component.assign(:report_period_preset, :this_month)
    |> Phoenix.Component.assign(:start_date, nil)
    |> Phoenix.Component.assign(:end_date, nil)
    |> Phoenix.Component.assign(:accounting_method, :accrual)
    |> Phoenix.Component.assign(:dimension_report, nil)
  end

  # ---------------------------------------------------------------------------
  # Param handling
  # ---------------------------------------------------------------------------

  def handle_params_common(socket, params, route_path) do
    preset = ReportPeriod.parse_preset(params["preset"])
    today = Date.utc_today()

    socket
    |> ReportComponents.assign_accounting_method(params)
    |> Phoenix.Component.assign(:report_period_preset, preset)
    |> Phoenix.Component.assign(:route_path, route_path)
    |> compute_dates(preset, params, today)
    |> ReportComponents.load_totals([dimension_report: nil], &load_dimension_report/1)
  end

  # ---------------------------------------------------------------------------
  # Event handlers (return {:noreply, socket})
  # ---------------------------------------------------------------------------

  def handle_preset_change(socket, %{"preset" => preset_str}) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: "#{socket.assigns.route_path}?#{URI.encode_query(params)}")}
  end

  def handle_method_change(socket, %{"method" => method}) do
    params = build_url_params(socket, %{method: method})
    {:noreply, push_patch(socket, to: "#{socket.assigns.route_path}?#{URI.encode_query(params)}")}
  end

  def handle_date_change(socket, params) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply,
     push_patch(socket, to: "#{socket.assigns.route_path}?#{URI.encode_query(url_params)}")}
  end

  def handle_preset_selected(socket, %{id: preset_str}) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: "#{socket.assigns.route_path}?#{URI.encode_query(params)}")}
  end

  def handle_report_date_changed(socket, params) do
    url_params =
      build_url_params(socket, %{
        preset: "custom",
        start: params["start_date"],
        end: params["end_date"]
      })

    {:noreply,
     push_patch(socket, to: "#{socket.assigns.route_path}?#{URI.encode_query(url_params)}")}
  end

  # ---------------------------------------------------------------------------
  # Report component
  # ---------------------------------------------------------------------------

  attr(:report, :map)
  attr(:company_name, :string)
  attr(:start_date, :any)
  attr(:end_date, :any)
  attr(:accounting_method, :atom)
  attr(:dimension_key, :string)
  attr(:page_title, :string)

  def columnar_report(%{report: nil} = assigns) do
    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg p-8 text-sm text-base-content/60">
      Select a date range to view the report.
    </div>
    """
  end

  def columnar_report(assigns) do
    segments = assigns.report.segments
    totals = assigns.report.totals
    col_count = length(segments) + 1

    assigns =
      assigns
      |> assign(:segments, segments)
      |> assign(:totals, totals)
      |> assign(:col_count, col_count)

    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
      <%!-- Report Header --%>
      <div class="px-6 py-4 border-b border-neutral">
        <div class="text-center">
          <h2 class="text-lg font-bold text-base-content">{@page_title}</h2>
          <p class="text-sm text-base-content/70 mt-0.5">{@company_name}</p>
          <p class="text-sm text-base-content/60 mt-0.5">
            {format_date_range(@start_date, @end_date)}
            <span class="ml-2 text-xs px-2 py-0.5 rounded-full bg-base-200">
              {if @accounting_method == :cash, do: "Cash Basis", else: "Accrual Basis"}
            </span>
          </p>
        </div>
      </div>

      <%!-- Columnar Table --%>
      <div class="overflow-x-auto">
        <table class="w-full text-sm">
          <thead>
            <tr class="border-b border-neutral bg-base-200/50">
              <th class="px-6 py-2 text-left font-medium text-base-content/70 sticky left-0 bg-base-200/50 z-10 min-w-[200px]">
                Account
              </th>
              <%= for segment <- @segments do %>
                <th class="px-4 py-2 text-right font-medium text-base-content/70 min-w-[120px]">
                  {segment.dimension_value}
                </th>
              <% end %>
              <th class="px-4 py-2 text-right font-medium text-base-content/70 min-w-[120px] border-l border-neutral">
                Total
              </th>
            </tr>
          </thead>
          <tbody>
            <%!-- Revenue Section --%>
            <tr class="border-b border-neutral/30 bg-base-200/20">
              <td class="px-6 py-2 font-semibold text-base-content sticky left-0 bg-base-200/20 z-10" colspan="1">
                Revenue
              </td>
              <%= for _segment <- @segments do %>
                <td class="px-4 py-2"></td>
              <% end %>
              <td class="px-4 py-2 border-l border-neutral"></td>
            </tr>
            <%= for row <- merged_rows(@segments, :revenue) do %>
              <.dim_row row={row} segments={@segments} totals_key={:revenue} />
            <% end %>
            <.dim_subtotal_row
              label="Total Revenue"
              segments={@segments}
              amount_fn={fn s -> s.total_revenue end}
              total={@totals.total_revenue}
            />

            <%!-- Expense Section --%>
            <tr class="border-b border-neutral/30 bg-base-200/20">
              <td class="px-6 py-2 font-semibold text-base-content sticky left-0 bg-base-200/20 z-10" colspan="1">
                Expenses
              </td>
              <%= for _segment <- @segments do %>
                <td class="px-4 py-2"></td>
              <% end %>
              <td class="px-4 py-2 border-l border-neutral"></td>
            </tr>
            <%= for row <- merged_rows(@segments, :expenses) do %>
              <.dim_row row={row} segments={@segments} totals_key={:expenses} />
            <% end %>
            <.dim_subtotal_row
              label="Total Expenses"
              segments={@segments}
              amount_fn={fn s -> s.total_expenses end}
              total={@totals.total_expenses}
            />

            <%!-- Net Income --%>
            <tr class="bg-base-200/60 border-b border-neutral hover:bg-base-200">
              <td class="px-6 py-1.5 font-bold text-base-content sticky left-0 bg-base-200/60 z-10">
                Net Income
              </td>
              <%= for segment <- @segments do %>
                <td class="px-4 py-1.5 text-right font-mono font-bold text-base-content border-t-2 border-neutral">
                  {format_amount(segment.net_income)}
                </td>
              <% end %>
              <td class="px-4 py-1.5 text-right font-mono font-bold text-base-content border-t-2 border-neutral border-l border-neutral">
                {format_amount(@totals.net_income)}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Row components
  # ---------------------------------------------------------------------------

  attr(:row, :map, required: true)
  attr(:segments, :list, required: true)
  attr(:totals_key, :atom, required: true)

  defp dim_row(assigns) do
    # Build amounts map: dimension_value => amount for this account
    amounts =
      Enum.reduce(assigns.segments, %{}, fn segment, acc ->
        rows = Map.get(segment, assigns.totals_key, [])

        amount =
          Enum.find_value(rows, Decimal.new(0), fn r ->
            if r.account_id == assigns.row.account_id, do: r.amount
          end)

        Map.put(acc, segment.dimension_value, amount)
      end)

    total =
      amounts
      |> Map.values()
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    assigns =
      assigns
      |> assign(:amounts, amounts)
      |> assign(:total, total)

    ~H"""
    <tr class="border-b border-neutral/20 hover:bg-base-200">
      <td class="px-6 py-1.5 text-base-content pl-10 sticky left-0 bg-base-100 z-10">
        {display_account(@row)}
      </td>
      <%= for segment <- @segments do %>
        <td class="px-4 py-1.5 text-right font-mono text-base-content">
          {format_amount(Map.get(@amounts, segment.dimension_value, Decimal.new(0)))}
        </td>
      <% end %>
      <td class="px-4 py-1.5 text-right font-mono text-base-content border-l border-neutral">
        {format_amount(@total)}
      </td>
    </tr>
    """
  end

  attr(:label, :string, required: true)
  attr(:segments, :list, required: true)
  attr(:amount_fn, :any, required: true)
  attr(:total, :any, required: true)

  defp dim_subtotal_row(assigns) do
    ~H"""
    <tr class="bg-base-200/40 border-b border-neutral/50 hover:bg-base-200">
      <td class="px-6 py-1.5 font-semibold text-base-content sticky left-0 bg-base-200/40 z-10">
        {@label}
      </td>
      <%= for segment <- @segments do %>
        <td class="px-4 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/30">
          {format_amount(@amount_fn.(segment))}
        </td>
      <% end %>
      <td class="px-4 py-1.5 text-right font-mono font-semibold text-base-content border-t border-neutral/30 border-l border-neutral">
        {format_amount(@total)}
      </td>
    </tr>
    """
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp load_dimension_report(socket) do
    case {socket.assigns.start_date, socket.assigns.end_date} do
      {%Date{} = start_date, %Date{} = end_date} ->
        report =
          IncomeStatementByDimension.generate(
            socket.assigns.tenant.id,
            start_date,
            end_date,
            socket.assigns.dimension_key
          )

        assign(socket, :dimension_report, report)

      _ ->
        assign(socket, :dimension_report, nil)
    end
  end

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

    base
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Map.new()
  end

  defp date_to_string(nil), do: nil
  defp date_to_string(%Date{} = d), do: Date.to_iso8601(d)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Merge all unique account rows across segments for a given section key (:revenue or :expenses)
  defp merged_rows(segments, section_key) do
    segments
    |> Enum.flat_map(fn segment -> Map.get(segment, section_key, []) end)
    |> Enum.uniq_by(& &1.account_id)
    |> Enum.sort_by(fn row -> {row.account_code || "", row.account_name || ""} end)
  end

  defp display_account(%{account_code: code, account_name: name})
       when is_binary(code) and code != "",
       do: "#{code} · #{name}"

  defp display_account(%{account_name: name}), do: name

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

  def preset_options do
    ReportPeriod.presets()
    |> Enum.map(fn preset ->
      %{id: ReportPeriod.preset_to_param(preset), name: ReportPeriod.label(preset)}
    end)
  end
end

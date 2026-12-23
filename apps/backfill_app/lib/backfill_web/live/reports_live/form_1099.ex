# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.Form1099 do
  @moduledoc """
  Form 1099 report page.

  Aggregates cash-basis 1099-eligible payments by vendor for a calendar year,
  with threshold flags, exceptions, and CSV/PDF export.
  """
  use BackfillWeb, :live_view

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Ledger.Reports.Export, as: ReportExport
  alias Backfill.Ledger.Reports.Form1099, as: Form1099Report
  alias Backfill.Ledger.Reports.ReportPeriod
  alias Backfill.Ledger.Reports.UnsupportedCurrencyError
  alias Backfill.Permissions
  alias BackfillWeb.BrowserApi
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
      |> assign(:page_title, "Form 1099")
      |> assign(:report_period_preset, :this_year)
      |> assign(:year, Date.utc_today().year)
      |> assign(:report, nil)
      |> assign(:sort_by, :vendor_name)
      |> assign(:sort_dir, :asc)
      |> assign(:expanded_vendors, MapSet.new())

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    preset = parse_year_preset(params["preset"])
    sort_by = parse_sort_by(params["sort_by"])
    sort_dir = parse_sort_dir(params["sort_dir"])
    today = Date.utc_today()
    year = year_for(preset, params, today)

    socket =
      socket
      |> assign(:report_period_preset, preset)
      |> assign(:year, year)
      |> assign(:sort_by, sort_by)
      |> assign(:sort_dir, sort_dir)
      |> load_report()

    {:noreply, socket}
  end

  defp parse_year_preset("last_year"), do: :last_year
  defp parse_year_preset("custom"), do: :custom
  defp parse_year_preset(_), do: :this_year

  defp parse_sort_by("total"), do: :total
  defp parse_sort_by("nec_total"), do: :nec_total
  defp parse_sort_by("misc_total"), do: :misc_total
  defp parse_sort_by(_), do: :vendor_name

  defp parse_sort_dir("desc"), do: :desc
  defp parse_sort_dir(_), do: :asc

  defp year_for(:last_year, _params, today), do: today.year - 1

  defp year_for(:custom, params, today) do
    case Integer.parse(to_string(params["year"] || "")) do
      {year, ""} when year in 1900..9999 -> year
      _ -> today.year
    end
  end

  defp year_for(_preset, _params, today), do: today.year

  @impl true
  def handle_event("preset_change", %{"preset" => preset_str}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/form-1099?#{params}")}
  end

  @impl true
  def handle_event("year_change", %{"year" => year}, socket) do
    params = build_url_params(socket, %{preset: "custom", year: year})
    {:noreply, push_patch(socket, to: ~p"/reports/form-1099?#{params}")}
  end

  @impl true
  def handle_event("sort", %{"column" => column}, socket) do
    col = parse_sort_by(column)

    new_dir =
      if socket.assigns.sort_by == col and socket.assigns.sort_dir == :asc, do: :desc, else: :asc

    params =
      build_url_params(socket, %{sort_by: Atom.to_string(col), sort_dir: Atom.to_string(new_dir)})

    {:noreply, push_patch(socket, to: ~p"/reports/form-1099?#{params}")}
  end

  @impl true
  def handle_event("toggle_vendor", %{"vendor-id" => vendor_id}, socket) do
    expanded = socket.assigns.expanded_vendors

    new_expanded =
      if MapSet.member?(expanded, vendor_id) do
        MapSet.delete(expanded, vendor_id)
      else
        MapSet.put(expanded, vendor_id)
      end

    {:noreply, assign(socket, :expanded_vendors, new_expanded)}
  end

  @impl true
  def handle_event(event, _, socket)
      when event in ["export_form_1099_csv", "export_form_1099_pdf"] do
    tenant = socket.assigns.tenant

    with {:ok, actor} <-
           BrowserApi.refresh_actor(
             socket.assigns[:actor],
             socket.assigns[:user_token],
             socket.assigns[:impersonation_token]
           ),
         true <- Permissions.permitted_in_tenant?(actor, tenant.id, "reports:read"),
         %{year: _} = report <- socket.assigns.report do
      export(event, assign(socket, :actor, actor), tenant, report)
    else
      nil ->
        {:noreply, put_flash(socket, :error, "No report to export")}

      _ ->
        {:noreply,
         socket
         |> assign(:report, nil)
         |> put_flash(:error, "Report access expired. Reload to continue.")}
    end
  end

  defp export("export_form_1099_csv", socket, tenant, report) do
    {:ok, export_id, file_name} = ReportExport.export_form_1099(tenant, report)
    download_url = ExportDownloads.download_url(tenant.id, export_id, file_name)

    {:noreply,
     socket
     |> push_event("download_url", %{url: download_url})
     |> put_flash(:success, "CSV exported")}
  end

  defp export("export_form_1099_pdf", socket, tenant, report) do
    case ReportExport.export_form_1099_pdf(tenant, report, company_name: tenant.name || "") do
      {:ok, export_id, file_name, download_name} ->
        download_url =
          ExportDownloads.pdf_download_url(tenant.id, export_id, file_name, download_name)

        {:noreply,
         socket
         |> push_event("download_url", %{url: download_url})
         |> put_flash(:success, "PDF exported")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "PDF export failed: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_info({"preset_selected", %{id: preset_str}}, socket) do
    params = build_url_params(socket, %{preset: preset_str})
    {:noreply, push_patch(socket, to: ~p"/reports/form-1099?#{params}")}
  end

  defp generate_report(socket) do
    Form1099Report.generate(
      socket.assigns.tenant.id,
      socket.assigns.year,
      sort_by: socket.assigns.sort_by,
      sort_dir: socket.assigns.sort_dir
    )
  end

  defp load_report(socket) do
    assign(socket, :report, if(connected?(socket), do: generate_report(socket)))
  rescue
    error in UnsupportedCurrencyError ->
      socket
      |> assign(:report, nil)
      |> put_flash(:error, Exception.message(error))
  end

  defp build_url_params(socket, overrides) do
    preset =
      Map.get(
        overrides,
        :preset,
        ReportPeriod.preset_to_param(socket.assigns.report_period_preset)
      )

    base = %{preset: preset}

    base =
      if preset == "custom" do
        year = Map.get(overrides, :year, socket.assigns.year)
        Map.put(base, :year, year)
      else
        base
      end

    sort_by = Map.get(overrides, :sort_by, Atom.to_string(socket.assigns.sort_by))
    sort_dir = Map.get(overrides, :sort_dir, Atom.to_string(socket.assigns.sort_dir))

    base =
      if sort_by != "vendor_name" or sort_dir != "asc" do
        base |> Map.put(:sort_by, sort_by) |> Map.put(:sort_dir, sort_dir)
      else
        base
      end

    base
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Map.new()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200" id="form-1099-report" phx-hook="DownloadUrl">
      <div class="px-6 py-4 bg-base-100 border-b border-neutral">
        <div class="flex items-center justify-between gap-4">
          <div>
            <h1 class="text-xl font-semibold text-base-content">Financial Reports</h1>
            <ReportComponents.report_tabs
              active={:form_1099}
              preset={ReportPeriod.preset_to_param(@report_period_preset)}
              year={@year}
            />
          </div>
        </div>
      </div>

      <FilterPanel.filter_panel id="form-1099-report-filters" label="Report Controls">
        <div class="flex flex-col gap-3 md:flex-row md:flex-wrap md:items-end md:gap-4">
          <div class="min-w-[200px]">
            <label class="block text-xs font-medium text-base-content/60 mb-1">Tax Year</label>
            <.live_component
              module={SearchableSelect}
              id="form-1099-year-select"
              name="report_period"
              value={ReportPeriod.preset_to_param(@report_period_preset)}
              options={year_preset_options()}
              placeholder="Search years..."
              on_select="preset_selected"
              allow_clear={false}
            />
          </div>

          <form phx-change="year_change" class="flex items-end gap-3">
            <div class="w-[120px]">
              <label class="block text-xs font-medium text-base-content/60 mb-1">Year</label>
              <input
                id="form-1099-custom-year"
                type="number"
                min="1900"
                max="9999"
                name="year"
                value={@year}
                disabled={@report_period_preset != :custom}
                class="input input-sm input-bordered w-full"
              />
            </div>
          </form>
        </div>
      </FilterPanel.filter_panel>

      <div class="flex-1 overflow-y-auto p-6">
        <.form_1099_report
          report={@report}
          company_name={@tenant.name}
          year={@year}
          sort_by={@sort_by}
          sort_dir={@sort_dir}
          expanded_vendors={@expanded_vendors}
        />
      </div>
    </div>
    """
  end

  attr(:report, :map)
  attr(:company_name, :string)
  attr(:year, :integer)
  attr(:sort_by, :atom)
  attr(:sort_dir, :atom)
  attr(:expanded_vendors, :any)

  defp form_1099_report(%{report: nil} = assigns) do
    ~H"""
    <div class="bg-base-100 border border-neutral rounded-lg p-8 text-sm text-base-content/60">
      Preparing Form 1099 report.
    </div>
    """
  end

  defp form_1099_report(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="grid grid-cols-1 md:grid-cols-5 gap-4">
        <.summary_card
          label={"Total 1099 Payments (#{@report.reporting_currency})"}
          value={format_currency(@report.totals.grand)}
        />
        <.summary_card label="1099-NEC (USD)" value={format_currency(@report.totals.nec)} />
        <.summary_card label="1099-MISC (USD)" value={format_currency(@report.totals.misc)} />
        <.summary_card label="Filable Vendors" value={to_string(@report.totals.filable_vendor_count)} />
        <.summary_card
          label="Exceptions"
          value={to_string(@report.totals.exception_count)}
          color={if @report.totals.exception_count > 0, do: "text-warning"}
        />
      </div>

      <div class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
        <div class="px-6 py-4 border-b border-neutral flex items-center justify-between gap-3">
          <div>
            <h2 class="text-lg font-bold text-base-content">Form 1099 Report</h2>
            <p class="text-sm text-base-content/70 mt-0.5">
              {@company_name} - Tax year {@year}
            </p>
          </div>
          <div class="flex flex-col items-end gap-1">
            <div class="flex items-center gap-2">
              <button
                id="form-1099-export-csv"
                aria-describedby="form-1099-csv-notice"
                phx-click="export_form_1099_csv"
                class="px-3 py-1.5 text-sm font-medium text-base-content bg-base-200 hover:bg-base-300 rounded-full transition-colors flex items-center gap-2"
              >
                <.icon name="hero-document-arrow-down" class="size-4" />
                Export CSV
              </button>
              <button
                id="form-1099-export-pdf"
                phx-click="export_form_1099_pdf"
                class="px-3 py-1.5 text-sm font-medium text-base-content bg-base-200 hover:bg-base-300 rounded-full transition-colors flex items-center gap-2"
              >
                <.icon name="hero-document-text" class="size-4" />
                Export PDF
              </button>
            </div>
            <p id="form-1099-csv-notice" class="text-xs text-base-content/70">
              CSV omits tax ID numbers.
            </p>
          </div>
        </div>

        <div id="form-1099-thresholds" class="px-6 py-3 border-b border-neutral text-sm">
          <span class="font-medium mr-2">Reporting thresholds</span>
          {Map.get(@report, :threshold_summary) || format_currency(@report.threshold)}
          <p
            :if={Map.get(@report, :threshold_warning)}
            id="form-1099-threshold-warning"
            class="mt-1 text-warning font-medium"
            role="status"
          >
            {@report.threshold_warning}
          </p>
        </div>

        <table class="w-full text-sm">
          <thead>
            <tr class="border-b border-neutral bg-base-200/50">
              <.sort_header column={:vendor_name} label="Vendor" sort_by={@sort_by} sort_dir={@sort_dir} align="left" />
              <th class="px-6 py-2 font-medium text-base-content/70 text-left">TIN</th>
              <.sort_header column={:nec_total} label="1099-NEC (USD)" sort_by={@sort_by} sort_dir={@sort_dir} />
              <.sort_header column={:misc_total} label="1099-MISC (USD)" sort_by={@sort_by} sort_dir={@sort_dir} />
              <.sort_header column={:total} label="Total (USD)" sort_by={@sort_by} sort_dir={@sort_dir} />
              <th class="px-6 py-2 font-medium text-base-content/70 text-left">Status</th>
              <th class="px-6 py-2 font-medium text-base-content/70 text-left">Exceptions</th>
            </tr>
          </thead>
          <tbody>
            <%= if @report.rows == [] do %>
              <tr>
                <td colspan="7" class="px-6 py-8 text-center text-base-content/50">
                  No 1099-eligible cash payments found.
                </td>
              </tr>
            <% else %>
              <%= for row <- @report.rows do %>
                <% key = vendor_row_key(row) %>
                <.vendor_row row={row} row_key={key} expanded={MapSet.member?(@expanded_vendors, key)} />
              <% end %>
            <% end %>
          </tbody>
          <%= if @report.rows != [] do %>
            <tfoot>
              <tr class="bg-base-200/60 border-t-2 border-neutral font-bold">
                <td class="px-6 py-2 text-left text-base-content">Total</td>
                <td></td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@report.totals.nec)}</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@report.totals.misc)}</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(@report.totals.grand)}</td>
                <td></td>
                <td></td>
              </tr>
            </tfoot>
          <% end %>
        </table>
      </div>

      <.exceptions_panel exceptions={@report.exceptions} />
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

  # Unmatched references can recur across connections. Use a payment UUID
  # from the group so expanding one vendor never opens another group's rows.
  defp vendor_row_key(%{vendor_record_id: nil, payments: [%{id: _} | _] = payments}) do
    "unmatched-" <> Enum.min_by(payments, & &1.id).id
  end

  defp vendor_row_key(row), do: row.vendor_id

  attr(:row, :map, required: true)
  attr(:row_key, :string, required: true)
  attr(:expanded, :boolean, required: true)

  defp vendor_row(assigns) do
    ~H"""
    <tr
      id={"form-1099-vendor-#{@row_key}"}
      class="border-b border-neutral/30 cursor-pointer hover:bg-base-200"
      phx-click="toggle_vendor"
      phx-value-vendor-id={@row_key}
    >
      <td class="px-6 py-2 text-left text-base-content font-medium">
        <span class="inline-flex items-center gap-2">
          <.icon
            name={if @expanded, do: "hero-chevron-down", else: "hero-chevron-right"}
            class="size-3.5 text-base-content/50"
          />
          {@row.vendor_name}
          <span class="text-xs text-base-content/50">({length(@row.payments)})</span>
        </span>
      </td>
      <td class="px-6 py-2 text-left font-mono text-base-content/80">
        {format_tin(@row)}
      </td>
      <td class="px-6 py-2 text-right font-mono text-base-content">{format_bucket(@row.nec_total)}</td>
      <td class="px-6 py-2 text-right font-mono text-base-content">{format_bucket(@row.misc_total)}</td>
      <td class="px-6 py-2 text-right font-mono font-semibold text-base-content">{format_currency(@row.total)}</td>
      <td class="px-6 py-2 text-left">
        <span class={[
          "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
          @row.meets_threshold? && "bg-success/15 text-success",
          not @row.meets_threshold? && "bg-base-200 text-base-content/60"
        ]}>
          {reporting_status(@row)}
        </span>
      </td>
      <td class="px-6 py-2 text-left text-xs text-base-content/70">
        {exception_summary(@row.exceptions)}
      </td>
    </tr>
    <%= if @expanded do %>
      <tr
        :if={Map.get(@row, :category_totals, []) != []}
        id={"form-1099-categories-#{@row_key}"}
        class="border-b border-neutral/20 bg-base-200/50"
      >
        <td colspan="7" class="px-6 py-2 pl-14 text-xs">
          <ul class="space-y-1">
            <li :for={category <- @row.category_totals} class="flex flex-wrap items-center gap-x-4">
              <span class="font-medium">{category.label}</span>
              <span class="tabular-nums">Paid ${format_currency(category.amount)}</span>
              <span class="tabular-nums">Threshold ${format_currency(category.threshold)}</span>
              <span class="font-medium">{reporting_status(category)}</span>
            </li>
          </ul>
        </td>
      </tr>
      <%= for payment <- @row.payments do %>
        <tr class="border-b border-neutral/20 bg-base-200/30">
          <td class="px-6 py-1.5 pl-14 text-base-content/80 text-xs">
            <span class="font-medium">{source_label(payment.source)}</span>
            <span class="text-base-content/50 ml-2">
              {payment.document_number || payment.source_id || "-"} - {format_date(payment.date)}
            </span>
          </td>
          <td class="px-6 py-1.5 text-xs text-base-content/70">
            {payment.form_type}
            <span class="block">{Map.get(payment, :category_label)}</span>
          </td>
          <td class="px-6 py-1.5 text-right font-mono text-xs text-base-content/70">
            {if payment.form_type == "1099-NEC", do: format_currency(payment.amount), else: "-"}
          </td>
          <td class="px-6 py-1.5 text-right font-mono text-xs text-base-content/70">
            {if payment.form_type == "1099-MISC", do: format_currency(payment.amount), else: "-"}
          </td>
          <td class="px-6 py-1.5 text-right font-mono text-xs text-base-content/70">{format_currency(payment.amount)}</td>
          <td class="px-6 py-1.5 text-xs text-base-content/70">
            <span :if={Map.get(payment, :backup_withholding?)}>Backup withholding</span>
          </td>
          <td></td>
        </tr>
      <% end %>
    <% end %>
    """
  end

  attr(:exceptions, :list, required: true)

  defp exceptions_panel(assigns) do
    ~H"""
    <div id="form-1099-exceptions" class="bg-base-100 border border-neutral rounded-lg overflow-hidden">
      <div class="px-6 py-4 border-b border-neutral">
        <h2 class="text-lg font-bold text-base-content">Exceptions</h2>
      </div>
      <%= if @exceptions == [] do %>
        <div class="px-6 py-6 text-sm text-base-content/60">
          No blocking exceptions for vendors that meet the threshold.
        </div>
      <% else %>
        <table class="w-full text-sm">
          <thead>
            <tr class="border-b border-neutral bg-base-200/50">
              <th class="px-6 py-2 font-medium text-base-content/70 text-left">Vendor</th>
              <th class="px-6 py-2 font-medium text-base-content/70 text-right">Total</th>
              <th class="px-6 py-2 font-medium text-base-content/70 text-left">Reasons</th>
            </tr>
          </thead>
          <tbody>
            <%= for row <- @exceptions do %>
              <tr class="border-b border-neutral/30">
                <td class="px-6 py-2 text-base-content font-medium">{row.vendor_name}</td>
                <td class="px-6 py-2 text-right font-mono text-base-content">{format_currency(row.total)}</td>
                <td class="px-6 py-2 text-base-content/80">{exception_summary(row.exceptions)}</td>
              </tr>
            <% end %>
          </tbody>
        </table>
      <% end %>
    </div>
    """
  end

  defp format_currency(%Decimal{} = amount) do
    amount
    |> Decimal.round(2)
    |> CldrNumber.to_string!(format: :standard, fractional_digits: 2)
  end

  defp format_currency(_), do: "0.00"

  defp format_bucket(%Decimal{} = amount) do
    if Decimal.eq?(amount, Decimal.new(0)) do
      "-"
    else
      format_currency(amount)
    end
  end

  defp format_bucket(_), do: "-"

  defp format_date(nil), do: "-"
  defp format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d, %Y")

  defp reporting_status(%{backup_withholding?: true}), do: "Backup withholding"
  defp reporting_status(%{meets_threshold?: true}), do: "Meets threshold"
  defp reporting_status(_), do: "Below threshold"

  defp format_tin(row) do
    case Form1099Report.masked_tin(row) do
      nil -> "Missing"
      tin when row.tax_id_source == :metadata -> tin <> " - Last four only"
      tin when is_nil(row.tin_type) -> tin <> " - Type?"
      tin -> tin <> " - " <> format_tin_type(row.tin_type)
    end
  end

  defp format_tin_type(:ssn), do: "SSN"
  defp format_tin_type(:ein), do: "EIN"
  defp format_tin_type(:itin), do: "ITIN"
  defp format_tin_type(_), do: ""

  defp exception_summary([]), do: "-"

  defp exception_summary(reasons) do
    Enum.map_join(reasons, ", ", &exception_label/1)
  end

  defp exception_label(:missing_tin), do: "Missing TIN"
  defp exception_label(:ambiguous_tin_type), do: "Ambiguous TIN type"
  defp exception_label(:missing_recipient_name), do: "Missing recipient name"
  defp exception_label(:missing_address), do: "Missing address"
  defp exception_label(:missing_w9), do: "Missing W-9"
  defp exception_label(reason), do: reason |> to_string() |> String.replace("_", " ")

  defp source_label(:bill_payment), do: "Bill payment"
  defp source_label(:expense), do: "Expense"

  defp year_preset_options do
    [:this_year, :last_year, :custom]
    |> Enum.map(fn preset ->
      %{id: ReportPeriod.preset_to_param(preset), name: ReportPeriod.label(preset)}
    end)
  end
end

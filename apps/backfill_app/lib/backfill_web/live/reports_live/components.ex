# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.Components do
  @moduledoc """
  Shared components for the reports pages — tab bar, etc.
  """
  use BackfillWeb, :html

  alias Backfill.Cldr.Number, as: CldrNumber
  alias Backfill.Documents.RecordDisplay
  alias Backfill.Ledger.Explorer
  alias Backfill.Ledger.Reports.ReportPeriod
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Permissions
  alias BackfillWeb.Helpers.Formatting

  @notice_entries 3

  def node_own_amount(node), do: Map.get(node, :amount, Map.get(node, :balance, Decimal.new(0)))

  def has_own_amount?(node) do
    not Decimal.eq?(node_own_amount(node), 0) or
      not Decimal.eq?(Map.get(node, :comp_amount, Decimal.new(0)), 0)
  end

  def prune_zero_nodes(nodes) do
    nodes
    |> Enum.map(fn node ->
      %{node | children: prune_zero_nodes(Map.get(node, :children, []))}
    end)
    |> Enum.reject(fn node ->
      node.children == [] and not has_own_amount?(node)
    end)
  end

  def indent_class(0), do: ""

  def indent_class(1), do: "pl-10"

  def indent_class(2), do: "pl-16"

  def indent_class(3), do: "pl-22"

  def indent_class(4), do: "pl-28"

  def indent_class(n) when n >= 5, do: "pl-32"

  def preset_options do
    ReportPeriod.presets()
    |> Enum.map(fn preset ->
      %{id: ReportPeriod.preset_to_param(preset), name: ReportPeriod.label(preset)}
    end)
  end

  def build_dimensions(assigns) do
    %{}
    |> maybe_put_dimension("class", assigns.dimension_class)
    |> maybe_put_dimension("location", assigns.dimension_location)
  end

  defp maybe_put_dimension(map, _key, nil), do: map

  defp maybe_put_dimension(map, _key, ""), do: map

  defp maybe_put_dimension(map, key, value), do: Map.put(map, key, value)

  @doc "Loads a report, or explains that entries without a currency block its totals."
  def load_totals(socket, empty, load) do
    socket |> load.() |> assign(:currency_notice, nil)
  rescue
    error in UnresolvedCurrencyError ->
      socket
      |> assign(empty)
      |> assign(:currency_notice, currency_notice_for(error, socket.assigns[:actor]))
  end

  # Names the entries that block the report, for people who can open the ledger.
  defp currency_notice_for(error, actor) do
    params =
      for {key, %Date{} = date} <- [from: error.start_date, to: error.end_date],
          into: %{currency_status: "unresolved"},
          do: {key, Date.to_iso8601(date)}

    params = if error.account_id, do: Map.put(params, :account, error.account_id), else: params
    readable? = Permissions.permitted_in_tenant?(actor, error.tenant_id, "finance:read")

    entries =
      if readable? do
        filters = %{
          date_from: params[:from],
          date_to: params[:to],
          account_filter: error.account_id,
          status_filter: nil,
          currency_status: "unresolved",
          sort_by: :entry_date,
          sort_order: :asc,
          page: 1
        }

        {entries, _count} = Explorer.entries(error.tenant_id, actor, filters, @notice_entries)
        entries
      else
        []
      end

    %{entry_count: error.entry_count, params: params, entries: entries, readable?: readable?}
  end

  attr(:notice, :map, default: nil)
  attr(:subject, :string, default: "This report")

  @doc "Explains why totals are on hold and links to the exact entries to fix."
  def currency_notice(assigns) do
    ~H"""
    <section :if={@notice} id="report-currency-notice" role="alert"
      class="mx-auto max-w-3xl space-y-4 rounded-xl border border-warning/50 bg-base-100 p-5 text-sm shadow-sm">
      <div class="flex gap-3">
        <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0 text-warning" />
        <div class="space-y-1">
          <h2 class="text-base font-semibold text-base-content">
            {@notice.entry_count} journal {if @notice.entry_count == 1, do: "entry has", else: "entries have"} no currency
          </h2>
          <p class="text-base-content/80">
            {@subject} is on hold because Backfill can’t add {if @notice.entry_count == 1,
              do: "this entry",
              else: "these entries"} to the totals until {if @notice.entry_count == 1, do: "its", else: "their"} currency is confirmed.
          </p>
        </div>
      </div>
      <ul :if={@notice.entries != []} class="divide-y divide-neutral rounded-lg border border-neutral">
        <li :for={entry <- @notice.entries}>
          <.link navigate={~p"/ledger/entries/#{entry.id}?#{@notice.params}"} id={"currency-entry-#{entry.id}"}
            class="flex items-center gap-4 px-4 py-3 hover:bg-base-200">
            <span class="w-24 shrink-0 text-base-content/70">{Formatting.format_date(entry.entry_date)}</span>
            <span class="min-w-0 flex-1 truncate font-medium text-base-content">
              {[RecordDisplay.number(entry), entry.memo] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ") |> then(&if &1 == "", do: "Journal entry", else: &1)}
            </span>
            <span class="tabular-nums text-base-content">{saved_total(entry)}</span>
            <.icon name="hero-chevron-right" class="size-4 shrink-0 text-base-content/50" />
          </.link>
        </li>
      </ul>
      <.link :if={@notice.readable?} id="review-currency-entries" navigate={review_path(@notice)} class="btn btn-primary btn-sm">
        {if @notice.entry_count == 1, do: "Review this entry", else: "Review all #{@notice.entry_count} entries"}
      </.link>
      <p :if={!@notice.readable?} class="text-base-content/70">
        Ask someone with access to the ledger to review {if @notice.entry_count == 1, do: "it", else: "them"}.
      </p>
    </section>
    """
  end

  defp review_path(%{entry_count: 1, entries: [entry], params: params}),
    do: ~p"/ledger/entries/#{entry.id}?#{params}"

  defp review_path(%{params: params}), do: ~p"/ledger?#{params}"

  defp saved_total(entry) do
    entry.lines
    |> Enum.map(&(&1.debit_amount || Decimal.new(0)))
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
    |> saved_amount()
  end

  @doc """
  Shows an amount whose currency is unknown. No currency is implied, and every
  saved digit stays visible because currencies differ in how many they use.
  """
  def saved_amount(%Decimal{} = amount) do
    digits = amount |> Decimal.normalize() |> Decimal.scale() |> max(2)
    CldrNumber.to_string!(amount, format: :standard, fractional_digits: digits)
  end

  @doc "Keeps legacy cash-basis links explicit about the supported accrual report."
  def assign_accounting_method(socket, params) do
    socket = assign(socket, :accounting_method, :accrual)

    if params["method"] in [nil, "accrual"] do
      socket
    else
      Phoenix.LiveView.put_flash(
        socket,
        :error,
        "Cash-basis reports are unavailable. Showing accrual basis."
      )
    end
  end

  def accounting_method_notice(assigns) do
    ~H"""
    <div id="accounting-method-notice" class="text-sm text-base-content/70">
      <span class="font-medium">Accrual basis</span>
      <span class="block text-xs">Cash-basis financial statements are unavailable.</span>
    </div>
    """
  end

  attr(:report, :map, required: true)

  def aging_history_notice(assigns) do
    ~H"""
    <div :if={!@report.historical_complete?} id="aging-history-notice" role="status" class="rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm">
      Historical records are incomplete for {@report.legacy_document_count} documents.
      Those documents use current balances and may omit amounts outstanding on the selected date.
    </div>
    """
  end

  attr(:active, :atom, required: true)
  attr(:preset, :string, default: nil)
  attr(:method, :string, default: nil)
  attr(:year, :integer, default: nil)

  def report_tabs(assigns) do
    params = filter_params(assigns[:preset], assigns[:method], assigns[:year])
    tab_groups = tab_groups(params, assigns.active)
    tabs = Enum.flat_map(tab_groups, & &1)
    active_tab = Enum.find(tabs, & &1.active) || hd(tabs)

    assigns =
      assigns
      |> assign(:tab_groups, tab_groups)
      |> assign(:tabs, tabs)
      |> assign(:active_label, active_tab.label)

    ~H"""
    <div class="mt-2 w-[calc(100vw-3rem)] max-w-md md:w-auto md:max-w-none">
      <details id="report-tab-switcher" class="dropdown w-full md:hidden">
        <summary class="flex w-full cursor-pointer list-none items-center justify-between rounded-lg border border-neutral bg-base-200 px-4 py-3 text-base font-medium text-base-content">
          <span class="truncate">{@active_label}</span>
          <.icon name="hero-chevron-down" class="ml-2 size-4 text-base-content/60" />
        </summary>
        <ul class="dropdown-content menu z-30 mt-2 max-h-96 w-full overflow-y-auto rounded-box border border-neutral bg-base-100 p-2 shadow-lg">
          <li :for={tab <- @tabs}>
            <.link
              navigate={tab.to}
              class={[
                "justify-between",
                tab.active && "active font-medium"
              ]}
            >
              {tab.label}
              <.icon :if={tab.active} name="hero-check" class="size-4" />
            </.link>
          </li>
        </ul>
      </details>

      <div class="hidden rounded-lg border border-neutral bg-base-200 p-1 md:inline-flex">
        <%= for {group, index} <- Enum.with_index(@tab_groups) do %>
          <.tab_divider :if={index > 0} />
          <%= for tab <- group do %>
            <.tab_link label={tab.label} to={tab.to} active={tab.active} />
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  defp tab_groups(params, active) do
    [
      [
        %{
          label: "P&L",
          to: ~p"/reports/profit-and-loss?#{params}",
          active: active == :profit_and_loss
        },
        %{
          label: "P&L by Class",
          to: ~p"/reports/profit-and-loss-by-class?#{params}",
          active: active == :profit_and_loss_by_class
        },
        %{
          label: "P&L by Location",
          to: ~p"/reports/profit-and-loss-by-location?#{params}",
          active: active == :profit_and_loss_by_location
        },
        %{
          label: "Balance Sheet",
          to: ~p"/reports/balance-sheet?#{params}",
          active: active == :balance_sheet
        },
        %{label: "Cash Flow", to: ~p"/reports/cash-flow?#{params}", active: active == :cash_flow},
        %{
          label: "Reconciliation",
          to: ~p"/reports/reconciliation",
          active: active == :reconciliation
        }
      ],
      [
        %{label: "AR Aging", to: ~p"/reports/ar-aging?#{params}", active: active == :ar_aging},
        %{label: "AP Aging", to: ~p"/reports/ap-aging?#{params}", active: active == :ap_aging},
        %{
          label: "Sales Tax",
          to: ~p"/reports/sales-tax-liability?#{params}",
          active: active == :sales_tax_liability
        },
        %{label: "1099", to: ~p"/reports/form-1099?#{params}", active: active == :form_1099}
      ],
      [
        %{
          label: "Revenue Collection",
          to: ~p"/reports/revenue-collection?#{params}",
          active: active == :revenue_collection
        },
        %{
          label: "By Customer",
          to: ~p"/reports/revenue-by-customer?#{params}",
          active: active == :revenue_by_customer
        },
        %{
          label: "By Product",
          to: ~p"/reports/revenue-by-product?#{params}",
          active: active == :revenue_by_product
        }
      ]
    ]
  end

  defp filter_params(preset, method, year) do
    %{}
    |> then(fn p ->
      if preset in [nil, "this_month"], do: p, else: Map.put(p, :preset, preset)
    end)
    |> then(fn p ->
      if method in [nil, "accrual"], do: p, else: Map.put(p, :method, method)
    end)
    |> then(fn p ->
      if year, do: Map.put(p, :year, year), else: p
    end)
  end

  defp tab_divider(assigns) do
    ~H"""
    <div class="mx-1 my-1 w-px bg-neutral"></div>
    """
  end

  attr(:label, :string, required: true)
  attr(:to, :string, required: true)
  attr(:active, :boolean, required: true)

  defp tab_link(assigns) do
    ~H"""
    <.link
      navigate={@to}
      class={[
        "px-4 py-1.5 text-sm rounded-md transition-colors",
        @active && "bg-base-100 text-base-content shadow-sm",
        not @active && "text-base-content/70 hover:text-base-content"
      ]}
    >
      {@label}
    </.link>
    """
  end
end

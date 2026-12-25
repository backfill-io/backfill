# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.TrialBalance do
  @moduledoc """
  Trial balance view logic for the Ledger Explorer.

  Handles event delegation, param application, and helper functions
  for the trial balance view and account detail pane.
  """
  import Phoenix.LiveView, only: [push_patch: 2]
  import Phoenix.Component, only: [assign: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Ledger.Explorer
  alias Backfill.Ledger.Reports.DimensionFilter
  alias BackfillWeb.LedgerExplorerLive.SourceDocuments
  alias BackfillWeb.ReportsLive.Components, as: ReportComponents

  @account_type_order ~w(asset liability equity revenue expense)
  @account_detail_page_size 50

  # ============================================================================
  # Event handlers (return {:noreply, socket})
  # ============================================================================

  def handle_trial_balance_change(%{"as_of" => as_of}, socket) do
    params = Map.put(filters(socket.assigns), "as_of", as_of)
    {:noreply, push_patch(socket, to: ~p"/ledger/trial-balance?#{params}")}
  end

  def handle_trial_balance_select_account(%{"account_id" => account_id}, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/ledger/trial-balance/#{account_id}?#{filters(socket.assigns)}")}
  end

  def handle_trial_balance_clear_account(_params, socket) do
    {:noreply, push_patch(socket, to: ~p"/ledger/trial-balance?#{filters(socket.assigns)}")}
  end

  def filters(assigns) do
    assigns.trial_balance_dimensions
    |> Map.new(fn {key, value} -> {"dimension_#{key}", value} end)
    |> Map.put("as_of", Date.to_iso8601(assigns.trial_balance_as_of))
  end

  def handle_account_detail_prev_page(_params, socket) do
    page = max(1, socket.assigns.account_detail_page - 1)

    socket =
      socket
      |> assign(:account_detail_page, page)
      |> load_account_detail(socket.assigns.trial_balance_selected_account)

    {:noreply, socket}
  end

  def handle_account_detail_next_page(_params, socket) do
    detail = socket.assigns.account_detail
    max_page = detail.total_pages
    page = min(max_page, socket.assigns.account_detail_page + 1)

    socket =
      socket
      |> assign(:account_detail_page, page)
      |> load_account_detail(socket.assigns.trial_balance_selected_account)

    {:noreply, socket}
  end

  # ============================================================================
  # Param application (returns socket)
  # ============================================================================

  def apply_params(socket, params) do
    as_of =
      case params["as_of"] do
        nil -> Date.utc_today()
        "" -> Date.utc_today()
        date_str -> Date.from_iso8601!(date_str)
      end

    dimensions = DimensionFilter.extract_dimension_params(params)
    account_id = if socket.assigns.live_action == :trial_balance_account, do: params["account_id"]

    socket
    |> assign(:trial_balance_as_of, as_of)
    |> assign(:trial_balance_dimensions, dimensions)
    |> ReportComponents.load_totals([trial_balance_report: nil], &load_trial_balance_report/1)
    |> select_trial_balance_account(account_id)
  end

  # ============================================================================
  # Public helpers (called from template)
  # ============================================================================

  def group_trial_balance_rows(rows) do
    grouped = Enum.group_by(rows, & &1.account_type)

    @account_type_order
    |> Enum.filter(&Map.has_key?(grouped, &1))
    |> Enum.map(fn type ->
      type_rows = Map.get(grouped, type, [])

      subtotals =
        Enum.reduce(type_rows, %{debits: Decimal.new(0), credits: Decimal.new(0)}, fn row, acc ->
          %{
            debits: Decimal.add(acc.debits, row.debit_total),
            credits: Decimal.add(acc.credits, row.credit_total)
          }
        end)

      {type, type_rows, subtotals}
    end)
  end

  def display_account_label(%{account_code: code, account_name: name}) when is_binary(code),
    do: "#{code} · #{name}"

  def display_account_label(%{account_name: name}) when is_binary(name), do: name
  def display_account_label(_), do: "-"

  def type_label("asset"), do: "Assets"
  def type_label("liability"), do: "Liabilities"
  def type_label("equity"), do: "Equity"
  def type_label("revenue"), do: "Revenue"
  def type_label("expense"), do: "Expenses"
  def type_label(other), do: String.capitalize(to_string(other))

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp load_trial_balance_report(socket) do
    dimensions = Map.get(socket.assigns, :trial_balance_dimensions, %{})

    report =
      Explorer.trial_balance(
        socket.assigns.tenant.id,
        socket.assigns[:actor],
        socket.assigns.trial_balance_as_of,
        assert_balanced?: false,
        dimensions: dimensions
      )

    assign(socket, :trial_balance_report, report)
  end

  defp select_trial_balance_account(socket, nil) do
    socket
    |> assign(:trial_balance_selected_account, nil)
    |> assign(:account_detail, nil)
    |> assign(:account_detail_page, 1)
    |> assign(:page_title, "Trial Balance")
  end

  defp select_trial_balance_account(socket, account_id) when is_binary(account_id) do
    if is_nil(socket.assigns.trial_balance_report) or Ecto.UUID.cast(account_id) == :error do
      select_trial_balance_account(socket, nil)
    else
      socket
      |> assign(:trial_balance_selected_account, account_id)
      |> assign(:account_detail_page, 1)
      |> load_account_detail(account_id)
    end
  end

  defp load_account_detail(socket, account_id) do
    as_of_date = socket.assigns.trial_balance_report.as_of_date
    page = socket.assigns.account_detail_page

    start_date = ~D[1970-01-01]

    detail =
      Explorer.transactions(
        socket.assigns.tenant.id,
        socket.assigns[:actor],
        account_id,
        start_date,
        as_of_date,
        dimensions: socket.assigns.trial_balance_dimensions,
        page: page,
        page_size: @account_detail_page_size
      )

    transactions =
      SourceDocuments.for_activity(detail.transactions,
        tenant: socket.assigns.tenant.id,
        actor: socket.assigns[:actor]
      )

    socket
    |> assign(:account_detail, %{detail | transactions: transactions})
    |> assign(:page_title, "Account • #{display_account_label(detail)}")
  end
end

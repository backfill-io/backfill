# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.DashboardLive do
  @moduledoc """
  Daily operating screen: KPI strip, bank transactions to approve, cash and
  spend charts, top vendors, recent activity, and AR/AP status.

  Data loads through four independent `assign_async` groups (`:kpis`,
  `:charts`, `:action_queue`, `:activity`) so the page shells immediately and
  each card resolves on its own. Widget visibility and defaults come from the
  tenant's `dashboard_config` (see `Backfill.DashboardConfig`).
  """
  use BackfillWeb, :live_view

  alias Backfill.Dashboard.{DashboardData, SetupChecklist}
  alias Backfill.DashboardConfig
  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankTransactionPostingService
  alias Backfill.Ledger.{CurrencyResolution, UnresolvedCurrencyError}
  alias Backfill.NavCounts
  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.AuditLog
  alias BackfillWeb.Components.Card
  alias BackfillWeb.Components.SetupChecklist, as: SetupChecklistComponent
  alias BackfillWeb.Helpers.Formatting
  alias Phoenix.LiveView.AsyncResult
  alias Decimal

  @valid_cash_periods ~w(90 180 365)
  @action_refresh_debounce_ms 150

  @percent_scale 100

  @impl true
  def mount(params, _session, socket) do
    tenant = socket.assigns[:selected_tenant]
    config = (tenant && tenant.dashboard_config) || %{}

    tenant_user = socket.assigns[:current_tenant_user]

    can_post_transactions =
      Permissions.permitted_in_tenant?(
        socket.assigns[:actor],
        tenant && tenant.id,
        "finance:write"
      )

    is_admin = tenant_user && tenant_user.role == :admin
    show_audit_log = is_admin && DashboardConfig.visible?(config, "audit_log")

    socket =
      socket
      |> assign(:page_title, "Dashboard")
      |> assign(:current_page, :dashboard)
      |> assign(:toolbar_width, :contained)
      |> assign(:dashboard_config, config)
      |> assign(:cash_period, validate_param(params["cash_period"], @valid_cash_periods, "90"))
      |> assign(
        :vendor_window,
        validate_param(
          params["vendor_window"],
          DashboardConfig.vendor_windows(),
          DashboardConfig.default_vendor_window(config)
        )
      )
      |> assign(
        :activity_tab,
        validate_param(
          params["activity_tab"],
          activity_tab_values(show_audit_log),
          DashboardConfig.default_activity_tab(config)
        )
      )
      |> assign(:checklist_dismissed, false)
      |> assign(:currency_unavailable, nil)
      |> assign(:can_post_transactions, can_post_transactions)
      |> assign(:is_admin, is_admin)
      |> assign(:show_audit_log, show_audit_log)
      |> assign(:kpis, AsyncResult.loading())
      |> assign(:charts, AsyncResult.loading())
      |> assign(:action_queue, AsyncResult.loading())
      |> assign(:activity, AsyncResult.loading())
      |> assign(:audit, AsyncResult.loading())
      |> assign(:action_refresh_timer, nil)

    socket =
      if connected?(socket) && tenant do
        Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:bank_accounts")
        Phoenix.PubSub.subscribe(Backfill.PubSub, "inbox:#{tenant.id}")

        currency_unavailable =
          Repo.with_tenant(tenant.id, fn -> currency_unavailable_for(tenant.id) end)

        socket
        |> assign(:currency_unavailable, currency_unavailable)
        |> load_kpis()
        |> load_charts()
        |> load_action_queue()
        |> load_activity()
        |> then(fn socket ->
          if show_audit_log, do: load_audit(socket), else: socket
        end)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    config = socket.assigns.dashboard_config

    cash_period = validate_param(params["cash_period"], @valid_cash_periods, "90")

    vendor_window =
      validate_param(
        params["vendor_window"],
        DashboardConfig.vendor_windows(),
        DashboardConfig.default_vendor_window(config)
      )

    activity_tab =
      validate_param(
        params["activity_tab"],
        activity_tab_values(socket.assigns.show_audit_log),
        DashboardConfig.default_activity_tab(config)
      )

    period_changed? = cash_period != socket.assigns.cash_period
    window_changed? = vendor_window != socket.assigns.vendor_window

    socket =
      socket
      |> assign(:cash_period, cash_period)
      |> assign(:vendor_window, vendor_window)
      |> assign(:activity_tab, activity_tab)

    socket =
      if socket.assigns[:selected_tenant] && connected?(socket) do
        socket
        |> maybe_update_cash_trend(period_changed?)
        |> maybe_update_top_vendors(window_changed?)
      else
        socket
      end

    {:noreply, socket}
  end

  # ============================================================================
  # Events
  # ============================================================================

  @impl true
  def handle_event("set_cash_period", %{"period" => period}, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/dashboard?#{patch_params(socket, %{"cash_period" => period})}")}
  end

  def handle_event("set_vendor_window", %{"window" => window}, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/dashboard?#{patch_params(socket, %{"vendor_window" => window})}"
     )}
  end

  def handle_event("set_activity_tab", %{"tab" => tab}, socket) do
    {:noreply,
     push_patch(socket, to: ~p"/dashboard?#{patch_params(socket, %{"activity_tab" => tab})}")}
  end

  def handle_event("dismiss_checklist", _params, socket) do
    {:noreply, assign(socket, :checklist_dismissed, true)}
  end

  def handle_event(
        "post_transaction",
        _params,
        %{assigns: %{can_post_transactions: false}} = socket
      ) do
    {:noreply, put_flash(socket, :error, "You do not have permission to post transactions")}
  end

  def handle_event("post_transaction", %{"id" => transaction_id}, socket) do
    tenant = socket.assigns.selected_tenant
    actor = socket.assigns[:actor]

    with {:ok, txn} <-
           Banking.get_bank_transaction(transaction_id, tenant: tenant.id, actor: actor),
         :pending <- txn.status,
         {:ok, categorize_params} <-
           BankTransactionPostingService.suggested_categorize_params(txn) do
      case BankTransactionPostingService.categorize_and_post(txn, categorize_params, tenant,
             actor: actor,
             executor_id: "BackfillWeb.DashboardLive/quick_post"
           ) do
        {:ok, _categorized} ->
          {:noreply,
           socket
           |> put_flash(:success, "Transaction posted")
           |> refresh_action_data()}

        {:error, {:post, _transaction, reason}} ->
          {:noreply,
           socket
           |> put_flash(:error, "Posting failed; no changes were applied: #{inspect(reason)}")
           |> refresh_action_data()}
      end
    else
      :incomplete ->
        {:noreply,
         put_flash(socket, :error, "This transaction needs review before it can be posted")}

      status when status in [:posted, :reconciled, :excluded] ->
        {:noreply,
         socket
         |> put_flash(:info, "Transaction was already reviewed")
         |> refresh_action_data()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Transaction not found")}
    end
  end

  # ============================================================================
  # PubSub
  # ============================================================================

  @impl true
  def handle_info({:bank_account_updated, _bank_account_id}, socket) do
    {:noreply, schedule_action_refresh(socket)}
  end

  def handle_info({:task_created, _task}, socket) do
    {:noreply, schedule_action_refresh(socket)}
  end

  def handle_info(:refresh_dashboard_action_data, socket) do
    {:noreply,
     socket
     |> assign(:action_refresh_timer, nil)
     |> refresh_action_data()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # ============================================================================
  # Async data loading
  # ============================================================================

  defp refresh_action_data(socket) do
    socket
    |> load_action_queue()
    |> load_kpis()
  end

  defp schedule_action_refresh(%{assigns: %{action_refresh_timer: nil}} = socket) do
    timer =
      Process.send_after(self(), :refresh_dashboard_action_data, @action_refresh_debounce_ms)

    assign(socket, :action_refresh_timer, timer)
  end

  defp schedule_action_refresh(socket), do: socket

  defp load_kpis(socket) do
    actor = socket.assigns[:actor]
    tenant_id = socket.assigns.selected_tenant.id
    currency_unavailable = socket.assigns.currency_unavailable

    assign_async(socket, :kpis, fn ->
      Repo.with_tenant(tenant_id, fn ->
        {:ok,
         %{
           kpis:
             Map.merge(financial_metrics(tenant_id, currency_unavailable), %{
               invoice_summary: DashboardData.invoice_summary(tenant_id),
               bill_summary: DashboardData.bill_summary(tenant_id),
               pending_transaction_count: NavCounts.pending_bank_transactions(tenant_id, actor),
               inbox_summary: DashboardData.inbox_summary(tenant_id)
             })
         }}
      end)
    end)
  end

  defp load_charts(socket) do
    tenant_id = socket.assigns.selected_tenant.id
    config = socket.assigns.dashboard_config
    days = String.to_integer(socket.assigns.cash_period)
    flow? = DashboardConfig.visible?(config, "cash_flow")
    spend? = DashboardConfig.visible?(config, "spend_breakdown")
    currency_unavailable = socket.assigns.currency_unavailable

    assign_async(socket, :charts, fn ->
      Repo.with_tenant(tenant_id, fn ->
        {:ok,
         %{
           charts: financial_charts(tenant_id, days, flow?, spend?, currency_unavailable)
         }}
      end)
    end)
  end

  defp load_action_queue(socket) do
    actor = socket.assigns[:actor]
    tenant = socket.assigns.selected_tenant

    assign_async(socket, :action_queue, fn ->
      Repo.with_tenant(tenant.id, fn ->
        {:ok,
         %{
           action_queue: %{
             pending_transactions: DashboardData.pending_bank_transactions(tenant.id, actor),
             alert_connectors: DashboardData.unhealthy_connectors(tenant.id),
             setup_checklist: SetupChecklist.compute(tenant, actor)
           }
         }}
      end)
    end)
  end

  defp load_activity(socket) do
    actor = socket.assigns[:actor]
    tenant_id = socket.assigns.selected_tenant.id
    config = socket.assigns.dashboard_config
    days = vendor_window_days(socket.assigns.vendor_window)

    vendors? = DashboardConfig.visible?(config, "top_vendors")
    activity? = DashboardConfig.visible?(config, "recent_activity")
    banks? = DashboardConfig.visible?(config, "bank_accounts")
    ar? = DashboardConfig.visible?(config, "ar_card")
    ap? = DashboardConfig.visible?(config, "ap_card")

    assign_async(socket, :activity, fn ->
      Repo.with_tenant(tenant_id, fn ->
        {:ok,
         %{
           activity: %{
             top_vendors:
               if(vendors?, do: DashboardData.top_vendors(tenant_id, days: days), else: []),
             recent_invoices:
               if(activity?, do: DashboardData.recent_invoices(tenant_id, 8), else: []),
             recent_payments:
               if(activity?, do: DashboardData.recent_payments(tenant_id, 8), else: []),
             recent_bills: if(activity?, do: DashboardData.recent_bills(tenant_id, 8), else: []),
             bank_accounts:
               if(banks?,
                 do: DashboardData.bank_accounts_with_balances(tenant_id, actor),
                 else: []
               ),
             overdue_invoices:
               if(ar?, do: DashboardData.overdue_invoices(tenant_id, 3), else: []),
             overdue_bills: if(ap?, do: DashboardData.overdue_bills(tenant_id, 3), else: [])
           }
         }}
      end)
    end)
  end

  defp load_audit(socket) do
    tenant_id = socket.assigns.selected_tenant.id
    actor = socket.assigns[:actor]

    assign_async(socket, :audit, fn ->
      entries =
        AuditLog
        |> Ash.Query.for_read(:list_for_tenant, %{}, tenant: tenant_id, actor: actor)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(8)
        |> Ash.read!()

      {:ok, %{audit: entries}}
    end)
  end

  defp maybe_update_cash_trend(socket, false), do: socket

  defp maybe_update_cash_trend(
         %{assigns: %{currency_unavailable: currency_unavailable}} = socket,
         true
       )
       when not is_nil(currency_unavailable),
       do: socket

  defp maybe_update_cash_trend(socket, true) do
    charts = socket.assigns.charts

    if charts.ok? do
      tenant_id = socket.assigns.selected_tenant.id
      days = String.to_integer(socket.assigns.cash_period)

      cash_trend =
        Repo.with_tenant(tenant_id, fn ->
          DashboardData.cash_balance_trend(tenant_id, days)
        end)

      socket
      |> assign(:charts, AsyncResult.ok(%{charts.result | cash_trend: cash_trend}))
      |> push_event("update-chart-data", %{
        id: "cash-trend-chart",
        data: format_cash_trend_data(cash_trend)
      })
    else
      load_charts(socket)
    end
  end

  defp maybe_update_top_vendors(socket, false), do: socket

  defp maybe_update_top_vendors(socket, true) do
    activity = socket.assigns.activity

    if activity.ok? do
      tenant_id = socket.assigns.selected_tenant.id
      days = vendor_window_days(socket.assigns.vendor_window)

      top_vendors =
        Repo.with_tenant(tenant_id, fn ->
          DashboardData.top_vendors(tenant_id, days: days)
        end)

      assign(socket, :activity, AsyncResult.ok(%{activity.result | top_vendors: top_vendors}))
    else
      load_activity(socket)
    end
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div class="max-w-7xl mx-auto px-4 py-6 space-y-6">
      <%= if @selected_tenant do %>
        <%!-- Welcome Header --%>
        <div class="space-y-4">
          <div class="flex items-center justify-between">
            <h1 class="text-3xl font-semibold text-base-content">
              <%= if @current_user && @current_user.name do %>
                Welcome, {@current_user.name}
              <% else %>
                Welcome to Backfill
              <% end %>
            </h1>
          </div>

          <%!-- Quick Actions --%>
          <div class="flex flex-wrap items-center gap-3">
            <button
              type="button"
              phx-click={JS.dispatch("phx:trigger-upload")}
              class="inline-flex items-center gap-2 px-5 py-2 text-sm font-medium rounded-full bg-primary text-primary-content hover:bg-primary/90 transition-colors"
            >
              <.icon name="hero-document-magnifying-glass" class="size-4" /> Scan Document
            </button>
            <.link
              navigate={~p"/invoices/new"}
              class="inline-flex items-center gap-2 px-5 py-2 text-sm font-medium rounded-full bg-base-300 text-base-content hover:bg-base-300/80 transition-colors"
            >
              <.icon name="hero-plus" class="size-4" /> New Invoice
            </.link>
            <.link
              navigate={~p"/expenses/new"}
              class="inline-flex items-center gap-2 px-5 py-2 text-sm font-medium rounded-full bg-base-300 text-base-content hover:bg-base-300/80 transition-colors"
            >
              <.icon name="hero-receipt-percent" class="size-4" /> New Expense
            </.link>
            <.link
              navigate={~p"/inbox"}
              class="inline-flex items-center gap-2 px-5 py-2 text-sm font-medium rounded-full bg-base-300 text-base-content hover:bg-base-300/80 transition-colors"
            >
              <.icon name="hero-inbox" class="size-4" /> Review Inbox
            </.link>
          </div>
        </div>

        <%!-- Connector health alert --%>
        <.async_result :let={queue} assign={@action_queue}>
          <div
            :if={queue.alert_connectors != []}
            class="flex items-center gap-3 rounded-xl border border-warning/40 bg-warning/10 px-4 py-3"
          >
            <.icon name="hero-exclamation-triangle" class="size-5 text-warning shrink-0" />
            <p class="text-sm text-base-content/80 flex-1">
              {connector_alert_message(queue.alert_connectors)}
            </p>
            <.link
              navigate={~p"/connectors"}
              class="text-sm text-primary hover:underline shrink-0"
            >
              View connectors
            </.link>
          </div>
        </.async_result>

        <%!-- Setup Checklist --%>
        <.async_result :let={queue} assign={@action_queue}>
          <SetupChecklistComponent.setup_checklist
            :if={!@checklist_dismissed}
            checklist={queue.setup_checklist}
            tenant_id={@selected_tenant.id}
          />
        </.async_result>

        <div
          :if={@currency_unavailable}
          id="currency-unavailable-banner"
          class="flex items-start gap-3 rounded-xl border border-warning/40 bg-warning/10 px-4 py-3"
        >
          <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0 text-warning" />
          <div class="flex-1">
            <p class="text-sm font-semibold text-base-content">Financial totals unavailable</p>
            <p class="mt-0.5 text-sm text-base-content/70">
              {@currency_unavailable.entry_count} journal {if(
                @currency_unavailable.entry_count == 1,
                do: "entry needs",
                else: "entries need"
              )} currency classification before Backfill can calculate functional-currency totals.
              No entries were changed or omitted.
            </p>
            <p :if={!@is_admin} class="mt-1 text-xs text-base-content/60">
              Ask a tenant administrator to review the affected journal entries.
            </p>
          </div>
          <.link
            :if={@is_admin}
            navigate={~p"/ledger"}
            class="shrink-0 text-sm font-medium text-primary hover:underline"
          >
            Review ledger
          </.link>
        </div>

        <%!-- KPI Strip --%>
        <.async_result :let={kpis} assign={@kpis}>
          <:loading>
            <div class="grid gap-4 grid-cols-2 lg:grid-cols-5">
              <div :for={_i <- 1..5} class="h-24 rounded-xl bg-base-200 animate-pulse"></div>
            </div>
          </:loading>
          <:failed>
            <p class="text-sm text-error">Couldn't load key metrics. Refresh to try again.</p>
          </:failed>
          <div class="grid gap-4 grid-cols-2 lg:grid-cols-5">
            <.kpi_tile
              label="Cash"
              icon="hero-banknotes"
              icon_class="bg-primary/10 text-primary"
              value={
                if(@currency_unavailable,
                  do: "Unavailable",
                  else:
                    Formatting.format_currency(
                      kpis.cash_balance,
                      @selected_tenant.functional_currency
                    )
                )
              }
              value_class={if(@currency_unavailable, do: "text-warning", else: "text-base-content")}
              sub={if(@currency_unavailable, do: "Currency setup required", else: "Ledger balance")}
              navigate={~p"/reports"}
            />
            <.kpi_tile
              label="Net income"
              icon="hero-arrow-trending-up"
              value={
                if(@currency_unavailable,
                  do: "Unavailable",
                  else:
                    Formatting.format_currency(
                      kpis.income_statement.net_income,
                      @selected_tenant.functional_currency
                    )
                )
              }
              value_class={if(@currency_unavailable, do: "text-warning", else: "text-base-content")}
              sub={if(@currency_unavailable, do: "Currency setup required", else: "This month")}
              navigate={~p"/reports"}
            />
            <.kpi_tile
              label="Receivables"
              icon="hero-arrow-down-left"
              value={format_summary_amount(kpis.invoice_summary)}
              sub={overdue_sub(kpis.invoice_summary)}
              sub_class={overdue_sub_class(kpis.invoice_summary)}
              navigate={~p"/invoices"}
            />
            <.kpi_tile
              label="Payables"
              icon="hero-arrow-up-right"
              value={format_summary_amount(kpis.bill_summary)}
              sub={overdue_sub(kpis.bill_summary)}
              sub_class={overdue_sub_class(kpis.bill_summary)}
              navigate={~p"/vendor-bills"}
            />
            <.kpi_tile
              label="Needs review"
              icon="hero-clipboard-document-check"
              icon_class={
                if kpis.pending_transaction_count + kpis.inbox_summary.open_count > 0,
                  do: "bg-warning/15 text-warning",
                  else: "bg-base-200 text-base-content/60"
              }
              value={"#{kpis.pending_transaction_count + kpis.inbox_summary.open_count}"}
              value_class={
                if kpis.pending_transaction_count + kpis.inbox_summary.open_count > 0,
                  do: "text-warning",
                  else: "text-base-content"
              }
              sub={"#{kpis.pending_transaction_count} transactions · #{kpis.inbox_summary.open_count} inbox"}
              navigate={~p"/inbox"}
            />
          </div>
        </.async_result>

        <%!-- Main Two-Column Grid --%>
        <div class="grid gap-6 lg:grid-cols-3">
          <%!-- Left Column (2/3): cash, approvals, charts, activity --%>
          <div class="lg:col-span-2 space-y-6">
            <%!-- Cash Balance --%>
            <.async_result :let={charts} assign={@charts}>
              <:loading>
                <div class="h-80 rounded-xl bg-base-200 animate-pulse"></div>
              </:loading>
              <:failed>
                <p class="text-sm text-error">Couldn't load cash data.</p>
              </:failed>
              <Card.card :if={is_nil(@currency_unavailable)}>
                <:header>
                  <div class="flex items-center justify-between w-full">
                    <div>
                      <h2 class="text-sm font-semibold text-base-content/80">Cash</h2>
                      <p class="text-xs text-base-content/50">Total cash balance from ledger</p>
                    </div>
                    <div class="inline-flex rounded-lg border border-neutral bg-base-200 p-0.5">
                      <button
                        :for={
                          {label, value} <- [
                            {"90d", "90"},
                            {"6m", "180"},
                            {"1y", "365"}
                          ]
                        }
                        type="button"
                        phx-click="set_cash_period"
                        phx-value-period={value}
                        class={[
                          "px-2.5 py-1 text-xs rounded-md transition-colors",
                          @cash_period == value && "bg-base-100 text-base-content shadow-sm",
                          @cash_period != value && "text-base-content/50 hover:text-base-content"
                        ]}
                      >
                        {label}
                      </button>
                    </div>
                  </div>
                </:header>
                <% {closing_balance, trend_percent} = cash_trend_summary(charts.cash_trend) %>
                <div class="flex items-baseline gap-4">
                  <span class="text-3xl font-bold text-base-content tabular-nums">
                    {Formatting.format_currency(
                      closing_balance,
                      @selected_tenant.functional_currency
                    )}
                  </span>
                  <.trend_badge trend={trend_percent} />
                </div>
                <div
                  id="cash-trend-chart"
                  phx-hook="RechartsChart"
                  phx-update="ignore"
                  data-chart-type="cash-trend"
                  data-chart-currency={@selected_tenant.functional_currency}
                  data-chart-data={Jason.encode!(format_cash_trend_data(charts.cash_trend))}
                  class="h-[220px] mt-4"
                >
                  <div class="h-full flex items-center justify-center text-base-content/30">
                    <p class="text-sm">Loading chart...</p>
                  </div>
                </div>
              </Card.card>
            </.async_result>

            <%!-- To Approve: pending bank transactions --%>
            <.async_result :let={queue} assign={@action_queue}>
              <:loading>
                <div class="h-40 rounded-xl bg-base-200 animate-pulse"></div>
              </:loading>
              <:failed>
                <p class="text-sm text-error">Couldn't load transactions to approve.</p>
              </:failed>
              <Card.card id="dashboard-to-approve" inner_block_class={
                if(queue.pending_transactions == [], do: "p-6", else: "p-6 py-0")
              }>
                <:header>
                  <div class="flex items-center justify-between w-full">
                    <div>
                      <h2 class="text-sm font-semibold text-base-content/80">To Approve</h2>
                      <p class="text-xs text-base-content/50">
                        Imported bank transactions waiting for review
                      </p>
                    </div>
                    <.link navigate={~p"/banking"} class="text-sm text-primary hover:underline">
                      Go to Banking
                    </.link>
                  </div>
                </:header>
                <%= if Enum.empty?(queue.pending_transactions) do %>
                  <div class="flex items-center gap-2 py-1 text-sm text-base-content/60">
                    <.icon name="hero-check-circle" class="size-5 text-success" />
                    All transactions reviewed
                  </div>
                <% else %>
                  <ul class="divide-y divide-neutral -mx-6">
                    <li :for={txn <- queue.pending_transactions} class="px-6 py-3">
                      <div class="flex items-center gap-4">
                        <div class="min-w-0 flex-1">
                          <p class="text-sm font-medium text-base-content truncate">
                            {txn.merchant_name || txn.description || "Transaction"}
                          </p>
                          <p class="text-xs text-base-content/50">
                            {Formatting.format_date(txn.posted_at)}
                            <span :if={txn.bank_account_name}>· {txn.bank_account_name}</span>
                          </p>
                        </div>
                        <span
                          :if={txn.suggested_account_name}
                          class="hidden sm:inline-flex items-center gap-1 px-2 py-0.5 text-xs rounded-full bg-base-200 text-base-content/70"
                        >
                          <.icon name="hero-sparkles" class="size-3" />
                          {txn.suggested_account_name}
                        </span>
                        <span class={[
                          "text-sm font-semibold shrink-0 tabular-nums",
                          amount_class(txn.amount)
                        ]}>
                          {format_native_amount(txn.amount, txn.currency, show_sign: true)}
                        </span>
                        <%= if @can_post_transactions and BankTransactionPostingService.suggestion_complete?(txn) do %>
                          <button
                            type="button"
                            phx-click="post_transaction"
                            phx-value-id={txn.id}
                            phx-disable-with="Posting..."
                            class="shrink-0 px-3 py-1 text-xs font-medium rounded-full bg-primary text-primary-content hover:bg-primary/90 transition-colors"
                          >
                            Post
                          </button>
                        <% else %>
                          <.link
                            navigate={txn_review_path(txn)}
                            class="shrink-0 px-3 py-1 text-xs font-medium rounded-full border border-neutral text-base-content/70 hover:bg-base-200 hover:text-base-content transition-colors"
                          >
                            Review
                          </.link>
                        <% end %>
                      </div>
                    </li>
                  </ul>
                <% end %>
              </Card.card>
            </.async_result>

            <.async_result
              :let={charts}
              :if={
                DashboardConfig.visible?(@dashboard_config, "cash_flow") or
                  DashboardConfig.visible?(@dashboard_config, "spend_breakdown")
              }
              assign={@charts}
            >
              <:loading>
                <div class="h-72 rounded-xl bg-base-200 animate-pulse"></div>
              </:loading>
              <:failed>
                <p class="text-sm text-error">Couldn't load chart data.</p>
              </:failed>
              <%!-- Cash Flow Card --%>
              <Card.card
                :if={
                  is_nil(@currency_unavailable) and
                    DashboardConfig.visible?(@dashboard_config, "cash_flow")
                }
              >
                <:header>
                  <div>
                    <h2 class="text-sm font-semibold text-base-content/80">Cash Flow</h2>
                    <p class="text-xs text-base-content/50">Money in and out by month</p>
                  </div>
                </:header>
                <div
                  id="cash-flow-chart"
                  phx-hook="RechartsChart"
                  phx-update="ignore"
                  data-chart-type="cash-flow"
                  data-chart-currency={@selected_tenant.functional_currency}
                  data-chart-data={Jason.encode!(format_cash_flow_data(charts.cash_flow))}
                  class="h-[280px]"
                >
                  <div class="h-full flex items-center justify-center text-base-content/30">
                    <p class="text-sm">Loading chart...</p>
                  </div>
                </div>
              </Card.card>

              <%!-- Spend Breakdown Card --%>
              <Card.card
                :if={
                  is_nil(@currency_unavailable) and
                    DashboardConfig.visible?(@dashboard_config, "spend_breakdown")
                }
              >
                <:header>
                  <div>
                    <h2 class="text-sm font-semibold text-base-content/80">Spend</h2>
                    <p class="text-xs text-base-content/50">Expenses by account this month</p>
                  </div>
                </:header>
                <%= if Enum.empty?(charts.expenses_by_category) do %>
                  <p class="text-sm text-base-content/50 py-8 text-center">
                    No expenses this month.
                  </p>
                <% else %>
                  <div class="grid gap-6 md:grid-cols-2 items-center">
                    <div
                      id="expense-breakdown-chart"
                      phx-hook="RechartsChart"
                      phx-update="ignore"
                      data-chart-type="expense-breakdown"
                      data-chart-currency={@selected_tenant.functional_currency}
                      data-chart-data={
                        Jason.encode!(format_expense_data(charts.expenses_by_category))
                      }
                      class="h-[240px]"
                    >
                      <div class="h-full flex items-center justify-center text-base-content/30">
                        <p class="text-sm">Loading chart...</p>
                      </div>
                    </div>
                    <ul class="space-y-2">
                      <li
                        :for={row <- expense_breakdown_rows(charts.expenses_by_category)}
                        class="flex items-center justify-between text-sm"
                      >
                        <span class="text-base-content/70 truncate">{row.category}</span>
                        <span class="font-medium text-base-content shrink-0 ml-3 tabular-nums">
                          {Formatting.format_currency(
                            row.amount,
                            @selected_tenant.functional_currency
                          )}
                          <span class="text-xs text-base-content/40 font-normal ml-1">
                            {row.percent}%
                          </span>
                        </span>
                      </li>
                    </ul>
                  </div>
                <% end %>
              </Card.card>
            </.async_result>

            <%!-- Recent Activity --%>
            <.async_result
              :let={activity}
              :if={DashboardConfig.visible?(@dashboard_config, "recent_activity")}
              assign={@activity}
            >
              <:loading>
                <div class="h-64 rounded-xl bg-base-200 animate-pulse"></div>
              </:loading>
              <Card.card inner_block_class="p-6 py-0">
                <:header>
                  <div class="flex items-center justify-between w-full">
                    <div>
                      <h2 class="text-sm font-semibold text-base-content/80">Recent Activity</h2>
                    </div>
                    <div class="inline-flex rounded-lg border border-neutral bg-base-200 p-0.5">
                      <button
                        :for={{label, tab} <- activity_tab_options(@show_audit_log)}
                        type="button"
                        phx-click="set_activity_tab"
                        phx-value-tab={tab}
                        class={[
                          "px-2.5 py-1 text-xs rounded-md transition-colors",
                          @activity_tab == tab && "bg-base-100 text-base-content shadow-sm",
                          @activity_tab != tab && "text-base-content/50 hover:text-base-content"
                        ]}
                      >
                        {label}
                      </button>
                    </div>
                  </div>
                </:header>
                <%= case @activity_tab do %>
                  <% "audit" -> %>
                    <.async_result :let={audit} assign={@audit}>
                      <:loading>
                        <div class="py-4">
                          <div class="h-24 rounded-lg bg-base-200 animate-pulse"></div>
                        </div>
                      </:loading>
                      <ul class="divide-y divide-neutral -mx-6">
                        <li :for={entry <- audit}>
                          <.link
                            navigate={~p"/audit-log/#{entry.id}"}
                            class="flex items-center gap-3 px-6 py-2.5 hover:bg-base-200"
                          >
                            <span class="size-1.5 rounded-full bg-primary/60 shrink-0"></span>
                            <span class="text-sm text-base-content/80 truncate flex-1">
                              {entry.summary}
                            </span>
                            <span class="text-xs text-base-content/50 shrink-0 hidden sm:inline">
                              {entry.actor_label || entry.actor_type}
                            </span>
                            <span class="text-xs text-base-content/40 shrink-0">
                              {Formatting.format_relative(entry.inserted_at)}
                            </span>
                          </.link>
                        </li>
                        <li :if={audit != []}>
                          <.link
                            navigate={~p"/audit-log"}
                            class="block px-6 py-2.5 text-sm text-primary hover:bg-base-200"
                          >
                            View full audit log
                          </.link>
                        </li>
                        <li
                          :if={audit == []}
                          class="px-6 py-6 text-sm text-base-content/50 text-center"
                        >
                          No activity recorded yet.
                        </li>
                      </ul>
                    </.async_result>
                  <% "payments" -> %>
                    <ul class="divide-y divide-neutral -mx-6">
                      <li :for={payment <- activity.recent_payments}>
                        <.link
                          navigate={~p"/payments/#{payment.id}"}
                          class="flex items-center justify-between px-6 py-2.5 hover:bg-base-200"
                        >
                          <div class="min-w-0">
                            <p class="text-sm font-medium text-base-content truncate">
                              {payment.customer_name || "Payment"}
                            </p>
                            <p class="text-xs text-base-content/50 truncate">
                              {payment.payment_method || "—"} · {Formatting.format_relative(
                                payment.occurred_at
                              )}
                            </p>
                          </div>
                          <div class="text-right shrink-0 ml-4">
                            <p class="text-sm font-semibold text-base-content tabular-nums">
                              {format_native_amount(payment.amount, payment.currency)}
                            </p>
                            <.status_badge status={payment.status} />
                          </div>
                        </.link>
                      </li>
                      <li
                        :if={activity.recent_payments == []}
                        class="px-6 py-6 text-sm text-base-content/50 text-center"
                      >
                        No payments yet.
                      </li>
                    </ul>
                  <% "bills" -> %>
                    <ul class="divide-y divide-neutral -mx-6">
                      <li :for={bill <- activity.recent_bills}>
                        <.link
                          navigate={~p"/vendor-bills/#{bill.id}"}
                          class="flex items-center justify-between px-6 py-2.5 hover:bg-base-200"
                        >
                          <div class="min-w-0">
                            <p class="text-sm font-medium text-base-content truncate">
                              {bill.document_number || "Bill"}
                            </p>
                            <p class="text-xs text-base-content/50 truncate">
                              {bill.vendor_name || "Unassigned"} · {Formatting.format_date(
                                bill.document_date || bill.inserted_at
                              )}
                            </p>
                          </div>
                          <div class="text-right shrink-0 ml-4">
                            <p class="text-sm font-semibold text-base-content tabular-nums">
                              {format_native_amount(bill.total_amount, bill.currency)}
                            </p>
                            <.status_badge status={bill.payment_status} />
                          </div>
                        </.link>
                      </li>
                      <li
                        :if={activity.recent_bills == []}
                        class="px-6 py-6 text-sm text-base-content/50 text-center"
                      >
                        No bills yet.
                      </li>
                    </ul>
                  <% _ -> %>
                    <ul class="divide-y divide-neutral -mx-6">
                      <li :for={invoice <- activity.recent_invoices}>
                        <.link
                          navigate={~p"/invoices/#{invoice.id}"}
                          class="flex items-center justify-between px-6 py-2.5 hover:bg-base-200"
                        >
                          <div class="min-w-0">
                            <p class="text-sm font-medium text-base-content truncate">
                              {invoice.document_number || "Invoice"}
                            </p>
                            <p class="text-xs text-base-content/50 truncate">
                              {invoice.customer_name || "No customer"} · {Formatting.format_date(
                                invoice.document_date || invoice.inserted_at
                              )}
                            </p>
                          </div>
                          <div class="text-right shrink-0 ml-4">
                            <p class="text-sm font-semibold text-base-content tabular-nums">
                              {format_native_amount(invoice.total_amount, invoice.currency)}
                            </p>
                            <.status_badge status={invoice.payment_status} />
                          </div>
                        </.link>
                      </li>
                      <li
                        :if={activity.recent_invoices == []}
                        class="px-6 py-6 text-sm text-base-content/50 text-center"
                      >
                        No invoices yet.
                      </li>
                    </ul>
                <% end %>
              </Card.card>
            </.async_result>
          </div>

          <%!-- Right Column: Status Lists (1/3 width) --%>
          <div class="space-y-6">
            <%!-- Bank Accounts --%>
            <.async_result
              :let={activity}
              :if={DashboardConfig.visible?(@dashboard_config, "bank_accounts")}
              assign={@activity}
            >
              <:loading>
                <div class="h-40 rounded-xl bg-base-200 animate-pulse"></div>
              </:loading>
              <Card.card id="dashboard-bank-accounts" inner_block_class="p-6 py-0">
                <:header>
                  <div class="flex items-center justify-between w-full">
                    <div>
                      <h2 class="text-sm font-semibold text-base-content/80">Bank Accounts</h2>
                      <p class="text-xs text-base-content/50">
                        {account_count_label(activity.bank_accounts)}
                      </p>
                    </div>
                    <.link navigate={~p"/banking"} class="text-sm text-primary hover:underline">
                      View all
                    </.link>
                  </div>
                </:header>
                <%= if Enum.empty?(activity.bank_accounts) do %>
                  <p class="text-sm text-base-content/50 py-6">
                    No bank accounts yet. <.link navigate={~p"/banking"}>Link an account.</.link>
                  </p>
                <% else %>
                  <ul class="divide-y divide-neutral -mx-6">
                    <%= for account <- top_bank_accounts(activity.bank_accounts) do %>
                      <li class="px-6 py-3">
                        <div class="flex items-center justify-between">
                          <div class="min-w-0 flex-1">
                            <p class="text-sm font-medium text-base-content truncate">
                              {account.name}
                            </p>
                            <p class="text-xs text-base-content/50">
                              {account_type_label(account.account_type)}
                              <%= if account.mask do %>
                                <span class="ml-1">...{account.mask}</span>
                              <% end %>
                            </p>
                          </div>
                          <div class="text-right">
                            <p class="text-sm font-semibold text-base-content tabular-nums">
                              {format_native_amount(account.current_balance, account.currency)}
                            </p>
                          </div>
                        </div>
                      </li>
                    <% end %>
                  </ul>
                <% end %>
              </Card.card>
            </.async_result>

            <%!-- Inbox Quick Look --%>
            <.async_result
              :let={kpis}
              :if={DashboardConfig.visible?(@dashboard_config, "inbox")}
              assign={@kpis}
            >
              <:loading>
                <div class="h-40 rounded-xl bg-base-200 animate-pulse"></div>
              </:loading>
              <Card.card>
                <:header>
                  <div class="flex items-center justify-between w-full">
                    <div>
                      <h2 class="text-sm font-semibold text-base-content/80">Inbox</h2>
                      <p class="text-xs text-base-content/50">Items needing attention</p>
                    </div>
                    <.link navigate={~p"/inbox"} class="text-sm text-primary hover:underline">
                      View all
                    </.link>
                  </div>
                </:header>
                <%= if Enum.empty?(kpis.inbox_summary.recent_tasks) do %>
                  <div class="flex flex-col items-center justify-center py-4 text-center">
                    <.icon name="hero-inbox" class="size-8 text-base-content/20 mb-2" />
                    <p class="text-sm font-medium text-base-content/60">You're all caught up</p>
                    <p class="text-xs text-base-content/40">No items need your attention</p>
                  </div>
                <% else %>
                  <ul class="space-y-0.5">
                    <%= for task <- kpis.inbox_summary.recent_tasks do %>
                      <li>
                        <.link
                          navigate={~p"/inbox?id=#{task.id}"}
                          class="flex items-center gap-2.5 text-sm hover:bg-base-200 rounded px-2 py-1.5 -mx-2"
                        >
                          <.icon
                            name={inbox_task_icon(task.task_type)}
                            class={"size-4 shrink-0 #{inbox_task_icon_color(task.task_type)}"}
                          />
                          <span class="text-base-content/70 truncate flex-1">
                            {task.title}
                          </span>
                          <span class="text-xs text-base-content/40 shrink-0">
                            {Formatting.format_relative(task.inserted_at)}
                          </span>
                        </.link>
                      </li>
                    <% end %>
                  </ul>
                <% end %>
              </Card.card>
            </.async_result>

            <%!-- Invoices (AR) --%>
            <Card.card :if={DashboardConfig.visible?(@dashboard_config, "ar_card")}>
              <:header>
                <div class="flex items-center justify-between w-full">
                  <div>
                    <h2 class="text-sm font-semibold text-base-content/80">Invoices</h2>
                    <p class="text-xs text-base-content/50">Accounts receivable</p>
                  </div>
                  <.link navigate={~p"/invoices"} class="text-sm text-primary hover:underline">
                    View all
                  </.link>
                </div>
              </:header>
              <div class="space-y-4">
                <.async_result :let={kpis} assign={@kpis}>
                  <:loading>
                    <div class="h-10 rounded bg-base-200 animate-pulse"></div>
                  </:loading>
                  <div class="flex items-center justify-between text-sm">
                    <span class="text-base-content/70">Open invoices</span>
                    <span class="font-semibold text-base-content">
                      {format_summary_amount(kpis.invoice_summary)}
                      <span class="text-base-content/50 font-normal">
                        ({kpis.invoice_summary.total_count})
                      </span>
                    </span>
                  </div>
                  <div
                    :if={kpis.invoice_summary.overdue_count > 0}
                    class="flex items-center justify-between text-sm mt-4"
                  >
                    <span class="text-error">Overdue</span>
                    <span class="font-semibold text-error">
                      {format_summary_amount(kpis.invoice_summary, :overdue_amount)}
                      <span class="font-normal">
                        ({kpis.invoice_summary.overdue_count})
                      </span>
                    </span>
                  </div>
                </.async_result>
                <.async_result :let={activity} assign={@activity}>
                  <div :if={activity.overdue_invoices != []} class="pt-2 border-t border-neutral">
                    <p class="text-xs text-base-content/50 mb-2">Overdue invoices</p>
                    <ul class="space-y-2">
                      <li
                        :for={invoice <- activity.overdue_invoices}
                        class="flex items-center justify-between text-sm"
                      >
                        <span class="text-base-content/70 truncate">
                          {invoice.document_number || "Invoice"}
                        </span>
                        <span class="font-medium text-base-content">
                          {Formatting.format_currency(invoice.total_amount, invoice.currency)}
                        </span>
                      </li>
                    </ul>
                  </div>
                </.async_result>
              </div>
            </Card.card>

            <%!-- Bills (AP) --%>
            <Card.card :if={DashboardConfig.visible?(@dashboard_config, "ap_card")}>
              <:header>
                <div class="flex items-center justify-between w-full">
                  <div>
                    <h2 class="text-sm font-semibold text-base-content/80">Bills</h2>
                    <p class="text-xs text-base-content/50">Accounts payable</p>
                  </div>
                  <.link
                    navigate={~p"/vendor-bills"}
                    class="text-sm text-primary hover:underline"
                  >
                    View all
                  </.link>
                </div>
              </:header>
              <div class="space-y-4">
                <.async_result :let={kpis} assign={@kpis}>
                  <:loading>
                    <div class="h-10 rounded bg-base-200 animate-pulse"></div>
                  </:loading>
                  <div class="flex items-center justify-between text-sm">
                    <span class="text-base-content/70">Open bills</span>
                    <span class="font-semibold text-base-content">
                      {format_summary_amount(kpis.bill_summary)}
                      <span class="text-base-content/50 font-normal">
                        ({kpis.bill_summary.total_count})
                      </span>
                    </span>
                  </div>
                  <div
                    :if={kpis.bill_summary.overdue_count > 0}
                    class="flex items-center justify-between text-sm mt-4"
                  >
                    <span class="text-error">Overdue</span>
                    <span class="font-semibold text-error">
                      {format_summary_amount(kpis.bill_summary, :overdue_amount)}
                      <span class="font-normal">
                        ({kpis.bill_summary.overdue_count})
                      </span>
                    </span>
                  </div>
                </.async_result>
                <.async_result :let={activity} assign={@activity}>
                  <div :if={activity.overdue_bills != []} class="pt-2 border-t border-neutral">
                    <p class="text-xs text-base-content/50 mb-2">Overdue bills</p>
                    <ul class="space-y-2">
                      <li
                        :for={bill <- activity.overdue_bills}
                        class="flex items-center justify-between text-sm"
                      >
                        <span class="text-base-content/70 truncate">
                          {bill.document_number || "Bill"}
                        </span>
                        <span class="font-medium text-base-content">
                          {Formatting.format_currency(bill.total_amount, bill.currency)}
                        </span>
                      </li>
                    </ul>
                  </div>
                </.async_result>
              </div>
            </Card.card>

            <%!-- Top Vendors --%>
            <.async_result
              :let={activity}
              :if={DashboardConfig.visible?(@dashboard_config, "top_vendors")}
              assign={@activity}
            >
              <:loading>
                <div class="h-56 rounded-xl bg-base-200 animate-pulse"></div>
              </:loading>
              <Card.card>
                <:header>
                  <div class="flex items-center justify-between w-full">
                    <div>
                      <h2 class="text-sm font-semibold text-base-content/80">Top Vendors</h2>
                      <p class="text-xs text-base-content/50">Bills and expenses by vendor</p>
                    </div>
                    <div class="inline-flex rounded-lg border border-neutral bg-base-200 p-0.5">
                      <button
                        :for={
                          {label, value} <- [
                            {"30d", "30"},
                            {"90d", "90"},
                            {"YTD", "ytd"}
                          ]
                        }
                        type="button"
                        phx-click="set_vendor_window"
                        phx-value-window={value}
                        class={[
                          "px-2 py-1 text-xs rounded-md transition-colors",
                          @vendor_window == value && "bg-base-100 text-base-content shadow-sm",
                          @vendor_window != value &&
                            "text-base-content/50 hover:text-base-content"
                        ]}
                      >
                        {label}
                      </button>
                    </div>
                  </div>
                </:header>
                <%= if Enum.empty?(activity.top_vendors) do %>
                  <div class="flex flex-col items-center justify-center py-6 text-center">
                    <.icon name="hero-building-storefront" class="size-8 text-base-content/20 mb-2" />
                    <p class="text-sm text-base-content/50">No vendor spend in this period.</p>
                    <p class="text-xs text-base-content/40">
                      Bills and expenses will rank vendors here.
                    </p>
                  </div>
                <% else %>
                  <ul class="space-y-3">
                    <li :for={vendor <- activity.top_vendors}>
                      <div class="flex items-center justify-between text-sm gap-3">
                        <%= if vendor.vendor_uuid do %>
                          <.link
                            navigate={~p"/vendors/#{vendor.vendor_uuid}"}
                            class="text-base-content/80 hover:text-primary truncate"
                          >
                            {vendor.vendor_name}
                          </.link>
                        <% else %>
                          <span class={[
                            "truncate",
                            if(vendor.rollup,
                              do: "text-base-content/50",
                              else: "text-base-content/70"
                            )
                          ]}>
                            {vendor.vendor_name}
                          </span>
                        <% end %>
                        <span class={[
                          "font-medium shrink-0 tabular-nums",
                          if(vendor.rollup, do: "text-base-content/60", else: "text-base-content")
                        ]}>
                          {format_native_amount(vendor.total, vendor.currency)}
                        </span>
                      </div>
                      <div class="mt-1 h-1.5 rounded-full bg-base-200 overflow-hidden">
                        <div
                          class={[
                            "h-full rounded-full",
                            if(vendor.rollup, do: "bg-base-content/20", else: "bg-primary/70")
                          ]}
                          style={"width: #{share_percent(vendor.share)}%"}
                        >
                        </div>
                      </div>
                    </li>
                  </ul>
                <% end %>
              </Card.card>
            </.async_result>
          </div>
        </div>
      <% else %>
        <Card.card variant="empty">
          <div class="text-center py-8">
            <.icon name="hero-building-office-2" class="size-12 mx-auto text-base-content/30 mb-4" />
            <p class="text-lg font-medium text-base-content/70">Select a tenant</p>
            <p class="text-sm text-base-content/50 mt-1">
              Choose a tenant from the sidebar to view the financial dashboard.
            </p>
          </div>
        </Card.card>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Components
  # ============================================================================

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)
  attr(:value_class, :string, default: "text-base-content")
  attr(:sub, :string, default: nil)
  attr(:sub_class, :string, default: "text-base-content/50")
  attr(:icon, :string, required: true)
  attr(:icon_class, :string, default: "bg-base-200 text-base-content/60")
  attr(:navigate, :any, required: true)

  defp kpi_tile(assigns) do
    ~H"""
    <.link
      navigate={@navigate}
      class="block rounded-xl border border-neutral/50 bg-base-100 shadow-sm p-4 hover:border-primary/40 hover:shadow-md transition-all"
    >
      <div class="flex items-center gap-2">
        <span class={[
          "flex size-7 items-center justify-center rounded-lg shrink-0",
          @icon_class
        ]}>
          <.icon name={@icon} class="size-4" />
        </span>
        <p class="text-xs font-medium text-base-content/50 uppercase tracking-wider truncate">
          {@label}
        </p>
      </div>
      <p class={["text-2xl font-bold mt-2 tabular-nums truncate", @value_class]}>{@value}</p>
      <p :if={@sub} class={["text-xs mt-0.5 truncate", @sub_class]}>{@sub}</p>
    </.link>
    """
  end

  attr(:status, :atom, default: nil)

  defp status_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex px-1.5 py-0.5 text-[11px] rounded-full capitalize",
      status_badge_class(@status)
    ]}>
      {status_label(@status)}
    </span>
    """
  end

  defp trend_badge(assigns) do
    ~H"""
    <%= if @trend != 0 do %>
      <span class={[
        "inline-flex items-center gap-1 text-sm font-medium",
        if(@trend > 0, do: "text-success", else: "text-error")
      ]}>
        <%= if @trend > 0 do %>
          <.icon name="hero-arrow-trending-up" class="size-4" />
        <% else %>
          <.icon name="hero-arrow-trending-down" class="size-4" />
        <% end %>
        {abs(@trend)}%
      </span>
    <% end %>
    """
  end

  # ============================================================================
  # Data Formatting
  # ============================================================================

  defp format_cash_trend_data(trend) do
    Enum.map(trend, fn %{date: date, balance: balance} ->
      %{
        date: Calendar.strftime(date, "%b %d"),
        balance: Decimal.to_float(balance || Decimal.new("0"))
      }
    end)
  end

  defp format_cash_flow_data(cash_flow) do
    Enum.map(cash_flow, fn item ->
      %{
        period: item.period,
        inflow: Decimal.to_float(item.inflow || Decimal.new("0")),
        outflow: Decimal.to_float(item.outflow || Decimal.new("0")),
        net: Decimal.to_float(item.net || Decimal.new("0"))
      }
    end)
  end

  defp format_expense_data(expenses) do
    Enum.map(expenses, fn item ->
      %{
        category: item.category || "Uncategorized",
        amount: Decimal.to_float(item.amount || Decimal.new("0"))
      }
    end)
  end

  defp expense_breakdown_rows(expenses) do
    total =
      Enum.reduce(expenses, Decimal.new("0"), fn item, acc ->
        Decimal.add(acc, item.amount || Decimal.new("0"))
      end)

    {top, rest} = Enum.split(expenses, 6)

    rows =
      if rest == [] do
        top
      else
        other_total =
          Enum.reduce(rest, Decimal.new("0"), fn item, acc ->
            Decimal.add(acc, item.amount || Decimal.new("0"))
          end)

        top ++ [%{category: "Other", amount: other_total}]
      end

    Enum.map(rows, fn row ->
      percent =
        if Decimal.positive?(total) do
          Decimal.div(row.amount, total)
          |> Decimal.mult(@percent_scale)
          |> Decimal.round(0)
          |> Decimal.to_integer()
        else
          0
        end

      %{category: row.category, amount: row.amount, percent: percent}
    end)
  end

  defp cash_trend_summary([]), do: {Decimal.new(0), 0}

  defp cash_trend_summary([first | rest]) do
    closing = List.last(rest, first).balance

    percent =
      if (rest != [] and first.balance) && closing && Decimal.positive?(first.balance) do
        closing
        |> Decimal.sub(first.balance)
        |> Decimal.div(first.balance)
        |> Decimal.mult(@percent_scale)
        |> Decimal.round(1)
        |> Decimal.to_float()
        |> round()
      else
        0
      end

    {closing || Decimal.new(0), percent}
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp currency_unavailable_for(tenant_id) do
    CurrencyResolution.ensure_resolved!(tenant_id, nil, Date.utc_today())
    nil
  rescue
    error in UnresolvedCurrencyError -> %{entry_count: error.entry_count}
  end

  defp financial_metrics(_tenant_id, currency_unavailable)
       when not is_nil(currency_unavailable),
       do: %{cash_balance: nil, income_statement: nil}

  defp financial_metrics(tenant_id, nil) do
    %{
      cash_balance: DashboardData.total_cash_balance(tenant_id),
      income_statement: DashboardData.income_statement_summary(tenant_id)
    }
  end

  defp financial_charts(_tenant_id, _days, _flow?, _spend?, currency_unavailable)
       when not is_nil(currency_unavailable),
       do: %{cash_trend: [], cash_flow: [], expenses_by_category: []}

  defp financial_charts(tenant_id, days, flow?, spend?, nil) do
    %{
      cash_trend: DashboardData.cash_balance_trend(tenant_id, days),
      cash_flow: if(flow?, do: DashboardData.cash_flow_by_period(tenant_id, 6), else: []),
      expenses_by_category:
        if(spend?, do: DashboardData.expenses_by_category(tenant_id, 1), else: [])
    }
  end

  defp validate_param(value, allowed, default) do
    if value in allowed, do: value, else: default
  end

  defp activity_tab_values(show_audit_log) do
    if show_audit_log do
      DashboardConfig.activity_tabs() ++ ["audit"]
    else
      DashboardConfig.activity_tabs()
    end
  end

  defp activity_tab_options(show_audit_log) do
    base = [{"Invoices", "invoices"}, {"Payments", "payments"}, {"Bills", "bills"}]

    if show_audit_log do
      base ++ [{"Audit Log", "audit"}]
    else
      base
    end
  end

  defp patch_params(socket, overrides) do
    Map.merge(
      %{
        "cash_period" => socket.assigns.cash_period,
        "vendor_window" => socket.assigns.vendor_window,
        "activity_tab" => socket.assigns.activity_tab
      },
      overrides
    )
  end

  defp vendor_window_days("30"), do: 30

  defp vendor_window_days("ytd") do
    today = Date.utc_today()
    max(Date.diff(today, Date.new!(today.year, 1, 1)), 1)
  end

  defp vendor_window_days(_), do: 90

  defp share_percent(share) when is_float(share) do
    share |> Kernel.*(100) |> min(100.0) |> max(0.0) |> Float.round(1)
  end

  defp share_percent(_), do: 0.0

  defp amount_class(%Decimal{} = amount) do
    if Decimal.negative?(amount), do: "text-error", else: "text-success"
  end

  defp amount_class(_), do: "text-base-content"

  defp txn_review_path(%{bank_account_id: nil}), do: ~p"/banking"

  defp txn_review_path(txn),
    do: ~p"/banking/#{txn.bank_account_id}/transactions/#{txn.id}"

  defp overdue_sub(%{overdue_count: count} = summary) when count > 0 do
    "#{format_summary_amount(summary, :overdue_amount)} overdue (#{count})"
  end

  defp overdue_sub(%{total_count: count}), do: "#{count} open"

  defp overdue_sub_class(%{overdue_count: count}) when count > 0, do: "text-error"
  defp overdue_sub_class(_), do: "text-base-content/50"

  defp format_summary_amount(summary, field \\ :total_amount)

  defp format_summary_amount(%{functional_totals_complete?: false}, _field),
    do: "See totals by currency"

  defp format_summary_amount(summary, field) do
    Formatting.format_currency(Map.fetch!(summary, field), summary.currency)
  end

  defp format_native_amount(amount, currency, opts \\ [])
  defp format_native_amount(_amount, nil, _opts), do: "Unknown currency"

  defp format_native_amount(amount, currency, opts),
    do: Formatting.format_currency(amount, currency, opts)

  defp connector_alert_message([connector]) do
    "#{connector.label || connector.connector} needs attention — sync is failing or stale."
  end

  defp connector_alert_message(connectors) do
    "#{length(connectors)} connectors need attention — syncs are failing or stale."
  end

  defp account_count_label(accounts) do
    case length(accounts) do
      1 -> "1 account"
      count -> "#{count} accounts"
    end
  end

  defp top_bank_accounts(accounts) do
    accounts
    |> Enum.sort_by(&(&1.current_balance || Decimal.new(0)), {:desc, Decimal})
    |> Enum.take(5)
  end

  defp account_type_label("checking"), do: "Checking"
  defp account_type_label("savings"), do: "Savings"
  defp account_type_label("credit_card"), do: "Credit Card"
  defp account_type_label("money_market"), do: "Money Market"
  defp account_type_label(type), do: String.capitalize(type || "Account")

  defp status_badge_class(status) when status in [:paid, :completed],
    do: "bg-success/10 text-success"

  defp status_badge_class(:partially_paid), do: "bg-info/10 text-info"

  defp status_badge_class(status) when status in [:unpaid, :pending],
    do: "bg-warning/10 text-warning"

  defp status_badge_class(status) when status in [:failed, :uncollectible],
    do: "bg-error/10 text-error"

  defp status_badge_class(_), do: "bg-base-200 text-base-content/60"

  defp status_label(nil), do: "—"
  defp status_label(status), do: status |> to_string() |> String.replace("_", " ")

  defp inbox_task_icon(:uncategorized_transaction), do: "hero-banknotes"
  defp inbox_task_icon(:import_error), do: "hero-exclamation-triangle"
  defp inbox_task_icon(:csv_review), do: "hero-document-text"
  defp inbox_task_icon(:ai_question), do: "hero-chat-bubble-left-ellipsis"
  defp inbox_task_icon(:ai_automation), do: "hero-cog-6-tooth"
  defp inbox_task_icon(:policy_failure), do: "hero-document-minus"
  defp inbox_task_icon(:document_review), do: "hero-document-magnifying-glass"
  defp inbox_task_icon(_), do: "hero-inbox"

  defp inbox_task_icon_color(:uncategorized_transaction), do: "text-blue-500"
  defp inbox_task_icon_color(:import_error), do: "text-red-500"
  defp inbox_task_icon_color(:csv_review), do: "text-amber-500"
  defp inbox_task_icon_color(:ai_question), do: "text-purple-500"
  defp inbox_task_icon_color(:ai_automation), do: "text-green-500"
  defp inbox_task_icon_color(:policy_failure), do: "text-orange-500"
  defp inbox_task_icon_color(:document_review), do: "text-teal-500"
  defp inbox_task_icon_color(_), do: "text-gray-400"
end

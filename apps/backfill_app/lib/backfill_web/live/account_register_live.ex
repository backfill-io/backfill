# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterLive do
  @moduledoc """
  Account register view showing all transactions affecting a GL account.

  Features:
  - Transaction history with running balances
  - Date range filtering
  - Pagination for high-volume accounts
  - Document drill-down links
  """
  use BackfillWeb, :live_view

  on_mount({BackfillWeb.Live.TenantPermission, "finance:read"})

  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Ledger.PeriodLock
  alias BackfillWeb.AccountRegisterLive.Data
  alias BackfillWeb.AccountRegisterLive.RegisterSavedViews
  alias BackfillWeb.AccountRegisterLive.Views
  import BackfillWeb.Live.UserAuthHooks, only: [with_fresh_actor: 2]

  @default_days 90

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    tenant = socket.assigns.selected_tenant

    end_date = Date.utc_today()
    start_date = Date.add(end_date, -@default_days)

    socket =
      socket
      |> assign(:page_title, "Account Register")
      |> assign(:tenant, tenant)
      |> assign(:current_page, :chart_of_accounts)
      |> assign(:account_id, id)
      |> assign(:start_date, start_date)
      |> assign(:end_date, end_date)
      |> assign(:page, 1)
      |> assign(:page_size, 50)
      |> assign(:from_banking, false)
      |> assign(:sort_order, :desc)
      |> assign(:status_filter, "")
      |> assign(:selected_entry, nil)
      |> assign(:show_set_balance_modal, false)
      |> assign(:set_balance_form, Data.default_set_balance_form())
      |> assign(:set_balance_current, Decimal.new(0))
      |> Data.assign_reconciliation(nil)
      |> assign(:previously_reconciled_ids, MapSet.new())
      |> assign(:last_completed_reconciliation_id, nil)
      |> assign(:account, nil)
      |> assign(:show_balance, false)
      |> assign(:register, nil)
      |> assign(:currency_notice, nil)
      |> assign(:grouped_transactions, [])
      |> assign(:last_csv_export, nil)
      |> assign(:saved_views, [])
      |> assign(:selected_view_id, nil)
      |> assign(:show_save_modal, false)
      |> assign(:books_closed_through, nil)

    socket =
      if connected?(socket) do
        socket
        |> Data.load_account()
        |> Data.load_transactions()
        |> assign(:books_closed_through, PeriodLock.closed_through(tenant))
        |> RegisterSavedViews.load_saved_views()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    entry_id = if socket.assigns.live_action == :show_entry, do: params["entry_id"]
    from_banking = params["from"] == "banking"
    account = socket.assigns.account

    socket =
      socket
      |> assign(:from_banking, from_banking)
      |> assign(:current_page, if(from_banking, do: :banking, else: :chart_of_accounts))
      |> assign(:current_gl_account_id, if(from_banking && account, do: account.id, else: nil))
      |> Data.maybe_update_dates(params)
      |> Data.maybe_update_page(params)
      |> Data.maybe_update_sort(params)
      |> Data.maybe_update_status(params)
      |> Data.load_transactions()
      |> Data.maybe_select_entry(entry_id)

    {:noreply, socket}
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <Views.register_page {assigns} />
    """
  end

  # ============================================================================
  # Handle Info
  # ============================================================================

  @impl true
  def handle_info({"date_range_changed", params}, socket) do
    start_date = Data.parse_date(params["start_date"])
    end_date = Data.parse_date(params["end_date"])

    {:noreply,
     push_patch(socket,
       to:
         Data.register_url(socket, %{
           start_date: start_date,
           end_date: end_date,
           page: 1,
           sort: socket.assigns.sort_order
         })
     )}
  end

  @impl true
  def handle_info({:reconciliation_started, reconciliation}, socket) do
    {:noreply,
     socket
     |> assign(:reconciliation, reconciliation)
     |> assign(:start_date, reconciliation.statement_start_date)
     |> assign(:end_date, reconciliation.statement_end_date)
     |> assign(:page, 1)
     |> Data.load_transactions()}
  end

  @impl true
  def handle_info({:reconciliation_completed, completed_reconciliation}, socket) do
    {:noreply,
     socket
     |> Data.assign_reconciliation(nil)
     |> assign(:last_completed_reconciliation_id, completed_reconciliation.id)
     |> put_flash(:success, "Reconciliation completed successfully!")
     |> Data.load_transactions()}
  end

  @impl true
  def handle_info({:reconciliation_discarded}, socket) do
    {:noreply,
     socket
     |> Data.assign_reconciliation(nil)
     |> put_flash(:info, "Reconciliation draft discarded.")
     |> Data.load_transactions()}
  end

  @impl true
  def handle_info({:reconciliation_changed, reason, reconciliation}, socket) do
    review_reconciliation(socket, reconciliation, reason, "statement")
  end

  @impl true
  def handle_info({:put_flash, kind, msg}, socket) do
    {:noreply, put_flash(socket, kind, msg)}
  end

  @impl true
  def handle_info({:create_adjustment_and_complete, params}, socket) do
    with_fresh_actor(socket, &complete_with_adjustment(params, &1))
  end

  defp complete_with_adjustment(params, socket) do
    tenant = socket.assigns.tenant
    account = socket.assigns.account

    adjustment_opts =
      [actor: socket.assigns[:actor]]
      |> maybe_put_period_unlock_context(
        params[:period_unlock_password],
        "Reconciliation adjustment override",
        %{"source" => "account_register_reconciliation"}
      )

    case BalanceAdjustment.complete_reconciliation(
           tenant,
           account,
           params.reconciliation,
           params.difference,
           adjustment_opts
         ) do
      {:ok, {reason, reconciliation}} when reason in [:balance_changed, :selections_changed] ->
        review_reconciliation(socket, reconciliation, reason, "adjustment")

      {:ok, completed} ->
        {:noreply,
         socket
         |> Data.assign_reconciliation(nil)
         |> assign(:last_completed_reconciliation_id, completed.id)
         |> put_flash(:success, "Reconciliation completed with adjustment entry")
         |> Data.load_transactions()}

      {:error, reason} ->
        message =
          Data.register_error_message(reason, "Could not post the reconciliation adjustment.")

        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp review_reconciliation(socket, reconciliation, reason, subject) do
    message =
      case reason do
        :balance_changed -> "The cleared balance changed. Review the #{subject} again."
        :selections_changed -> "The cleared selections changed. Review the #{subject} again."
      end

    {:noreply,
     socket
     |> assign(:reconciliation, reconciliation)
     |> put_flash(:error, message)
     |> Data.load_transactions()}
  end

  # ============================================================================
  # Event Dispatch
  # ============================================================================

  defp maybe_put_period_unlock_context(opts, password, reason, context)
       when is_binary(password) do
    password = String.trim(password)

    if password == "" do
      opts
    else
      Keyword.put(
        opts,
        :context,
        PeriodLock.context_for_password(password, reason: reason, context: context)
      )
    end
  end

  defp maybe_put_period_unlock_context(opts, _password, _reason, _context), do: opts

  @impl true
  def handle_event("change_page", params, socket), do: Data.handle_change_page(params, socket)

  @impl true
  def handle_event("prev_page", _, socket), do: Data.handle_prev_page(socket)

  @impl true
  def handle_event("next_page", _, socket), do: Data.handle_next_page(socket)

  @impl true
  def handle_event("carried_page", params, socket), do: Data.handle_carried_page(params, socket)

  @impl true
  def handle_event("select_entry", params, socket), do: Data.handle_select_entry(params, socket)

  @impl true
  def handle_event("close_detail", _, socket), do: Data.handle_close_detail(socket)

  @impl true
  def handle_event("toggle_date_sort", _, socket), do: Data.handle_toggle_date_sort(socket)

  @impl true
  def handle_event("open_set_balance_modal", _, socket),
    do: Data.handle_open_set_balance_modal(socket)

  @impl true
  def handle_event("close_set_balance_modal", _, socket),
    do: Data.handle_close_set_balance_modal(socket)

  @impl true
  def handle_event("update_set_balance_form", params, socket),
    do: Data.handle_update_set_balance_form(params, socket)

  @impl true
  def handle_event("save_set_balance", params, socket),
    do: with_fresh_actor(socket, &Data.handle_save_set_balance(params, &1))

  @impl true
  def handle_event("start_reconciliation", _, socket),
    do: Data.handle_start_reconciliation(socket)

  @impl true
  def handle_event("filter_status", %{"status" => status}, socket) do
    {:noreply,
     push_patch(socket,
       to:
         Data.register_url(
           assign(socket, :status_filter, status),
           %{
             start_date: socket.assigns.start_date,
             end_date: socket.assigns.end_date,
             page: 1
           }
         )
     )}
  end

  @impl true
  def handle_event("toggle_cleared", params, socket),
    do: with_fresh_actor(socket, &Data.handle_toggle_cleared(params, &1))

  @impl true
  def handle_event("export_csv", _, socket),
    do: with_fresh_actor(socket, &Data.handle_export_csv/1)

  # ============================================================================
  # Event Handlers — Saved Views
  # ============================================================================

  def handle_event("load_saved_view", params, socket),
    do: RegisterSavedViews.handle_load_saved_view(params, socket)

  def handle_event("clear_saved_view", params, socket),
    do: RegisterSavedViews.handle_clear_saved_view(params, socket)

  def handle_event("open_save_view_modal", params, socket),
    do: RegisterSavedViews.handle_open_save_view_modal(params, socket)

  def handle_event("close_save_view_modal", params, socket),
    do: RegisterSavedViews.handle_close_save_view_modal(params, socket)

  def handle_event("save_current_view", params, socket),
    do: RegisterSavedViews.handle_save_current_view(params, socket)

  def handle_event("delete_saved_view", params, socket),
    do: RegisterSavedViews.handle_delete_saved_view(params, socket)
end

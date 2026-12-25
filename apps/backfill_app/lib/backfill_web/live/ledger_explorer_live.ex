# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive do
  @moduledoc """
  Ledger Explorer UI for exploring accounting output.

  Features:
  - Browse journal entries with filters
  - View entry details with debit/credit lines
  - Version timeline for linked documents
  - Export to CSV
  """
  use BackfillWeb, :live_view

  on_mount({BackfillWeb.Live.TenantPermission, "finance:read"})

  alias Backfill.Ledger.PeriodLock
  alias Backfill.SavedViews.DatasetFilters
  alias BackfillWeb.Helpers.DimensionLoader
  alias BackfillWeb.LedgerExplorerLive.CurrencyReview
  alias BackfillWeb.LedgerExplorerLive.Data
  alias BackfillWeb.LedgerExplorerLive.EntryForm
  alias BackfillWeb.LedgerExplorerLive.PolicyReview
  alias BackfillWeb.LedgerExplorerLive.SavedViews, as: LedgerSavedViews
  alias BackfillWeb.LedgerExplorerLive.TrialBalance, as: TrialBalanceView
  alias BackfillWeb.LedgerExplorerLive.Views

  @per_page 25

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant

    view = Data.parse_view(socket.assigns.live_action)

    socket =
      socket
      |> assign(:page_title, "Ledger")
      |> assign(:tenant, tenant)
      |> assign(:current_page, :ledger)
      |> assign(:view, view)
      |> assign(:page, 1)
      |> assign(:per_page, @per_page)
      |> assign(:entry_params, %{})
      |> assign(:selected_entry, nil)
      |> assign(:selected_entry_source, nil)
      |> assign(:policy_review, nil)
      |> assign(:currency_review, nil)
      |> assign(:currency_notice, nil)
      |> assign(:last_csv_export, nil)
      |> assign(DatasetFilters.ledger_entries(%{}))
      |> assign(:trial_balance_as_of, Date.utc_today())
      |> assign(:trial_balance_report, nil)
      |> assign(:trial_balance_selected_account, nil)
      |> assign(:account_detail, nil)
      |> assign(:account_detail_page, 1)
      # Saved views
      |> assign(:saved_views, [])
      |> assign(:selected_view_id, nil)
      |> assign(:show_save_modal, false)
      # Form panel state
      |> assign(:panel_mode, nil)
      |> assign(:form_data, nil)
      |> assign(:detail_expanded, false)
      |> assign(:editing_memo, false)
      |> assign(:sort_by, :entry_date)
      |> assign(:sort_order, :desc)
      |> assign(:form_lines, [])
      |> assign(:form_errors, %{})
      |> assign(:editing_entry, nil)
      |> assign(:accounts, [])
      |> assign(:line_account_search, %{})
      |> assign(:line_account_dropdown_open, nil)
      |> assign(:filtered_line_accounts, [])
      |> assign(:books_closed_through, nil)
      |> assign(:period_unlock_modal, nil)
      # Dimension defaults for disconnected render
      |> assign(:classes, [])
      |> assign(:locations, [])
      # Entries defaults for disconnected render
      |> assign(:entries, [])
      |> assign(:total_count, 0)
      |> assign(:total_pages, 1)

    # Subscribe and load data only when connected
    socket =
      if connected?(socket) && tenant do
        Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:ledger")

        socket
        |> LedgerSavedViews.load_saved_views()
        |> Data.load_entries()
        |> Data.load_accounts()
        |> assign(:books_closed_through, PeriodLock.closed_through(tenant))
        |> load_dimensions()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    view = Data.parse_view(socket.assigns.live_action)

    socket =
      if socket.assigns.view == view do
        socket
      else
        socket
        |> assign(:view, view)
        |> assign(:selected_view_id, nil)
        |> LedgerSavedViews.load_saved_views()
      end

    {:noreply, apply_view_params(socket, view, params)}
  end

  defp apply_view_params(socket, :trial_balance, params) do
    socket
    |> Data.maybe_select_entry(nil)
    |> assign(:page_title, "Trial Balance")
    |> TrialBalanceView.apply_params(params)
  end

  defp apply_view_params(socket, :entries, params) do
    filters = DatasetFilters.ledger_entries(params)

    socket =
      if filters == Data.entry_filters(socket.assigns) do
        socket
      else
        assign(socket, page: 1, last_csv_export: nil)
      end

    entry_id = if socket.assigns.live_action in [:show, :edit, :duplicate], do: params["id"]

    socket
    |> assign(filters)
    |> assign(:entry_params, Data.entry_params(filters))
    |> Data.maybe_select_entry(entry_id)
    |> apply_action_params(params)
    |> Data.load_entries()
    |> CurrencyReview.load()
  end

  defp apply_action_params(%{assigns: %{live_action: :new}} = socket, params) do
    EntryForm.init_new_entry(socket, params)
  end

  defp apply_action_params(
         %{assigns: %{live_action: action, selected_entry: %{lineage_kind: :policy_run} = entry}} =
           socket,
         _
       )
       when action == :edit or (action == :duplicate and entry.status == :draft) do
    socket
    |> assign(:panel_mode, nil)
    |> put_flash(
      :error,
      "Policy drafts are read-only. Review the source document to make changes."
    )
    |> push_patch(to: ~p"/ledger/entries/#{entry.id}?#{socket.assigns.entry_params}")
  end

  defp apply_action_params(%{assigns: %{live_action: :edit}} = socket, %{"id" => entry_id}) do
    EntryForm.init_edit_entry(socket, entry_id)
  end

  defp apply_action_params(%{assigns: %{live_action: :duplicate}} = socket, %{"id" => entry_id}) do
    EntryForm.init_duplicate_entry(socket, entry_id)
  end

  defp apply_action_params(
         %{assigns: %{period_unlock_modal: modal, panel_mode: panel_mode}} = socket,
         _params
       )
       when not is_nil(modal) and not is_nil(panel_mode) do
    socket
  end

  defp apply_action_params(socket, _params) do
    socket
    |> assign(:panel_mode, nil)
    |> assign(:form_data, nil)
    |> assign(:form_lines, [])
    |> assign(:form_errors, %{})
    |> assign(:editing_entry, nil)
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-full flex flex-col bg-base-200" id="ledger-explorer">
      <div id="assistant-page-context" phx-hook="AssistantContext" data-assistant-context data-type="journal_entry" data-id={@selected_entry && @selected_entry.id || ""}></div>
      <Views.header_view {assigns} />
      <%= if @view == :trial_balance do %>
        <Views.trial_balance_view {assigns} />
      <% end %>
      <%= if @view == :entries do %>
        <Views.entries_view {assigns} />
      <% end %>
      <Views.period_unlock_modal modal={@period_unlock_modal} />
    </div>
    """
  end

  # ============================================================================
  # Event Handlers — Entries & Data
  # ============================================================================

  @impl true
  def handle_event("filter_change", params, socket),
    do: Data.handle_filter_change(params, socket)

  @impl true
  def handle_event("view_change", params, socket),
    do: Data.handle_view_change(params, socket)

  @impl true
  def handle_event("clear_filters", params, socket),
    do: Data.handle_clear_filters(params, socket)

  @impl true
  def handle_event("select_entry", params, socket),
    do: Data.handle_select_entry(params, socket)

  @impl true
  def handle_event("close_detail", params, socket),
    do: Data.handle_close_detail(params, socket)

  @impl true
  def handle_event("toggle_detail_expand", params, socket),
    do: Data.handle_toggle_detail_expand(params, socket)

  @impl true
  def handle_event("post_entry", params, socket),
    do: Data.handle_post_entry(params, socket)

  @impl true
  def handle_event("approve_policy_draft", params, socket),
    do: PolicyReview.approve(socket, params)

  @impl true
  def handle_event("confirm_currency", _params, socket), do: CurrencyReview.confirm(socket)

  @impl true
  def handle_event("update_memo", params, socket),
    do: Data.handle_update_memo(params, socket)

  @impl true
  def handle_event(
        "edit_memo",
        _params,
        %{assigns: %{selected_entry: %{lineage_kind: :policy_run}}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("edit_memo", _params, socket),
    do: {:noreply, assign(socket, :editing_memo, true)}

  @impl true
  def handle_event("cancel_edit_memo", _params, socket),
    do: {:noreply, assign(socket, :editing_memo, false)}

  @impl true
  def handle_event("delete_entry", params, socket),
    do: Data.handle_delete_entry(params, socket)

  @impl true
  def handle_event("reverse_entry", params, socket),
    do: Data.handle_reverse_entry(params, socket)

  @impl true
  def handle_event("export_csv", params, socket),
    do: Data.handle_export_csv(params, socket)

  @impl true
  def handle_event("next_page", params, socket),
    do: Data.handle_next_page(params, socket)

  @impl true
  def handle_event("prev_page", params, socket),
    do: Data.handle_prev_page(params, socket)

  @impl true
  def handle_event("sort_entries", params, socket),
    do: Data.handle_sort_entries(params, socket)

  @impl true
  def handle_event("unlock_period_entry", params, socket),
    do: EntryForm.handle_unlock_period_entry(params, socket)

  @impl true
  def handle_event("close_period_unlock_modal", params, socket),
    do: EntryForm.handle_close_period_unlock_modal(params, socket)

  # ============================================================================
  # Event Handlers — Saved Views
  # ============================================================================

  def handle_event("load_saved_view", params, socket),
    do: LedgerSavedViews.handle_load_saved_view(params, socket)

  def handle_event("clear_saved_view", params, socket),
    do: LedgerSavedViews.handle_clear_saved_view(params, socket)

  def handle_event("open_save_view_modal", params, socket),
    do: LedgerSavedViews.handle_open_save_view_modal(params, socket)

  def handle_event("close_save_view_modal", params, socket),
    do: LedgerSavedViews.handle_close_save_view_modal(params, socket)

  def handle_event("save_current_view", params, socket),
    do: LedgerSavedViews.handle_save_current_view(params, socket)

  def handle_event("delete_saved_view", params, socket),
    do: LedgerSavedViews.handle_delete_saved_view(params, socket)

  # ============================================================================
  # Event Handlers — Trial Balance (delegated to TrialBalanceView)
  # ============================================================================

  @impl true
  def handle_event("trial_balance_change", params, socket),
    do: TrialBalanceView.handle_trial_balance_change(params, socket)

  @impl true
  def handle_event("trial_balance_select_account", params, socket),
    do: TrialBalanceView.handle_trial_balance_select_account(params, socket)

  @impl true
  def handle_event("trial_balance_clear_account", params, socket),
    do: TrialBalanceView.handle_trial_balance_clear_account(params, socket)

  @impl true
  def handle_event("account_detail_prev_page", params, socket),
    do: TrialBalanceView.handle_account_detail_prev_page(params, socket)

  @impl true
  def handle_event("account_detail_next_page", params, socket),
    do: TrialBalanceView.handle_account_detail_next_page(params, socket)

  # ============================================================================
  # Event Handlers — Entry Form (delegated to EntryForm)
  # ============================================================================

  @impl true
  def handle_event("recover", params, socket),
    do: EntryForm.handle_recover_form(params, socket)

  @impl true
  def handle_event("validate_form", params, socket),
    do: EntryForm.handle_validate_form(params, socket)

  @impl true
  def handle_event("add_line", params, socket),
    do: EntryForm.handle_add_line(params, socket)

  @impl true
  def handle_event("remove_line", params, socket),
    do: EntryForm.handle_remove_line(params, socket)

  @impl true
  def handle_event("filter_line_accounts:" <> index_str, params, socket),
    do: EntryForm.handle_filter_line_accounts(index_str, params, socket)

  @impl true
  def handle_event("select_line_account:" <> index_str, %{"id" => _} = params, socket),
    do: EntryForm.handle_select_line_account(index_str, params, socket)

  @impl true
  def handle_event("select_line_account:" <> _rest, params, socket),
    do: EntryForm.handle_select_line_account_close(params, socket)

  @impl true
  def handle_event("save_entry", params, socket),
    do: EntryForm.handle_save_entry(params, socket)

  # ============================================================================
  # Handle Info
  # ============================================================================

  @impl true
  def handle_info({"filter_change", params}, socket),
    do: Data.handle_filter_change(params, socket)

  @impl true
  def handle_info({:journal_entry_posted, _je_id}, socket) do
    {:noreply, Data.load_entries(socket)}
  end

  @impl true
  def handle_info({"line_account_selected", payload}, socket),
    do: EntryForm.handle_line_account_selected(payload, socket)

  @impl true
  def handle_info({"filter_account_selected", %{id: account_id}}, socket),
    do: Data.handle_filter_change(%{"account" => account_id || ""}, socket)

  @impl true
  def handle_info({"line_class_selected", %{id: id, transaction_id: index_str}}, socket) do
    {:noreply, EntryForm.update_line_dimension(socket, index_str, "class", id)}
  end

  @impl true
  def handle_info({"line_location_selected", %{id: id, transaction_id: index_str}}, socket) do
    {:noreply, EntryForm.update_line_dimension(socket, index_str, "location", id)}
  end

  def handle_info(_msg, socket) do
    {:noreply, socket}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp load_dimensions(socket) do
    tenant = socket.assigns.tenant

    {classes, locations} =
      DimensionLoader.load_classes_and_locations(tenant, actor: socket.assigns[:actor])

    socket
    |> assign(:classes, classes)
    |> assign(:locations, locations)
  end
end

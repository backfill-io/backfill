# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive do
  alias BackfillWeb.Assistant.Context, as: AssistantContext

  @moduledoc """
  LiveView for managing bank accounts and linking new accounts via Stripe Financial Connections.

  Features:
  - List all linked bank accounts
  - Link new accounts via Stripe FC
  - View account details and balance
  - Sync transactions for an account
  - Full-width ListPageLayout with detail pane
  """
  use BackfillWeb, :live_view

  alias Backfill.Domains.Banking
  alias BackfillWeb.BankAccountsLive.Accounts
  alias BackfillWeb.BankAccountsLive.AddTransactionModal
  alias BackfillWeb.BankAccountsLive.BulkOperations
  alias BackfillWeb.BankAccountsLive.Categorization
  alias BackfillWeb.BankAccountsLive.Components
  alias BackfillWeb.BankAccountsLive.Data
  alias BackfillWeb.BankAccountsLive.ReconciliationComponent
  alias BackfillWeb.BankAccountsLive.Transactions
  alias BackfillWeb.BankAccountsLive.Views
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.InboxKeyboard
  alias BackfillWeb.Layouts

  import BackfillWeb.Helpers.BankAccounts, only: [categorization_type: 2]

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns[:tenant] || socket.assigns[:selected_tenant]
    tenant_user = socket.assigns[:current_tenant_user]
    is_admin = tenant_user && tenant_user.role == :admin

    if connected?(socket) && tenant do
      Phoenix.PubSub.subscribe(Backfill.PubSub, "tenant:#{tenant.id}:bank_accounts")
      Phoenix.PubSub.subscribe(Backfill.PubSub, "bank_register:#{tenant.id}")
    end

    {:ok,
     socket
     |> assign(:tenant, tenant)
     |> assign(:is_admin, is_admin)
     |> assign(
       :browser_api_token,
       BackfillWeb.BrowserApi.sign(
         socket.assigns[:current_user],
         tenant,
         tenant_user,
         socket.assigns[:user_token],
         socket.assigns[:impersonation_token]
       )
     )
     |> assign(:toolbar_width, :contained)
     |> assign(:page_title, "Bank Transactions")
     |> assign(:current_page, :banking)
     |> assign_new(:bank_accounts, fn -> [] end)
     |> assign(:book_balances, %{})
     |> assign_new(:unlinked_gl_accounts, fn -> [] end)
     |> assign(:selected_account, nil)
     |> assign(:transactions, [])
     |> assign(:linking, false)
     |> assign(:syncing_account_id, nil)
     |> assign(:failed_sync_account_id, nil)
     # Register filters - show all dates by default
     |> assign(:date_from, nil)
     |> assign(:date_to, nil)
     |> assign(:status_filter, :pending)
     |> assign(:status_counts, %{pending: 0, posted: 0, excluded: 0, reconciled: 0})
     |> assign(:transaction_type_filter, nil)
     |> assign(:customer_filter, nil)
     |> assign(:vendor_filter, nil)
     |> assign(:category_filter, nil)
     |> assign(:search_query, "")
     # Sorting - oldest first for chronological view
     |> assign(:sort_field, "date")
     |> assign(:sort_direction, :asc)
     # Categorization panel
     |> assign(:categorizing_transaction, nil)
     |> assign(:expense_accounts, [])
     |> assign(:revenue_accounts, [])
     |> assign(:transfer_accounts, [])
     |> assign(:categorize_form, %{
       "transaction_type" => "expense",
       "expense_account_id" => nil,
       "revenue_account_id" => nil,
       "transfer_account_id" => nil,
       "category" => "",
       "save_as_rule" => false
     })
     # Bulk selection
     |> assign(:selected_ids, MapSet.new())
     |> assign(:bulk_issue, nil)
     |> assign(:bulk_post, nil)
     |> assign(:bulk_categorizing, false)
     # Detail pane (URL-based selection)
     |> assign(:selected_transaction_id, nil)
     |> assign(:selected_transaction, nil)
     |> assign(:active_tab, "overview")
     |> assign(:detail_expanded, false)
     |> assign(:customers, [])
     |> assign(:vendors, [])
     # Reconciliation state (managed by ReconciliationComponent, but parent needs for data table)
     |> assign(:reconciliation, nil)
     # Bulk categorize dropdown state
     |> assign(:bulk_account_dropdown_open, false)
     |> assign(:bulk_account_search, "")
     # Invoice payment matching
     |> assign(:matching_invoices, [])
     |> assign(:selected_invoices, MapSet.new())
     |> assign(:invoice_allocations, %{})
     # Bill payment matching
     |> assign(:matching_bills, [])
     |> assign(:selected_bills, MapSet.new())
     |> assign(:bill_allocations, %{})
     # Tracks the transaction being categorized when the party creator opens,
     # so we can re-select it after party creation (phx-click-away closes the
     # detail pane before {:party_created, ...} arrives).
     |> assign(:party_creator_txn_id, nil)
     |> then(fn socket ->
       if connected?(socket), do: Data.load_bank_accounts(socket), else: socket
     end), layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :bulk_issue, nil)

    socket =
      if params["account_id"] != socket.assigns[:current_bank_account_id],
        do: assign(socket, reconciliation: nil, selected_ids: MapSet.new()),
        else: socket

    case socket.assigns.live_action do
      :show_transaction ->
        handle_show_transaction(params, socket)

      :show_account ->
        handle_show_account(params, socket)

      :index ->
        handle_index(params, socket)
    end
  end

  defp handle_show_transaction(%{"account_id" => account_id, "txn_id" => txn_id} = params, socket) do
    tenant = socket.assigns.tenant
    status_filter = Data.safe_status_atom(params["status"]) || socket.assigns.status_filter
    account_changed? = socket.assigns[:current_bank_account_id] != account_id
    status_changed? = socket.assigns[:status_filter] != status_filter

    case Banking.get_bank_account(account_id, tenant: tenant.id, actor: socket.assigns.actor) do
      {:ok, account} ->
        socket =
          socket
          |> assign(:selected_account, account)
          |> assign(:page_title, "Bank Account • #{account_display_name(account)}")
          |> assign(:current_bank_account_id, account.id)
          |> assign(:toolbar_width, :full)
          |> assign(:status_filter, status_filter)
          |> then(fn s ->
            if account_changed? or status_changed?,
              do: assign(s, :sort_direction, sort_direction_for_status(status_filter)),
              else: s
          end)
          |> Data.load_filtered_transactions()
          |> load_transaction_detail(txn_id)

        {:noreply, socket}

      {:error, _} ->
        {:noreply,
         socket
         |> put_flash(:error, "Bank account not found")
         |> push_navigate(to: ~p"/banking")}
    end
  end

  defp handle_show_account(%{"account_id" => account_id} = params, socket) do
    tenant = socket.assigns.tenant
    status_filter = Data.safe_status_atom(params["status"]) || socket.assigns.status_filter
    account_changed? = socket.assigns[:current_bank_account_id] != account_id
    status_changed? = socket.assigns[:status_filter] != status_filter

    case Banking.get_bank_account(account_id, tenant: tenant.id, actor: socket.assigns.actor) do
      {:ok, account} ->
        socket =
          socket
          |> assign(:selected_account, account)
          |> assign(:page_title, "Bank Account • #{account_display_name(account)}")
          |> assign(:current_bank_account_id, account.id)
          |> assign(:toolbar_width, :full)
          |> assign(:selected_transaction_id, nil)
          |> assign(:selected_transaction, nil)
          |> assign(:status_filter, status_filter)
          |> then(fn s ->
            if account_changed? or status_changed?,
              do: assign(s, :sort_direction, sort_direction_for_status(status_filter)),
              else: s
          end)
          |> Data.load_filtered_transactions()

        {:noreply, socket}

      {:error, _} ->
        {:noreply,
         socket
         |> put_flash(:error, "Bank account not found")
         |> push_navigate(to: ~p"/banking")}
    end
  end

  defp sort_direction_for_status(:pending), do: :asc
  defp sort_direction_for_status(_), do: :desc

  defp account_display_name(account) do
    name = account.name || account.institution_name || "Account"
    if account.mask, do: "#{name} ...#{account.mask}", else: name
  end

  defp handle_index(_params, socket) do
    {:noreply,
     socket
     |> assign(:selected_account, nil)
     |> assign(:selected_transaction_id, nil)
     |> assign(:selected_transaction, nil)
     |> assign(:current_bank_account_id, nil)
     |> assign(:toolbar_width, :contained)
     |> assign(:page_title, "Bank Accounts")}
  end

  defp load_transaction_detail(socket, transaction_id) do
    bank_account = socket.assigns.selected_account

    case Data.get_account_transaction(socket, transaction_id) do
      {:ok, transaction} ->
        socket = Data.load_accounts_if_needed(socket)
        socket = Data.load_parties_if_needed(socket)

        metadata = transaction.metadata || %{}

        form = %{
          "transaction_type" => categorization_type(transaction, bank_account),
          "expense_account_id" => transaction.expense_account_id,
          "revenue_account_id" => transaction.revenue_account_id,
          "transfer_account_id" => transaction.transfer_account_id,
          "customer_id" => Map.get(transaction, :customer_id) || metadata["customer_id"],
          "vendor_id" => Map.get(transaction, :vendor_id) || metadata["vendor_id"],
          "category" => transaction.category || "",
          "save_as_rule" => false
        }

        socket
        |> assign(:selected_transaction_id, transaction_id)
        |> assign(:selected_transaction, transaction)
        |> assign(:categorizing_transaction, nil)
        |> assign(:page_title, "Bank Transaction • #{transaction_title(transaction)}")
        |> assign(:categorize_form, form)
        |> assign(:active_tab, "overview")
        |> Categorization.initialize_matches(transaction)

      {:error, _} ->
        socket
        |> assign(:selected_transaction_id, nil)
        |> assign(:selected_transaction, nil)
    end
  end

  defp transaction_title(%{description: description})
       when is_binary(description) and description != "",
       do: description

  defp transaction_title(transaction),
    do: transaction.source_id || String.slice(transaction.id, 0, 8)

  # ============================================================================
  # handle_event — navigation & misc
  # ============================================================================

  # Ignore duplicate clicks and conflicting edits queued before the register became inert.
  @impl true
  def handle_event(event, _params, %{assigns: %{bulk_post: %{}}} = socket)
      when event in ~w(toggle_select toggle_select_all select_all clear_selection
                      bulk_post bulk_unpost bulk_categorize save_bulk_categorization
                      bulk_exclude bulk_restore quick_post post_transaction save_categorization
                      exclude_transaction restore_transaction unpost_transaction
                      inline_update_party inline_update_account) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("assistant_category", params, socket),
    do:
      AssistantContext.use_category(
        socket,
        socket.assigns.selected_transaction,
        params
      )

  def handle_event("select_bank_account", %{"id" => account_id}, socket) do
    status_filter = socket.assigns.status_filter
    {:noreply, push_navigate(socket, to: "#{~p"/banking/#{account_id}"}?status=#{status_filter}")}
  end

  @impl true
  def handle_event("select_gl_account", %{"id" => account_id}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/ledger/accounts/#{account_id}?from=banking")}
  end

  @impl true
  def handle_event("select_record", %{"id" => transaction_id}, socket),
    do: {:noreply, Data.push_transaction_url(socket, transaction_id)}

  @impl true
  def handle_event("close_detail", _params, socket),
    do: {:noreply, Data.push_transaction_url(socket, nil)}

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket),
    do: {:noreply, assign(socket, :active_tab, tab)}

  @impl true
  def handle_event("toggle_detail_expand", _params, socket),
    do: {:noreply, assign(socket, :detail_expanded, !socket.assigns.detail_expanded)}

  @impl true
  def handle_event("noop", _params, socket), do: {:noreply, socket}

  def handle_event("filter_customer_selected:close", _params, socket), do: {:noreply, socket}
  def handle_event("filter_vendor_selected:close", _params, socket), do: {:noreply, socket}
  def handle_event("filter_category_selected:close", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("list_keydown", params, socket) do
    InboxKeyboard.handle_detail_keydown(socket, params,
      items: socket.assigns.transactions,
      selected_id: socket.assigns.selected_transaction_id,
      on_select: fn socket, transaction_id ->
        Data.push_transaction_url(socket, transaction_id)
      end,
      on_clear: fn socket -> Data.push_transaction_url(socket, nil) end
    )
  end

  @impl true
  def handle_event("view_transaction", %{"id" => transaction_id}, socket),
    do: {:noreply, Data.push_transaction_url(socket, transaction_id)}

  # ============================================================================
  # handle_event — Accounts (FC linking, sync, modals)
  # ============================================================================

  @impl true
  def handle_event("start_linking", params, socket) do
    if socket.assigns.is_admin,
      do: Accounts.handle_start_linking(params, socket),
      else: {:noreply, put_flash(socket, :error, "Admin access required")}
  end

  @impl true
  def handle_event("fc:session_created", params, socket),
    do: Accounts.handle_fc_session_created(params, socket)

  @impl true
  def handle_event("fc:accounts_linked", params, socket),
    do: Accounts.handle_fc_accounts_linked(params, socket)

  @impl true
  def handle_event("fc:linking_cancelled", params, socket),
    do: Accounts.handle_fc_linking_cancelled(params, socket)

  @impl true
  def handle_event("fc:linking_error", params, socket),
    do: Accounts.handle_fc_linking_error(params, socket)

  @impl true
  def handle_event("sync_transactions", params, socket) do
    if socket.assigns.is_admin,
      do: Accounts.handle_sync_transactions(params, socket),
      else: {:noreply, put_flash(socket, :error, "Admin access required")}
  end

  @impl true
  def handle_event("sync_all_accounts", params, socket) do
    if socket.assigns.is_admin,
      do: Accounts.handle_sync_all_accounts(params, socket),
      else: {:noreply, put_flash(socket, :error, "Admin access required")}
  end

  @impl true
  def handle_event("open_add_transaction", params, socket),
    do: Accounts.handle_open_add_transaction(params, socket)

  # ============================================================================
  # handle_event — Transactions (status operations)
  # ============================================================================

  @impl true
  def handle_event("quick_post", params, socket),
    do: Transactions.handle_quick_post(params, socket)

  @impl true
  def handle_event("exclude_transaction", params, socket),
    do: Transactions.handle_exclude(params, socket)

  @impl true
  def handle_event("restore_transaction", params, socket),
    do: Transactions.handle_restore(params, socket)

  @impl true
  def handle_event("unpost_transaction", params, socket),
    do: Transactions.handle_unpost(params, socket)

  @impl true
  def handle_event("create_rule_from", params, socket),
    do: Transactions.handle_create_rule_from(params, socket)

  @impl true
  def handle_event("view_journal_entry", params, socket),
    do: Transactions.handle_view_journal_entry(params, socket)

  # ============================================================================
  # handle_event — Filtering / Sorting (delegated to Data)
  # ============================================================================

  @impl true
  def handle_event("filter_transactions", params, socket),
    do: Data.handle_filter_transactions(params, socket)

  @impl true
  def handle_event("search_transactions", params, socket),
    do: Data.handle_search_transactions(params, socket)

  @impl true
  def handle_event("filter_transaction_type", params, socket),
    do: Data.handle_filter_transaction_type(params, socket)

  @impl true
  def handle_event("set_status_filter", params, socket),
    do: Data.handle_set_status_filter(params, socket)

  @impl true
  def handle_event("clear_filters", params, socket),
    do: Data.handle_clear_filters(params, socket)

  @impl true
  def handle_event("sort_change", params, socket),
    do: Data.handle_sort_change(params, socket)

  # ============================================================================
  # handle_event — Categorization (delegated to Categorization)
  # ============================================================================

  @impl true
  def handle_event("select_party", params, socket),
    do: Categorization.handle_select_party(params, socket)

  def handle_event("select_party:close", params, socket),
    do: Categorization.handle_select_party_close(params, socket)

  @impl true
  def handle_event("select_account", params, socket),
    do: Categorization.handle_select_account(params, socket)

  def handle_event("select_account:close", params, socket),
    do: Categorization.handle_select_account_close(params, socket)

  @impl true
  def handle_event("update_categorize_form", params, socket),
    do: Categorization.handle_update_categorize_form(params, socket)

  @impl true
  def handle_event("inline_update_party", params, socket),
    do: Categorization.handle_inline_update_party(params, socket)

  @impl true
  def handle_event("inline_update_account", params, socket),
    do: Categorization.handle_inline_update_account(params, socket)

  @impl true
  def handle_event("post_transaction", params, socket),
    do: Categorization.handle_post_transaction(params, socket)

  @impl true
  def handle_event("open_categorize", params, socket),
    do: Categorization.handle_open_categorize(params, socket)

  @impl true
  def handle_event("close_categorize", params, socket),
    do: Categorization.handle_close_categorize(params, socket)

  @impl true
  def handle_event("save_categorization", params, socket),
    do: Categorization.handle_save_categorization(params, socket)

  @impl true
  def handle_event("toggle_invoice", params, socket),
    do: Categorization.handle_toggle_invoice(params, socket)

  @impl true
  def handle_event("update_allocation", params, socket),
    do: Categorization.handle_update_allocation(params, socket)

  @impl true
  def handle_event("toggle_bill_match", params, socket),
    do: Categorization.handle_toggle_bill_match(params, socket)

  @impl true
  def handle_event("update_bill_allocation", params, socket),
    do: Categorization.handle_update_bill_allocation(params, socket)

  # ============================================================================
  # handle_event — Bulk Operations (delegated to BulkOperations)
  # ============================================================================

  @impl true
  def handle_event("toggle_select", params, socket),
    do: BulkOperations.handle_toggle_select(params, socket)

  @impl true
  def handle_event("toggle_select_all", params, socket),
    do: BulkOperations.handle_toggle_select_all(params, socket)

  @impl true
  def handle_event("select_all", params, socket),
    do: BulkOperations.handle_select_all(params, socket)

  @impl true
  def handle_event("clear_selection", params, socket),
    do: BulkOperations.handle_clear_selection(params, socket)

  def handle_event("dismiss_bulk_issue", _params, socket),
    do: {:noreply, assign(socket, :bulk_issue, nil)}

  @impl true
  def handle_event("bulk_categorize", params, socket),
    do: BulkOperations.handle_bulk_categorize(params, socket)

  @impl true
  def handle_event("close_bulk_categorize", params, socket),
    do: BulkOperations.handle_close_bulk_categorize(params, socket)

  @impl true
  def handle_event("filter_bulk_accounts", params, socket),
    do: BulkOperations.handle_filter_bulk_accounts(params, socket)

  @impl true
  def handle_event("select_bulk_account", params, socket),
    do: BulkOperations.handle_select_bulk_account(params, socket)

  def handle_event("select_bulk_account:close", params, socket),
    do: BulkOperations.handle_select_bulk_account_close(params, socket)

  @impl true
  def handle_event("save_bulk_categorization", params, socket),
    do: BulkOperations.handle_save_bulk_categorization(params, socket)

  @impl true
  def handle_event("bulk_post", params, socket),
    do: BulkOperations.handle_bulk_post(params, socket)

  @impl true
  def handle_event("bulk_exclude", params, socket),
    do: BulkOperations.handle_bulk_exclude(params, socket)

  @impl true
  def handle_event("bulk_unpost", params, socket),
    do: BulkOperations.handle_bulk_unpost(params, socket)

  @impl true
  def handle_event("bulk_restore", params, socket),
    do: BulkOperations.handle_bulk_restore(params, socket)

  # ============================================================================
  # handle_event — Reconciliation (delegated to ReconciliationComponent)
  # ============================================================================

  def handle_event("start_reconciliation", _params, socket) do
    send_update(ReconciliationComponent, id: "reconciliation", action: :start)
    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_reconciliation", _params, socket) do
    send_update(ReconciliationComponent, id: "reconciliation", action: :cancel)
    {:noreply, socket}
  end

  @impl true
  def handle_event("update_reconcile_form", params, socket) do
    send_update(ReconciliationComponent,
      id: "reconciliation",
      action: :update_form,
      params: params
    )

    {:noreply, socket}
  end

  # ============================================================================
  # handle_info callbacks
  # ============================================================================

  @impl true
  def handle_info(
        {:bank_transaction_posting, pid, current, total},
        %{assigns: %{bulk_post: %{pid: pid} = post}} = socket
      ) do
    {:noreply, assign(socket, :bulk_post, %{post | progress: {current, total}})}
  end

  def handle_info({ref, result}, %{assigns: %{bulk_post: %{ref: ref}}} = socket) do
    Process.demonitor(ref, [:flush])
    BulkOperations.finish_bulk_post(result, socket)
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{assigns: %{bulk_post: %{ref: ref}}} = socket),
    do: BulkOperations.finish_bulk_post(:error, socket)

  @impl true
  def handle_info({:put_flash, kind, msg}, socket) do
    {:noreply, put_flash(socket, kind, msg)}
  end

  @impl true
  def handle_info(
        {:reconciliation_started,
         %{reconciliation: reconciliation, date_from: date_from, date_to: date_to}},
        socket
      ) do
    {:noreply,
     socket
     |> assign(:reconciliation, reconciliation)
     |> assign(:date_from, date_from)
     |> assign(:date_to, date_to)
     |> assign(:status_filter, :all)
     |> Data.load_filtered_transactions()}
  end

  @impl true
  def handle_info({:reconciliation_toggled, reconciliation}, socket) do
    {:noreply,
     socket |> assign(:reconciliation, reconciliation) |> Data.load_filtered_transactions()}
  end

  @impl true
  def handle_info({:reconciliation_completed}, socket) do
    {:noreply,
     socket
     |> assign(:reconciliation, nil)
     |> Data.load_filtered_transactions()}
  end

  @impl true
  def handle_info({:reconciliation_cancelled}, socket) do
    {:noreply,
     socket
     |> assign(:reconciliation, nil)}
  end

  @impl true
  def handle_info({:manual_transaction_created}, socket) do
    {:noreply,
     socket
     |> Data.load_filtered_transactions()
     |> Data.load_bank_accounts()}
  end

  @impl true
  def handle_info({:party_created, payload}, socket),
    do: Categorization.handle_party_created(payload, socket)

  @impl true
  def handle_info({"open_party_creator", payload}, socket) do
    default_name =
      case socket.assigns.selected_transaction do
        %{merchant_name: name} when is_binary(name) and name != "" -> name
        _ -> ""
      end

    PartyCreatorPane.open(socket,
      party_type: payload.party_type,
      context: payload,
      default_name: default_name,
      tenant: socket.assigns.tenant,
      actor: socket.assigns[:actor]
    )

    # Save the transaction ID so we can re-select it after party creation.
    # phx-click-away on the detail pane fires when clicking inside the modal,
    # clearing selected_transaction before {:party_created, ...} arrives.
    {:noreply, assign(socket, :party_creator_txn_id, socket.assigns[:selected_transaction_id])}
  end

  @impl true
  def handle_info({"date_range_filter", params}, socket) do
    date_from = parse_date(params["date_from"])
    date_to = parse_date(params["date_to"])

    {:noreply,
     socket
     |> assign(:date_from, date_from)
     |> assign(:date_to, date_to)
     |> Data.load_filtered_transactions()}
  end

  @impl true
  def handle_info(
        {:categories_saved, bank_id, ids},
        %{assigns: %{selected_account: %{id: bank_id}}} = socket
      ) do
    socket = Data.load_filtered_transactions(socket)

    # Preserve unrelated edits in an open detail pane when chat assigns a category.
    with %{id: id} = previous <- socket.assigns.selected_transaction,
         true <- id in ids,
         {:ok, updated} <- Data.get_account_transaction(socket, id) do
      form = refresh_category_fields(socket, previous, updated)
      {:noreply, assign(socket, selected_transaction: updated, categorize_form: form)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:categories_saved, _bank_id, _ids}, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:bank_account_updated, account_id}, socket) do
    was_syncing =
      socket.assigns.syncing_account_id == account_id or
        socket.assigns[:failed_sync_account_id] == account_id

    socket = refresh_bank_account(socket, account_id)

    socket =
      if was_syncing do
        case Enum.find(socket.assigns.bank_accounts, &(&1.id == account_id)) do
          %{last_refresh_error: error} when is_binary(error) and error != "" ->
            socket |> clear_flash(:info) |> put_flash(:error, error)

          _ ->
            socket
            |> assign(:failed_sync_account_id, nil)
            |> clear_flash(:error)
            |> put_flash(:info, "Transaction sync complete")
        end
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:bank_account_sync_failed, account_id, message}, socket) do
    was_syncing = socket.assigns.syncing_account_id == account_id
    socket = refresh_bank_account(socket, account_id)

    socket =
      if was_syncing,
        do:
          socket
          |> assign(:failed_sync_account_id, account_id)
          |> clear_flash(:info)
          |> put_flash(:error, message),
        else: socket

    {:noreply, socket}
  end

  @impl true
  def handle_info({"select_account", payload}, socket),
    do: Categorization.handle_select_account_info(payload, socket)

  @impl true
  def handle_info({"select_party", payload}, socket),
    do: Categorization.handle_select_party_info(payload, socket)

  @impl true
  def handle_info({"bulk_account_selected", payload}, socket),
    do: BulkOperations.handle_bulk_account_selected(payload, socket)

  @impl true
  def handle_info({"filter_customer_selected", payload}, socket),
    do: Data.handle_filter_customer_selected(payload, socket)

  @impl true
  def handle_info({"filter_vendor_selected", payload}, socket),
    do: Data.handle_filter_vendor_selected(payload, socket)

  @impl true
  def handle_info({"filter_category_selected", payload}, socket),
    do: Data.handle_filter_category_selected(payload, socket)

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp refresh_category_fields(socket, previous, updated) do
    fields = [:transaction_type, :expense_account_id, :revenue_account_id, :transfer_account_id]

    old = %{
      previous
      | transaction_type: categorization_type(previous, socket.assigns.selected_account)
    }

    Enum.reduce(fields, socket.assigns.categorize_form, fn field, form ->
      key = Atom.to_string(field)

      if form[key] == Map.get(old, field),
        do: Map.put(form, key, Map.get(updated, field)),
        else: form
    end)
  end

  defp refresh_bank_account(socket, account_id) do
    socket =
      socket
      |> then(fn socket ->
        if socket.assigns.syncing_account_id == account_id,
          do: assign(socket, :syncing_account_id, nil),
          else: socket
      end)
      |> Data.load_bank_accounts()

    case socket.assigns[:selected_account] do
      %{id: ^account_id} = selected ->
        refreshed = Enum.find(socket.assigns.bank_accounts, &(&1.id == account_id))

        socket
        |> assign(:selected_account, refreshed || selected)
        |> Data.load_filtered_transactions()
        |> refresh_pending_detail()

      _ ->
        socket
    end
  end

  # A void can remove the selected row from the register during sync. Retire
  # its posting controls without resetting edits on other pending transactions.
  defp refresh_pending_detail(
         %{assigns: %{selected_transaction: %{id: id, status: :pending}}} = socket
       ) do
    case Data.get_account_transaction(socket, id) do
      {:ok, %{status: :excluded} = excluded} ->
        socket
        |> assign(:selected_transaction, excluded)
        |> update(:selected_ids, &MapSet.delete(&1, id))

      _ ->
        socket
    end
  end

  defp refresh_pending_detail(socket), do: socket

  defp parse_date(nil), do: nil
  defp parse_date(""), do: nil
  defp parse_date(%Date{} = date), do: date

  defp parse_date(date_string) when is_binary(date_string) do
    case Date.from_iso8601(date_string) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    ~H"""
    <div id="assistant-page-context" phx-hook="AssistantContext" data-assistant-context
      data-type={if @selected_transaction_id, do: "bank_transaction", else: "bank_account"}
      data-id={@selected_transaction_id || (@selected_account && @selected_account.id) || ""}></div>
    <Layouts.app {assigns}>
      <div
        id="stripe-fc-link-launcher"
        class="hidden"
        phx-hook="StripeFcLink"
        phx-update="ignore"
      >
      </div>

      <%= if @selected_account do %>
        <div class="contents" inert={@bulk_post != nil}>
          <Views.account_transactions_view {assigns} />
        </div>
        <div
          :if={@bulk_post}
          id="bulk-post-progress"
          role="status"
          class="fixed bottom-4 left-1/2 -translate-x-1/2 z-[110] flex items-center gap-3 rounded-xl border border-neutral bg-base-100 px-5 py-4 text-sm font-medium shadow-xl tabular-nums"
        >
          <span class="loading loading-spinner loading-sm text-primary" aria-hidden="true"></span>
          <%= case @bulk_post.progress do %>
            <% nil -> %> Posting...
            <% {current, total} -> %> Posting {current}/{total}
          <% end %>
        </div>
      <% else %>
        <Views.accounts_index_view {assigns} />
      <% end %>

      <%= if @selected_account do %>
        <.live_component
          module={ReconciliationComponent}
          id="reconciliation"
          user_token={@user_token}
          impersonation_token={@impersonation_token}
          tenant={@tenant}
          actor={@actor}
          account={@selected_account}
          transactions={@transactions}
        />
      <% end %>

      <!-- Bulk Categorize Panel -->
      <%= if @bulk_categorizing do %>
        <Components.bulk_categorize_panel
          selected_count={MapSet.size(@selected_ids)}
          expense_accounts={@expense_accounts}
          revenue_accounts={@revenue_accounts}
          transfer_accounts={@transfer_accounts}
          form={@categorize_form}
          dropdown_open={@bulk_account_dropdown_open}
          account_search={@bulk_account_search}
        />
      <% end %>

      <.live_component
        module={AddTransactionModal}
        id="add-transaction-modal"
        actor={@actor}
        tenant={@tenant}
        account={@selected_account}
      />

      <.live_component
        module={PartyCreatorPane}
        id={PartyCreatorPane.component_id()}
        tenant={@tenant}
        actor={@actor}
      />
    </Layouts.app>
    """
  end
end

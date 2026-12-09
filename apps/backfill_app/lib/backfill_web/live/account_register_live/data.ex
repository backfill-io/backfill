# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterLive.Data do
  @moduledoc """
  Data loading, URL/params helpers, balance adjustment logic, and simple event
  handlers for AccountRegisterLive.

  All public `handle_*` functions accept `(params, socket)` or `(socket)` and
  return `{:noreply, socket}` — intended to be called from
  `AccountRegisterLive.handle_event/3`.

  Data-loading functions accept and return a socket.
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2, send_update: 2]
  import Phoenix.Component, only: [assign: 2, assign: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Connectors.Csv.Exports
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Ledger.Explorer
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Ledger.Reports.Reconciliation
  alias BackfillWeb.AccountRegisterLive.ReconciliationComponent
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads

  @carried_page_size 10
  @empty_carried_page %{number: 1, entries: [], ids: MapSet.new(), more?: false}

  # ============================================================================
  # Data Loading (socket → socket)
  # ============================================================================

  def load_account(socket) do
    tenant_id = socket.assigns.tenant.id
    id = socket.assigns.account_id

    case Ledger.get_canonical_account(id, tenant: tenant_id, actor: socket.assigns[:actor]) do
      {:ok, account} ->
        socket
        |> assign(:account, account)
        |> assign(:page_title, "Account • #{account_display_name(account)}")
        |> assign(:show_balance, show_running_balance?(account.type))

      {:error, _} ->
        socket
        |> assign(:account, nil)
        |> assign(:page_title, "Account Register")
        |> assign(:show_balance, false)
        |> put_flash(:error, "Account not found")
    end
  end

  def load_transactions(socket) do
    account = socket.assigns.account

    if is_nil(account) do
      socket
      |> assign(:register, nil)
      |> assign(:grouped_transactions, [])
    else
      tenant_id = socket.assigns.tenant.id
      start_date = socket.assigns.start_date
      end_date = socket.assigns.end_date
      page = socket.assigns.page
      page_size = socket.assigns.page_size

      register =
        Explorer.transactions(
          tenant_id,
          socket.assigns[:actor],
          account.id,
          start_date,
          end_date,
          page: page,
          page_size: page_size,
          sort_order: socket.assigns.sort_order
        )

      socket =
        socket
        |> refresh_open_reconciliation()
        |> load_eligible_ids(register.transactions)

      grouped =
        register.transactions
        |> group_reversed_transactions(
          MapSet.union(socket.assigns.eligible_ids, socket.assigns.cleared_ids)
        )
        |> filter_by_status(socket.assigns.status_filter)

      socket
      |> assign(:register, register)
      |> assign(:grouped_transactions, grouped)
      |> load_previously_reconciled_ids()
    end
  end

  defp refresh_open_reconciliation(%{assigns: %{reconciliation: nil}} = socket), do: socket

  defp refresh_open_reconciliation(socket) do
    socket
    |> assign_reconciliation(socket.assigns.reconciliation)
    |> load_carried_entries(socket.assigns.carried_page.number)
  end

  defp load_eligible_ids(%{assigns: %{reconciliation: nil}} = socket, _transactions), do: socket

  defp load_eligible_ids(socket, transactions) do
    ids = Enum.map(transactions, & &1.entry_id)

    case Reconciliation.eligible_ids_on_page(
           socket.assigns.reconciliation,
           ids,
           socket.assigns.actor
         ) do
      {:ok, eligible_ids} ->
        assign(socket, :eligible_ids, eligible_ids)

      {:error, _reason} ->
        socket
        |> assign(:eligible_ids, MapSet.new())
        |> put_flash(:error, "Could not load eligible statement entries")
    end
  end

  defp load_previously_reconciled_ids(socket) do
    account = socket.assigns.account

    if is_cash_account?(account) do
      tenant_id = socket.assigns.tenant.id

      case Banking.list_gl_reconciliations_for_account(account.id,
             tenant: tenant_id,
             actor: socket.assigns[:actor]
           ) do
        {:ok, reconciliations} ->
          completed = Enum.filter(reconciliations, &(&1.status == :completed))

          ids =
            completed
            |> Enum.flat_map(& &1.reconciled_transaction_ids)
            |> MapSet.new()

          socket
          |> assign(:previously_reconciled_ids, ids)
          |> assign(:completed_reconciliations, completed)

        {:error, _} ->
          socket
      end
    else
      socket
    end
  end

  # Group transactions: pair reversed entries with their reversals into
  # collapsed groups, leave active entries as standalone.
  defp group_reversed_transactions(transactions, selectable_ids) do
    reversed_original_ids =
      for txn <- transactions,
          txn.entry_status in [:reversed, :pending_reversal],
          into: MapSet.new(),
          do: txn.entry_id

    reversals =
      transactions
      |> Enum.filter(&(&1.reverses_entry_id in reversed_original_ids))
      |> Map.new(&{&1.reverses_entry_id, &1})

    grouped_reversal_ids = MapSet.new(reversals, fn {_id, txn} -> txn.entry_id end)

    Enum.flat_map(transactions, fn txn ->
      reversal = reversals[txn.entry_id]

      cond do
        selectable_pair_member?(txn, reversal, selectable_ids) -> [{:active, txn}]
        txn.entry_id in grouped_reversal_ids -> []
        reversal -> [{:reversed_group, txn, reversal}]
        txn.entry_status == :reversed -> [{:reversed_group, txn, nil}]
        true -> [{:active, txn}]
      end
    end)
  end

  defp selectable_pair_member?(txn, reversal, ids) do
    txn.entry_id in ids or txn.reverses_entry_id in ids or
      (reversal != nil and reversal.entry_id in ids)
  end

  defp filter_by_status(grouped, ""), do: grouped

  defp filter_by_status(grouped, "reversed") do
    Enum.filter(grouped, fn
      {:reversed_group, _, _} -> true
      {:active, txn} -> txn.entry_status == :reversed or not is_nil(txn.reverses_entry_id)
    end)
  end

  defp filter_by_status(grouped, status_str) do
    status = String.to_existing_atom(status_str)

    Enum.filter(grouped, fn
      {:active, txn} -> txn.entry_status == status
      {:reversed_group, _, _} -> false
    end)
  end

  # ============================================================================
  # URL / Params Helpers (socket → socket)
  # ============================================================================

  def maybe_update_dates(socket, params) do
    has_date_params = Map.has_key?(params, "start_date") or Map.has_key?(params, "end_date")

    if has_date_params do
      start_date = parse_date(params["start_date"]) || ~D[2000-01-01]
      end_date = parse_date(params["end_date"]) || Date.utc_today()

      socket
      |> assign(:start_date, start_date)
      |> assign(:end_date, end_date)
    else
      socket
    end
  end

  def maybe_update_page(socket, params) do
    page = parse_int(params["page"]) || socket.assigns.page
    assign(socket, :page, page)
  end

  def maybe_update_sort(socket, %{"sort" => "asc"}), do: assign(socket, :sort_order, :asc)
  def maybe_update_sort(socket, %{"sort" => "desc"}), do: assign(socket, :sort_order, :desc)
  def maybe_update_sort(socket, _params), do: socket

  def maybe_update_status(socket, %{"status" => status}) when status in ~w(posted draft reversed),
    do: assign(socket, :status_filter, status)

  def maybe_update_status(socket, _params), do: assign(socket, :status_filter, "")

  def maybe_select_entry(socket, nil) do
    socket
    |> assign(:selected_entry, nil)
    |> assign(:page_title, account_register_title(socket.assigns.account))
  end

  def maybe_select_entry(socket, entry_id) do
    tenant_id = socket.assigns.tenant.id

    case Explorer.entry(tenant_id, socket.assigns[:actor], entry_id, lines: [:account]) do
      nil ->
        socket
        |> assign(:selected_entry, nil)
        |> assign(:page_title, account_register_title(socket.assigns.account))

      entry ->
        socket
        |> assign(:selected_entry, entry)
        |> assign(
          :page_title,
          "Journal Entry • #{entry.entry_number || String.slice(entry.id, 0, 8)}"
        )
    end
  end

  def register_url(socket, params) do
    params =
      params
      |> Map.put_new(:sort, socket.assigns.sort_order)
      |> Map.update(:start_date, nil, fn d -> date_to_string(d) || "" end)
      |> Map.update(:end_date, nil, fn d -> date_to_string(d) || "" end)
      |> then(fn p ->
        if socket.assigns.from_banking, do: Map.put(p, :from, "banking"), else: p
      end)
      |> then(fn p ->
        status = socket.assigns.status_filter
        if status != "", do: Map.put_new(p, :status, status), else: p
      end)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    ~p"/ledger/accounts/#{socket.assigns.account_id}?#{params}"
  end

  defp account_register_title(nil), do: "Account Register"
  defp account_register_title(account), do: "Account • #{account_display_name(account)}"

  defp account_display_name(%{code: code, name: name})
       when is_binary(code) and code != "" and is_binary(name) and name != "",
       do: "#{code} - #{name}"

  defp account_display_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp account_display_name(%{code: code}) when is_binary(code) and code != "", do: code
  defp account_display_name(%{id: id}) when is_binary(id), do: String.slice(id, 0, 8)
  defp account_display_name(_account), do: "Account"

  defp date_to_string(%Date{} = date), do: Date.to_iso8601(date)
  defp date_to_string(other), do: other

  # ============================================================================
  # Parsing / Utility Helpers
  # ============================================================================

  def parse_date(nil), do: nil
  def parse_date(""), do: nil

  def parse_date(str) when is_binary(str) do
    case Date.from_iso8601(str) do
      {:ok, date} -> date
      {:error, _} -> nil
    end
  end

  defp parse_int(nil), do: nil
  defp parse_int(""), do: nil

  defp parse_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {n, _} -> n
      :error -> nil
    end
  end

  def parse_date_result(nil), do: {:error, :invalid}
  def parse_date_result(""), do: {:error, :invalid}

  def parse_date_result(str) when is_binary(str) do
    case Date.from_iso8601(str) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, :invalid}
    end
  end

  def parse_decimal(nil), do: {:error, :invalid}
  def parse_decimal(""), do: {:error, :invalid}

  def parse_decimal(str) when is_binary(str) do
    case Decimal.parse(str) do
      {decimal, _} -> {:ok, decimal}
      :error -> {:error, :invalid}
    end
  end

  def show_running_balance?(type) when type in ["asset", "liability", "equity"], do: true
  def show_running_balance?(_), do: false

  defp visible_transactions_from_groups(grouped) do
    Enum.flat_map(grouped, fn
      {:active, txn} -> [txn]
      {:reversed_group, txn, nil} -> [txn]
      {:reversed_group, txn, reversal} -> [txn, reversal]
    end)
  end

  def is_cash_account?(account) do
    account && account.sub_type in ["bank", "credit_card"]
  end

  def default_set_balance_form do
    %{
      "balance" => "",
      "as_of_date" => Date.to_iso8601(Date.utc_today())
    }
  end

  # ============================================================================
  # Balance Adjustment Business Logic
  # ============================================================================

  def balance_as_of_date(socket, date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} ->
        tenant_id = socket.assigns.tenant.id
        account = socket.assigns.account
        result = Explorer.balance(tenant_id, socket.assigns[:actor], account.id, date)
        result.balance

      _ ->
        Decimal.new(0)
    end
  end

  defdelegate create_balance_adjustment(tenant, account, adjustment, as_of_date, opts \\ []),
    to: BalanceAdjustment

  # ============================================================================
  # Event Handlers ({:noreply, socket})
  # ============================================================================

  def handle_change_page(%{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    {:noreply,
     push_patch(socket,
       to:
         register_url(socket, %{
           start_date: socket.assigns.start_date,
           end_date: socket.assigns.end_date,
           page: page
         })
     )}
  end

  def handle_prev_page(socket) do
    page = max(1, socket.assigns.page - 1)

    {:noreply,
     push_patch(socket,
       to:
         register_url(socket, %{
           start_date: socket.assigns.start_date,
           end_date: socket.assigns.end_date,
           page: page
         })
     )}
  end

  def handle_next_page(socket) do
    page = min(socket.assigns.register.total_pages, socket.assigns.page + 1)

    {:noreply,
     push_patch(socket,
       to:
         register_url(socket, %{
           start_date: socket.assigns.start_date,
           end_date: socket.assigns.end_date,
           page: page
         })
     )}
  end

  def handle_select_entry(%{"entry-id" => entry_id}, socket) do
    {:noreply,
     push_patch(socket,
       to:
         register_url(socket, %{
           start_date: socket.assigns.start_date,
           end_date: socket.assigns.end_date,
           page: socket.assigns.page,
           sort: socket.assigns.sort_order,
           entry: entry_id
         })
     )}
  end

  def handle_close_detail(socket) do
    {:noreply,
     push_patch(socket,
       to:
         register_url(socket, %{
           start_date: socket.assigns.start_date,
           end_date: socket.assigns.end_date,
           page: socket.assigns.page,
           sort: socket.assigns.sort_order
         })
     )}
  end

  def handle_toggle_date_sort(socket) do
    new_order = if socket.assigns.sort_order == :asc, do: :desc, else: :asc

    {:noreply,
     push_patch(socket,
       to:
         register_url(socket, %{
           start_date: socket.assigns.start_date,
           end_date: socket.assigns.end_date,
           page: socket.assigns.page,
           sort: new_order
         })
     )}
  end

  def handle_open_set_balance_modal(socket) do
    form = default_set_balance_form()
    balance_at_date = balance_as_of_date(socket, form["as_of_date"])

    {:noreply,
     socket
     |> assign(:show_set_balance_modal, true)
     |> assign(:set_balance_form, form)
     |> assign(:set_balance_current, balance_at_date)}
  end

  def handle_close_set_balance_modal(socket) do
    {:noreply, assign(socket, :show_set_balance_modal, false)}
  end

  def handle_update_set_balance_form(params, socket) do
    form = socket.assigns.set_balance_form

    new_date = params["as_of_date"] || form["as_of_date"]
    date_changed? = new_date != form["as_of_date"]

    form =
      form
      |> Map.put("balance", params["balance"] || form["balance"])
      |> Map.put("as_of_date", new_date)

    socket = assign(socket, :set_balance_form, form)

    socket =
      if date_changed? do
        assign(socket, :set_balance_current, balance_as_of_date(socket, new_date))
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_save_set_balance(params, socket) do
    socket = assign(socket, :set_balance_saving, true)
    account = socket.assigns.account
    tenant = socket.assigns.tenant

    with {:ok, new_balance} <- parse_decimal(params["balance"]),
         {:ok, as_of_date} <- parse_date_result(params["as_of_date"]),
         current_balance = balance_as_of_date(socket, Date.to_iso8601(as_of_date)),
         adjustment = Decimal.sub(new_balance, current_balance),
         false <- Decimal.eq?(adjustment, Decimal.new(0)) do
      opts =
        [actor: socket.assigns[:actor]]
        |> maybe_put_period_unlock_context(
          params["period_unlock_password"],
          "Account register balance adjustment override",
          %{"source" => "account_register_set_balance"}
        )

      case create_balance_adjustment(tenant, account, adjustment, as_of_date, opts) do
        {:ok, _entry} ->
          {:noreply,
           socket
           |> assign(:set_balance_saving, false)
           |> assign(:show_set_balance_modal, false)
           |> put_flash(:success, "Balance adjusted successfully")
           |> load_transactions()}

        {:error, reason} ->
          message = register_error_message(reason, "Could not post the balance adjustment.")

          {:noreply,
           socket
           |> assign(:set_balance_saving, false)
           |> put_flash(:error, message)}
      end
    else
      true ->
        {:noreply,
         socket
         |> assign(:set_balance_saving, false)
         |> put_flash(:info, "No adjustment needed - balance already matches")}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(:set_balance_saving, false)
         |> put_flash(:error, "Invalid balance or date")}
    end
  end

  def handle_start_reconciliation(socket) do
    send_update(ReconciliationComponent,
      id: "register-reconciliation",
      action: :start,
      register: socket.assigns.register
    )

    {:noreply, socket}
  end

  def register_error_message(:unresolved_currency, _fallback),
    do: "Ledger currency is unresolved for the statement balances"

  def register_error_message(reason, fallback) do
    errors =
      case reason do
        %Ash.Error.Invalid{errors: errors} -> errors
        error -> [error]
      end

    Enum.find_value(errors, PeriodLock.period_closed_reason(reason) || fallback, fn
      %Ash.Error.Changes.InvalidAttribute{field: :gl_account_id, message: message}
      when is_binary(message) ->
        message <> " Cancel this form and choose Reconcile account to resume the draft."

      %Ash.Error.Changes.InvalidAttribute{field: field, message: message}
      when field in [
             :statement_start_date,
             :statement_end_date,
             :statement_ending_balance,
             :functional_statement_ending_balance,
             :functional_ending_book_balance,
             :functional_difference,
             :adjustment_amount,
             :status,
             :functional_currency,
             :offset_account_id
           ] and
             is_binary(message) ->
        message

      _error ->
        nil
    end)
  end

  def handle_export_csv(socket) do
    visible_transactions = visible_transactions_from_groups(socket.assigns.grouped_transactions)

    if visible_transactions != [] do
      {export_id, file_path, count} =
        Exports.export_account_register!(
          socket.assigns.tenant,
          visible_transactions
        )

      file_name = Path.basename(file_path)
      download_url = ExportDownloads.download_url(socket.assigns.tenant.id, export_id, file_name)

      {:noreply,
       socket
       |> assign(:last_csv_export, %{export_id: export_id, download_url: download_url})
       |> put_flash(:success, "Exported #{count} transactions")}
    else
      {:noreply, put_flash(socket, :info, "No transactions to export")}
    end
  end

  def handle_toggle_cleared(_params, %{assigns: %{reconciliation: nil}} = socket),
    do: {:noreply, socket}

  def handle_toggle_cleared(%{"id" => entry_id}, socket) do
    assigns = socket.assigns
    reconciliation = assigns.reconciliation
    opts = [tenant: assigns.tenant.id, actor: assigns.actor, authorize?: true]

    result =
      cond do
        MapSet.member?(assigns.cleared_ids, entry_id) ->
          Banking.remove_reconciled_transaction(reconciliation, entry_id, opts)

        entry_id in assigns.eligible_ids or entry_id in assigns.carried_page.ids ->
          with {:ok, ids} <-
                 Reconciliation.eligible_ids_on_page(reconciliation, [entry_id], assigns.actor),
               true <- MapSet.member?(ids, entry_id) do
            Banking.add_reconciled_transaction(reconciliation, entry_id, opts)
          else
            _ -> {:error, :ineligible_entry}
          end

        true ->
          {:error, :ineligible_entry}
      end

    case result do
      {:ok, updated} ->
        {:noreply, assign_reconciliation(socket, updated)}

      {:error, :ineligible_entry} ->
        {:noreply, put_flash(socket, :error, "Could not update the cleared selection")}

      {:error, _reason} ->
        socket =
          case Banking.open_gl_reconciliation(assigns.account.id, opts) do
            {:ok, %{id: id} = current} when id == reconciliation.id ->
              assign_reconciliation(socket, current)

            {:ok, _other_or_closed} ->
              socket |> assign_reconciliation(nil) |> load_transactions()

            {:error, _reason} ->
              socket
          end

        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not update the cleared selection. Review the current statement."
         )}
    end
  end

  def assign_reconciliation(socket, nil) do
    assign(socket,
      reconciliation: nil,
      cleared_ids: MapSet.new(),
      eligible_ids: MapSet.new(),
      carried_page: @empty_carried_page,
      reconciliation_progress: nil
    )
  end

  def assign_reconciliation(socket, reconciliation) do
    socket =
      assign(socket,
        reconciliation: reconciliation,
        cleared_ids: MapSet.new(reconciliation.reconciled_transaction_ids || [])
      )

    case Reconciliation.progress(reconciliation, socket.assigns.account, socket.assigns.actor) do
      {:ok, progress} ->
        assign(socket, :reconciliation_progress, progress)

      {:error, _reason} ->
        socket
        |> assign(:reconciliation_progress, nil)
        |> put_flash(:error, "Could not calculate the statement's cleared balance")
    end
  end

  def handle_carried_page(%{"direction" => direction}, socket) do
    page = socket.assigns.carried_page

    case direction do
      "previous" when page.number > 1 ->
        {:noreply, load_carried_entries(socket, page.number - 1)}

      "next" when page.more? ->
        {:noreply, load_carried_entries(socket, page.number + 1)}

      _ ->
        {:noreply, socket}
    end
  end

  defp load_carried_entries(socket, page) do
    statement = socket.assigns.reconciliation

    case Reconciliation.carried_entries(
           statement,
           socket.assigns.account,
           socket.assigns.actor,
           page,
           @carried_page_size
         ) do
      {:ok, %{entries: entries, more?: more?}} ->
        assign(socket, :carried_page, %{
          number: page,
          entries: entries,
          ids: MapSet.new(entries, & &1.entry_id),
          more?: more?
        })

      {:error, _} ->
        socket
        |> assign(:carried_page, %{@empty_carried_page | number: page})
        |> put_flash(:error, "Could not load earlier outstanding entries")
    end
  end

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
end

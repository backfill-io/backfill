# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterLive.ReconciliationComponent do
  @moduledoc """
  LiveComponent for GL account reconciliation in the register view.

  Manages the full reconciliation workflow for manual bank/credit card accounts
  that don't have BankTransaction records:
  1. Setup modal (statement dates and ending balance)
  2. Journal entry line clearing (toggle cleared checkboxes)
  3. Completion (when balanced)

  ## Communication with parent

  Sends these messages to the parent LiveView via `send/2`:
  - `{:reconciliation_started, %{reconciliation: ..., date_from: ..., date_to: ...}}`
  - `{:entry_cleared, entry_id}` — parent adds to cleared_ids
  - `{:entry_uncleared, entry_id}` — parent removes from cleared_ids
  - `{:reconciliation_completed}`
  - `{:reconciliation_cancelled}`
  - `{:put_flash, kind, msg}`
  """
  use BackfillWeb, :live_component

  alias Ash.Resource.Info
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.Banking
  alias Backfill.Ledger.BalanceAdjustment
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Resources.Finance.BankReconciliation

  import BackfillWeb.CoreComponents, only: [icon: 1]
  import BackfillWeb.Components.Modal
  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  @impl true
  def update(%{action: :start} = assigns, socket) do
    register = assigns[:register] || socket.assigns[:register]

    today = Date.utc_today()
    end_of_last_month = Date.add(Date.beginning_of_month(today), -1)
    start_of_last_month = Date.beginning_of_month(end_of_last_month)

    closing = if register, do: register.closing_balance, else: Decimal.new(0)

    {:ok,
     socket
     |> assign(:reconciling, true)
     |> assign(:show_adjustment_modal, false)
     |> assign(:reconcile_form, %{
       "statement_start_date" => Date.to_iso8601(start_of_last_month),
       "statement_end_date" => Date.to_iso8601(end_of_last_month),
       "statement_ending_balance" => format_balance_for_input(closing)
     })}
  end

  def update(%{action: :cancel}, socket) do
    send(self(), {:reconciliation_cancelled})

    {:ok,
     socket
     |> assign(:reconciling, false)
     |> assign(:reconciliation, nil)}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant, assigns.tenant)
      |> assign(:actor, assigns[:actor])
      |> assign(:account, assigns.account)
      |> assign(:register, assigns[:register])
      |> assign(:cleared_ids, assigns[:cleared_ids] || MapSet.new())
      |> assign(:books_closed_through, assigns[:books_closed_through])

    socket =
      if socket.assigns[:initialized] do
        socket
      else
        socket
        |> assign(:reconciling, false)
        |> assign(:reconciliation, nil)
        |> assign(:reconcile_form, default_reconcile_form())
        |> assign(:show_adjustment_modal, false)
        |> assign(:initialized, true)
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("cancel_reconciliation", _params, socket) do
    send(self(), {:reconciliation_cancelled})

    {:noreply,
     socket
     |> assign(:reconciling, false)
     |> assign(:reconciliation, nil)}
  end

  @impl true
  def handle_event("update_reconcile_form", params, socket) do
    form = socket.assigns.reconcile_form

    new_form =
      form
      |> Map.put(
        "statement_start_date",
        params["statement_start_date"] || form["statement_start_date"]
      )
      |> Map.put("statement_end_date", params["statement_end_date"] || form["statement_end_date"])
      |> Map.put(
        "statement_ending_balance",
        params["statement_ending_balance"] || form["statement_ending_balance"]
      )

    {:noreply, assign(socket, :reconcile_form, new_form)}
  end

  @impl true
  def handle_event("begin_reconciliation", _params, socket) do
    tenant = socket.assigns.tenant
    account = socket.assigns.account
    register = socket.assigns.register
    form = socket.assigns.reconcile_form

    with {:ok, start_date} <- Date.from_iso8601(form["statement_start_date"]),
         {:ok, end_date} <- Date.from_iso8601(form["statement_end_date"]),
         {statement_balance, _} <- parse_decimal(form["statement_ending_balance"]),
         opening = if(register, do: register.opening_balance, else: Decimal.new(0)),
         closing = if(register, do: register.closing_balance, else: Decimal.new(0)),
         {:ok, snapshot} <-
           CurrencyReconciliation.snapshot(
             tenant.id,
             tenant.functional_currency,
             tenant.functional_currency,
             end_date,
             statement_balance,
             closing
           ),
         {:ok, reconciliation} <-
           Banking.create_gl_reconciliation(
             snapshot
             |> Map.take(Info.action(BankReconciliation, :create_for_gl_account).accept)
             |> Map.merge(%{
               tenant_id: tenant.id,
               gl_account_id: account.id,
               statement_start_date: start_date,
               statement_end_date: end_date,
               beginning_balance: opening
             }),
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
      send(
        self(),
        {:reconciliation_started,
         %{reconciliation: reconciliation, date_from: start_date, date_to: end_date}}
      )

      send(
        self(),
        {:put_flash, :info,
         "Reconciliation started. Difference: #{format_currency(snapshot.difference, snapshot.statement_currency)}"}
      )

      {:noreply,
       socket
       |> assign(:reconciliation, reconciliation)
       |> assign(:reconciling, false)}
    else
      {:error, reason} ->
        send(self(), {:put_flash, :error, "Failed to start reconciliation: #{inspect(reason)}"})
        {:noreply, socket}

      _invalid_input ->
        send(self(), {:put_flash, :error, "Invalid date or balance format"})
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("complete_reconciliation", _params, socket) do
    tenant = socket.assigns.tenant
    reconciliation = socket.assigns.reconciliation

    if reconciliation do
      case Banking.complete_bank_reconciliation(reconciliation, %{},
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
        {:ok, completed} ->
          send(self(), {:reconciliation_completed, completed})
          send(self(), {:put_flash, :info, "Reconciliation completed successfully!"})

          {:noreply,
           socket
           |> assign(:reconciling, false)
           |> assign(:reconciliation, nil)}

        {:error, reason} ->
          send(
            self(),
            {:put_flash, :error, "Failed to complete reconciliation: #{inspect(reason)}"}
          )

          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("show_adjustment", _params, socket) do
    {:noreply, assign(socket, :show_adjustment_modal, true)}
  end

  @impl true
  def handle_event("cancel_adjustment", _params, socket) do
    {:noreply, assign(socket, :show_adjustment_modal, false)}
  end

  @impl true
  def handle_event("confirm_adjustment", params, socket) do
    reconciliation = socket.assigns.reconciliation
    account = socket.assigns.account
    statement_balance = reconciliation.statement_ending_balance || Decimal.new(0)

    cleared_balance =
      cleared_balance(socket.assigns.register, socket.assigns.cleared_ids, account.type)

    difference = Decimal.sub(statement_balance, cleared_balance)

    send(
      self(),
      {:create_adjustment_and_complete,
       %{
         reconciliation: reconciliation,
         difference: difference,
         period_unlock_password: params["period_unlock_password"],
         memo: "Reconciliation adjustment — #{account.name}"
       }}
    )

    {:noreply,
     socket
     |> assign(:show_adjustment_modal, false)
     |> assign(:reconciling, false)
     |> assign(:reconciliation, nil)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <%= if @reconciling && is_nil(@reconciliation) do %>
        <.reconciliation_setup_modal form={@reconcile_form} myself={@myself} />
      <% end %>

      <%= if @reconciliation do %>
        <.reconciliation_status_bar
          reconciliation={@reconciliation}
          register={@register}
          cleared_ids={@cleared_ids}
          account={@account}
          tenant={@tenant}
          books_closed_through={@books_closed_through}
          myself={@myself}
        />
      <% end %>

      <%= if @show_adjustment_modal do %>
        <.adjustment_confirmation_modal
          reconciliation={@reconciliation}
          register={@register}
          cleared_ids={@cleared_ids}
          account={@account}
          books_closed_through={@books_closed_through}
          myself={@myself}
        />
      <% end %>
    </div>
    """
  end

  # ===========================================================================
  # Template Components
  # ===========================================================================

  attr(:form, :map, required: true)
  attr(:myself, :any, required: true)

  defp reconciliation_setup_modal(assigns) do
    ~H"""
    <.modal
      title="Start Reconciliation"
      subtitle="Enter your statement details to begin reconciling transactions."
      on_close="cancel_reconciliation"
      id="reconciliation-modal"
      show_close_button={false}
      phx_target={@myself}
    >
      <form
        phx-change="update_reconcile_form"
        phx-submit="begin_reconciliation"
        phx-target={@myself}
        id="reconcile-form"
      >
        <div class="space-y-4">
          <div class="grid grid-cols-2 gap-4">
            <div>
              <label class="label">
                <span class="label-text font-medium">Statement Start</span>
              </label>
              <input
                type="date"
                name="statement_start_date"
                value={@form["statement_start_date"]}
                class="input input-bordered w-full"
              />
            </div>
            <div>
              <label class="label">
                <span class="label-text font-medium">Statement End</span>
              </label>
              <input
                type="date"
                name="statement_end_date"
                value={@form["statement_end_date"]}
                class="input input-bordered w-full"
              />
            </div>
          </div>

          <div>
            <label class="label">
              <span class="label-text font-medium">Statement Ending Balance</span>
            </label>
            <div class="relative">
              <span class="absolute left-3 top-1/2 -translate-y-1/2 text-base-content/50">$</span>
              <input
                type="text"
                name="statement_ending_balance"
                value={@form["statement_ending_balance"]}
                placeholder="0.00"
                class="input input-bordered w-full pl-7"
              />
            </div>
            <p class="text-xs text-base-content/50 mt-1">
              Enter the ending balance from your bank or credit card statement.
            </p>
          </div>
        </div>
      </form>

      <:footer>
        <button
          type="button"
          phx-click="cancel_reconciliation"
          phx-target={@myself}
          class="btn btn-ghost"
        >
          Cancel
        </button>
        <button type="submit" form="reconcile-form" class="btn btn-primary">
          <.icon name="hero-check-badge" class="size-4 mr-1" /> Begin Reconciliation
        </button>
      </:footer>
    </.modal>
    """
  end

  attr(:reconciliation, :map, required: true)
  attr(:register, :map, required: true)
  attr(:cleared_ids, :any, required: true)
  attr(:account, :map, required: true)
  attr(:tenant, :map, required: true)
  attr(:books_closed_through, :any, default: nil)
  attr(:myself, :any, required: true)

  defp reconciliation_status_bar(assigns) do
    statement_balance = assigns.reconciliation.statement_ending_balance || Decimal.new(0)
    register = assigns.register
    cleared_ids = assigns.cleared_ids

    transactions = if register, do: register.transactions, else: []
    cleared_balance = cleared_balance(register, cleared_ids, assigns.account.type)
    difference = Decimal.sub(statement_balance, cleared_balance)

    is_balanced =
      CurrencyReconciliation.balanced?(%{
        assigns.reconciliation
        | difference: difference,
          functional_difference: difference
      })

    cleared_count = MapSet.size(cleared_ids)

    # Only count active (clearable) transactions — exclude reversed entries and reversals
    clearable_transactions =
      Enum.count(transactions, fn txn ->
        txn.entry_status not in [:reversed, :pending_reversal] and is_nil(txn.reverses_entry_id)
      end)

    total_transactions = clearable_transactions

    assigns =
      assigns
      |> assign(:cleared_balance, cleared_balance)
      |> assign(:difference, difference)
      |> assign(:is_balanced, is_balanced)
      |> assign(:cleared_count, cleared_count)
      |> assign(:total_transactions, total_transactions)

    ~H"""
    <div class="fixed bottom-0 left-0 right-0 z-40 bg-base-200 border-t border-neutral shadow-lg">
      <div class="max-w-7xl mx-auto px-4 py-3">
        <div class="flex items-center justify-between">
          <div class="flex items-center gap-6">
            <div>
              <span class="text-sm text-base-content/60">Statement Balance:</span>
              <span class="ml-2 font-mono font-medium">
                {format_currency(
                  @reconciliation.statement_ending_balance,
                  @reconciliation.statement_currency
                )}
              </span>
            </div>
            <div>
              <span class="text-sm text-base-content/60">Cleared Balance:</span>
              <span class="ml-2 font-mono font-medium">
                {format_currency(@cleared_balance, @reconciliation.statement_currency)}
              </span>
            </div>
            <div>
              <span class="text-sm text-base-content/60">Difference:</span>
              <span class={[
                "ml-2 font-mono font-bold",
                @is_balanced && "text-success",
                not @is_balanced && "text-error"
              ]}>
                {format_currency(@difference, @reconciliation.statement_currency)}
              </span>
            </div>
          </div>

          <div class="flex items-center gap-4">
            <span class="text-sm text-base-content/60">
              <span class="font-medium">{@cleared_count}</span> of {@total_transactions} cleared
            </span>
            <%= if @is_balanced do %>
              <span class="badge badge-success gap-1">
                <.icon name="hero-check-circle" class="size-4" /> Balanced
              </span>
            <% end %>
          </div>

          <div class="flex items-center gap-2">
            <button
              type="button"
              phx-click="cancel_reconciliation"
              phx-target={@myself}
              class="btn btn-sm btn-ghost"
            >
              Cancel
            </button>
            <%= if not @is_balanced do %>
              <button
                type="button"
                phx-click="show_adjustment"
                phx-target={@myself}
                class="btn btn-sm btn-ghost text-error"
              >
                <.icon name="hero-adjustments-horizontal" class="size-4 mr-1" /> Create Adjustment
              </button>
            <% end %>
            <button
              type="button"
              phx-click="complete_reconciliation"
              phx-target={@myself}
              disabled={not @is_balanced}
              class="btn btn-sm btn-primary"
            >
              <.icon name="hero-check" class="size-4 mr-1" /> Complete Reconciliation
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:reconciliation, :map, required: true)
  attr(:register, :map, required: true)
  attr(:cleared_ids, :any, required: true)
  attr(:account, :map, required: true)
  attr(:books_closed_through, :any, default: nil)
  attr(:myself, :any, required: true)

  defp adjustment_confirmation_modal(assigns) do
    statement_balance = assigns.reconciliation.statement_ending_balance || Decimal.new(0)

    cleared_balance =
      cleared_balance(assigns.register, assigns.cleared_ids, assigns.account.type)

    difference = Decimal.sub(statement_balance, cleared_balance)

    assigns =
      assigns
      |> assign(:difference, difference)
      |> assign(:is_debit, BalanceAdjustment.debit_adjustment?(assigns.account.type, difference))
      |> assign(:abs_difference, Decimal.abs(difference))
      |> assign(
        :adjustment_closed?,
        closed_period?(assigns.reconciliation.statement_end_date, assigns.books_closed_through)
      )

    ~H"""
    <.modal
      title="Create Reconciliation Adjustment"
      subtitle="An adjusting journal entry will be created to balance the reconciliation."
      on_close="cancel_adjustment"
      id="adjustment-confirmation-modal"
      phx_target={@myself}
    >
      <form
        id="reconciliation-adjustment-form"
        phx-submit="confirm_adjustment"
        phx-target={@myself}
        class="space-y-4"
      >
        <div class="bg-base-200 rounded-lg p-4 space-y-3">
          <div class="flex justify-between text-sm">
            <span class="text-base-content/60">Adjustment Amount</span>
            <span class="font-mono font-bold text-error">
              {format_currency(@difference, @reconciliation.statement_currency)}
            </span>
          </div>
          <div class="border-t border-neutral/30 pt-3 space-y-2 text-sm">
            <div class="flex justify-between">
              <span class="text-base-content/60">
                {if @is_debit, do: "Debit", else: "Credit"}: {@account.name}
              </span>
              <span class="font-mono">
                {format_currency(@abs_difference, @reconciliation.statement_currency)}
              </span>
            </div>
            <div class="flex justify-between">
              <span class="text-base-content/60">
                {if @is_debit, do: "Credit", else: "Debit"}: Opening Balance Equity
              </span>
              <span class="font-mono">
                {format_currency(@abs_difference, @reconciliation.statement_currency)}
              </span>
            </div>
          </div>
        </div>

        <div class="text-sm text-base-content/60">
          <p>
            Memo: <span class="text-base-content">Reconciliation adjustment — {@account.name}</span>
          </p>
          <p class="mt-1">
            Date: <span class="text-base-content">{Calendar.strftime(@reconciliation.statement_end_date, "%b %d, %Y")}</span>
          </p>
        </div>
        <%= if @adjustment_closed? do %>
          <div class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-sm text-warning">
            <div class="flex items-center gap-2 font-medium">
              <.icon name="hero-lock-closed" class="size-4" /> Closed period
            </div>
            <%= if (@tenant.closing_date_enforcement || :password) == :password do %>
              <label class="mt-3 block text-sm font-medium text-base-content/70">
                Closing-Date Password
              </label>
              <input
                type="password"
                name="period_unlock_password"
                autocomplete="off"
                class="mt-1 w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:ring-2 focus:ring-primary"
              />
            <% else %>
              <p class="mt-2 text-warning">Hard block mode rejects locked-period adjustments.</p>
            <% end %>
          </div>
        <% end %>
      </form>

      <:footer>
        <button
          type="button"
          phx-click="cancel_adjustment"
          phx-target={@myself}
          class="btn btn-ghost"
        >
          Cancel
        </button>
        <button
          type="submit"
          form="reconciliation-adjustment-form"
          class="btn btn-primary"
        >
          <.icon name="hero-check" class="size-4 mr-1" /> Adjust & Complete
        </button>
      </:footer>
    </.modal>
    """
  end

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp cleared_balance(nil, _cleared_ids, _type), do: Decimal.new(0)

  defp cleared_balance(register, cleared_ids, type) do
    register.transactions
    |> Enum.filter(&MapSet.member?(cleared_ids, &1.entry_id))
    |> Enum.reduce(register.opening_balance, fn line, balance ->
      Decimal.add(
        balance,
        AccountBalance.calculate_balance(type, line.debit_amount, line.credit_amount)
      )
    end)
  end

  defp default_reconcile_form do
    %{
      "statement_start_date" => "",
      "statement_end_date" => Date.to_iso8601(Date.utc_today()),
      "statement_ending_balance" => ""
    }
  end

  defp format_balance_for_input(nil), do: ""
  defp format_balance_for_input(%Decimal{} = balance), do: Decimal.to_string(balance)
  defp format_balance_for_input(_), do: ""

  defp parse_decimal(str) when is_binary(str) do
    str
    |> String.replace(",", "")
    |> String.replace("$", "")
    |> String.trim()
    |> Decimal.parse()
  end

  defp parse_decimal(_), do: :error

  defp closed_period?(%Date{} = entry_date, %Date{} = closed_through),
    do: Date.compare(entry_date, closed_through) != :gt

  defp closed_period?(_entry_date, _closed_through), do: false
end

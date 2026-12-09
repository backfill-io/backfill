# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.ReconciliationComponent do
  @moduledoc """
  LiveComponent for bank account reconciliation.

  Manages the full reconciliation workflow:
  1. Setup modal (statement dates and ending balance)
  2. Transaction clearing (toggle reconciled checkboxes)
  3. Completion (when balanced)

  ## Communication with parent

  Sends these messages to the parent LiveView via `send/2`:
  - `{:reconciliation_started, %{reconciliation: ..., date_from: ..., date_to: ...}}`
  - `{:reconciliation_toggled}` — parent should reload transactions
  - `{:reconciliation_completed}`
  - `{:reconciliation_cancelled}`
  - `{:put_flash, kind, msg}`
  """
  use BackfillWeb, :live_component

  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankTransactionSuccessorService

  import BackfillWeb.CoreComponents, only: [icon: 1]
  import BackfillWeb.Components.Modal
  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  @impl true
  def update(%{action: :start} = assigns, socket) do
    # Triggered by parent via send_update to open the reconciliation modal
    account = assigns[:account] || socket.assigns.account

    today = Date.utc_today()
    end_of_last_month = Date.add(Date.beginning_of_month(today), -1)
    start_of_last_month = Date.beginning_of_month(end_of_last_month)

    {:ok,
     socket
     |> assign(:reconciling, true)
     |> assign(:reconcile_form, %{
       "statement_start_date" => Date.to_iso8601(start_of_last_month),
       "statement_end_date" => Date.to_iso8601(end_of_last_month),
       "statement_ending_balance" => format_balance_for_input(account.current_balance)
     })
     |> assign(:reconciled_in_session, MapSet.new())}
  end

  def update(%{action: :cancel}, socket) do
    send(self(), {:reconciliation_cancelled})

    {:ok,
     socket
     |> assign(:reconciling, false)
     |> assign(:reconciliation, nil)
     |> assign(:reconciled_in_session, MapSet.new())}
  end

  def update(%{action: :update_form, params: params}, socket) do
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

    {:ok, assign(socket, :reconcile_form, new_form)}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant, assigns.tenant)
      |> assign(:actor, assigns.actor)
      |> assign(:account, assigns.account)
      |> assign(:transactions, assigns[:transactions] || [])

    socket =
      if socket.assigns[:initialized] do
        socket
      else
        socket
        |> assign(:reconciling, false)
        |> assign(:reconciliation, nil)
        |> assign(:reconcile_form, default_reconcile_form())
        |> assign(:reconciled_in_session, MapSet.new())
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
     |> assign(:reconciliation, nil)
     |> assign(:reconciled_in_session, MapSet.new())}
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
    form = socket.assigns.reconcile_form

    with {:ok, start_date} <- Date.from_iso8601(form["statement_start_date"]),
         {:ok, end_date} <- Date.from_iso8601(form["statement_end_date"]),
         {statement_balance, _} <- parse_decimal(form["statement_ending_balance"]),
         {:ok, book_balance} <-
           CurrencyReconciliation.book_balance(
             account,
             start_date,
             end_date,
             tenant.id,
             socket.assigns.actor
           ),
         {:ok, snapshot} <-
           CurrencyReconciliation.snapshot(
             tenant.id,
             account.currency,
             tenant.functional_currency,
             end_date,
             statement_balance,
             book_balance
           ) do
      case Banking.create_bank_reconciliation(
             Map.merge(snapshot, %{
               tenant_id: tenant.id,
               bank_account_id: account.id,
               statement_start_date: start_date,
               statement_end_date: end_date,
               beginning_balance: account.current_balance
             }),
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
        {:ok, reconciliation} ->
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

          {:noreply, assign(socket, :reconciliation, reconciliation)}

        {:error, reason} ->
          send(
            self(),
            {:put_flash, :error, "Failed to start reconciliation: #{inspect(reason)}"}
          )

          {:noreply, socket}
      end
    else
      {:error, {:currency_mismatch, mismatch}} ->
        send(
          self(),
          {:put_flash, :error,
           "Transaction #{mismatch.transaction_id} is #{mismatch.got}; expected #{mismatch.expected}."}
        )

        {:noreply, socket}

      {:error, reason} when reason in [:rate_unavailable, :stale_rate] ->
        send(self(), {:put_flash, :error, "A current FX rate is required for reconciliation."})
        {:noreply, socket}

      _ ->
        send(self(), {:put_flash, :error, "Invalid date or balance format"})
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_reconciled", %{"id" => transaction_id}, socket) do
    tenant = socket.assigns.tenant
    reconciliation = socket.assigns.reconciliation
    reconciled_in_session = socket.assigns.reconciled_in_session

    if reconciliation do
      transaction = Enum.find(socket.assigns.transactions, &(&1.id == transaction_id))

      if transaction do
        if MapSet.member?(reconciled_in_session, transaction_id) do
          case BankTransactionSuccessorService.unreconcile(
                 transaction,
                 tenant,
                 successor_opts(socket, reconciliation, transaction, :unreconcile)
               ) do
            {:ok, _} ->
              send(self(), {:reconciliation_toggled})

              {:noreply,
               assign(
                 socket,
                 :reconciled_in_session,
                 MapSet.delete(reconciled_in_session, transaction_id)
               )}

            {:error, reason} ->
              send(
                self(),
                {:put_flash, :error, "Transaction could not be unreconciled: #{inspect(reason)}"}
              )

              {:noreply, socket}
          end
        else
          case BankTransactionSuccessorService.reconcile(
                 transaction,
                 tenant,
                 successor_opts(socket, reconciliation, transaction, :reconcile)
               ) do
            {:ok, _} ->
              send(self(), {:reconciliation_toggled})

              {:noreply,
               assign(
                 socket,
                 :reconciled_in_session,
                 MapSet.put(reconciled_in_session, transaction_id)
               )}

            {:error, reason} ->
              send(
                self(),
                {:put_flash, :error, "Transaction could not be reconciled: #{inspect(reason)}"}
              )

              {:noreply, socket}
          end
        end
      else
        {:noreply, socket}
      end
    else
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
             actor: socket.assigns.actor
           ) do
        {:ok, _} ->
          send(self(), {:reconciliation_completed})
          send(self(), {:put_flash, :info, "Reconciliation completed successfully!"})

          {:noreply,
           socket
           |> assign(:reconciling, false)
           |> assign(:reconciliation, nil)
           |> assign(:reconciled_in_session, MapSet.new())}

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
  def render(assigns) do
    ~H"""
    <div>
      <%= if @reconciling && is_nil(@reconciliation) do %>
        <.reconciliation_setup_modal form={@reconcile_form} myself={@myself} />
      <% end %>

      <%= if @reconciliation do %>
        <.reconciliation_status_bar
          reconciliation={@reconciliation}
          reconciled_count={MapSet.size(@reconciled_in_session)}
          transactions={@transactions}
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
      subtitle="Enter your bank statement details to begin reconciling transactions."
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
              Enter the ending balance from your bank statement.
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
  attr(:reconciled_count, :integer, required: true)
  attr(:transactions, :list, required: true)
  attr(:myself, :any, required: true)

  defp reconciliation_status_bar(assigns) do
    difference = assigns.reconciliation.difference || Decimal.new(0)
    is_balanced = CurrencyReconciliation.balanced?(assigns.reconciliation)
    total_transactions = length(assigns.transactions)

    assigns =
      assigns
      |> assign(:difference, difference)
      |> assign(:is_balanced, is_balanced)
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
              <span class="text-sm text-base-content/60">Book Balance:</span>
              <span class="ml-2 font-mono font-medium">
                {format_currency(
                  @reconciliation.ending_book_balance,
                  @reconciliation.statement_currency
                )}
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
            <div>
              <span class="text-sm text-base-content/60">Functional / FX:</span>
              <span class="ml-2 font-mono font-medium">
                {format_currency(
                  @reconciliation.functional_difference,
                  @reconciliation.functional_currency
                )} / {format_currency(
                  @reconciliation.fx_residual,
                  @reconciliation.functional_currency
                )}
              </span>
            </div>
          </div>

          <div class="flex items-center gap-4">
            <span class="text-sm text-base-content/60">
              <span class="font-medium">{@reconciled_count}</span> of {@total_transactions} reconciled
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

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp default_reconcile_form do
    %{
      "statement_end_date" => Date.to_iso8601(Date.utc_today()),
      "statement_ending_balance" => ""
    }
  end

  defp successor_opts(socket, reconciliation, transaction, action) do
    predecessor =
      get_in(transaction.metadata || %{}, ["bank_successor_attempt_id"]) ||
        get_in(transaction.metadata || %{}, ["bank_mutation_attempt_id"]) || "legacy"

    [
      actor: socket.assigns[:actor],
      surface: :ui,
      idempotency_scope: "bank-transaction:ui:reconciliation:#{action}",
      idempotency_key: "#{reconciliation.id}:#{transaction.id}:#{predecessor}",
      correlation_id: "bank-reconciliation:#{reconciliation.id}",
      executor_id: "BackfillWeb.BankAccountsLive.ReconciliationComponent",
      reconciliation: reconciliation
    ]
  end

  defp format_balance_for_input(nil), do: ""
  defp format_balance_for_input(balance), do: Decimal.to_string(balance)

  defp parse_decimal(str) when is_binary(str) do
    str
    |> String.replace(",", "")
    |> String.replace("$", "")
    |> String.trim()
    |> Decimal.parse()
  end

  defp parse_decimal(_), do: :error
end

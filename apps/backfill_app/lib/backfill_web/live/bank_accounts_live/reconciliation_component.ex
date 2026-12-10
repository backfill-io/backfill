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
  - `{:reconciliation_toggled, reconciliation}` — refreshes the saved selections and transactions
  - `{:reconciliation_completed}`
  - `{:reconciliation_cancelled}`
  - `{:put_flash, kind, msg}`
  """
  use BackfillWeb, :live_component

  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.Banking
  alias Backfill.Finance.BankTransactionSuccessorService
  alias BackfillWeb.Live.UserAuthHooks

  import BackfillWeb.CoreComponents, only: [icon: 1]
  import BackfillWeb.Components.Modal
  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  @impl true
  def update(%{action: :start} = assigns, socket) do
    account = assigns[:account] || socket.assigns.account

    case open_statement(account, socket.assigns.actor) do
      {:ok, nil} ->
        last = Date.add(Date.beginning_of_month(Date.utc_today()), -1)

        {:ok,
         assign(socket,
           reconciling: true,
           reconcile_form: %{
             "statement_start_date" => Date.to_iso8601(Date.beginning_of_month(last)),
             "statement_end_date" => Date.to_iso8601(last),
             "statement_ending_balance" => format_balance_for_input(account.current_balance)
           }
         )}

      {:ok, statement} ->
        {:ok, show_statement(socket, statement)}

      {:error, _reason} ->
        send(self(), {:put_flash, :error, "Could not check for an open reconciliation."})
        {:ok, socket}
    end
  end

  def update(%{action: :cancel}, socket) do
    send(self(), {:reconciliation_cancelled})

    {:ok,
     socket
     |> assign(:reconciling, false)
     |> assign(:reconciliation, nil)}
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
    account_changed? =
      socket.assigns[:account] != nil && socket.assigns.account.id != assigns.account.id

    socket =
      socket
      |> assign(:tenant, assigns.tenant)
      |> assign(:actor, assigns.actor)
      |> assign(:user_token, assigns.user_token)
      |> assign(:impersonation_token, assigns.impersonation_token)
      |> assign(:account, assigns.account)
      |> assign(:transactions, assigns[:transactions] || [])

    socket =
      if socket.assigns[:initialized] && not account_changed? do
        socket
      else
        socket
        |> assign(:reconciling, false)
        |> assign(:reconciliation, nil)
        |> assign(:reconcile_form, default_reconcile_form())
        |> assign(:initialized, true)
        |> resume_open_statement()
      end

    {:ok, socket}
  end

  defp open_statement(account, actor) do
    Banking.open_feed_reconciliation(account.id,
      tenant: account.tenant_id,
      actor: actor,
      authorize?: true
    )
  end

  defp resume_open_statement(socket) do
    with true <- connected?(socket),
         {:ok, statement} when not is_nil(statement) <-
           open_statement(socket.assigns.account, socket.assigns.actor) do
      show_statement(socket, statement)
    else
      _ -> socket
    end
  end

  defp show_statement(socket, statement) do
    send(
      self(),
      {:reconciliation_started,
       %{
         reconciliation: statement,
         date_from: statement.statement_start_date,
         date_to: statement.statement_end_date
       }}
    )

    assign(socket, reconciliation: statement, reconciling: false)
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
  def handle_event("begin_reconciliation", params, socket) do
    UserAuthHooks.with_fresh_actor(socket, &begin_reconciliation(&1, params))
  end

  def handle_event("toggle_reconciled", %{"id" => id}, socket) do
    UserAuthHooks.with_fresh_actor(socket, &toggle_reconciled(&1, id))
  end

  def handle_event("complete_reconciliation", _params, socket) do
    UserAuthHooks.with_fresh_actor(socket, &complete_reconciliation/1)
  end

  def handle_event("discard_reconciliation", _params, socket) do
    UserAuthHooks.with_fresh_actor(socket, &discard_reconciliation/1)
  end

  defp discard_reconciliation(%{assigns: %{reconciliation: nil}} = socket), do: {:noreply, socket}

  defp discard_reconciliation(socket) do
    %{reconciliation: draft, actor: actor} = socket.assigns

    case Banking.destroy_bank_reconciliation(draft,
           tenant: draft.tenant_id,
           actor: actor,
           authorize?: true
         ) do
      :ok ->
        send(self(), {:reconciliation_cancelled})
        send(self(), {:put_flash, :info, "Reconciliation draft discarded."})
        {:noreply, assign(socket, reconciliation: nil, reconciling: false)}

      {:error, _} ->
        fail(socket, "Review the current draft and undo its selections before discarding.")
    end
  end

  defp begin_reconciliation(socket, params) do
    %{account: account, actor: actor} = socket.assigns

    form =
      Map.merge(
        socket.assigns.reconcile_form,
        Map.take(params, Map.keys(socket.assigns.reconcile_form))
      )

    socket = assign(socket, :reconcile_form, form)

    with {:ok, start_date} <- Date.from_iso8601(form["statement_start_date"]),
         {:ok, end_date} <- Date.from_iso8601(form["statement_end_date"]),
         {%Decimal{coef: coef} = amount, ""} when is_integer(coef) <-
           parse_decimal(form["statement_ending_balance"]),
         {:ok, reconciliation} <-
           CurrencyReconciliation.start_statement(
             account.id,
             actor.tenant,
             start_date,
             end_date,
             amount,
             actor
           ) do
      send(
        self(),
        {:put_flash, :info,
         "Reconciliation started. Difference: #{format_currency(reconciliation.difference, reconciliation.statement_currency)}"}
      )

      {:noreply, show_statement(socket, reconciliation)}
    else
      {:error, {:currency_mismatch, mismatch}} ->
        fail(
          socket,
          "Transaction #{mismatch.transaction_id} is #{mismatch.got}; expected #{mismatch.expected}."
        )

      {:error, reason} when reason in [:rate_unavailable, :stale_rate] ->
        fail(socket, "A current FX rate is required for reconciliation.")

      {:error, %Ash.Error.Changes.InvalidAttribute{message: message}} ->
        fail(socket, message)

      {:error, %Ash.Error.Forbidden{}} ->
        fail(socket, "You do not have permission to start this reconciliation.")

      {:error, reason} when reason != :invalid_format and reason != :invalid_date ->
        fail(socket, "Failed to start reconciliation: #{inspect(reason)}")

      _ ->
        fail(socket, "Invalid date or balance format")
    end
  end

  defp toggle_reconciled(%{assigns: %{reconciliation: nil}} = socket, _id), do: {:noreply, socket}

  defp toggle_reconciled(socket, id) do
    %{reconciliation: statement, transactions: transactions, tenant: tenant, actor: actor} =
      socket.assigns

    case Enum.find(transactions, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      transaction ->
        result =
          if id in statement.reconciled_transaction_ids do
            BankTransactionSuccessorService.unreconcile(
              transaction,
              tenant,
              successor_opts(socket, statement, transaction, :unreconcile)
            )
          else
            BankTransactionSuccessorService.reconcile(
              transaction,
              tenant,
              successor_opts(socket, statement, transaction, :reconcile)
            )
          end

        with {:ok, _transaction} <- result,
             {:ok, saved} <-
               Banking.get_bank_reconciliation(statement.id,
                 tenant: tenant.id,
                 actor: actor,
                 authorize?: true
               ) do
          send(self(), {:reconciliation_toggled, saved})
          {:noreply, assign(socket, :reconciliation, saved)}
        else
          {:error, reason} -> fail(socket, "Could not update reconciliation: #{inspect(reason)}")
        end
    end
  end

  defp complete_reconciliation(%{assigns: %{reconciliation: nil}} = socket),
    do: {:noreply, socket}

  defp complete_reconciliation(socket) do
    %{reconciliation: statement, account: account, actor: actor} = socket.assigns

    case CurrencyReconciliation.complete_statement(statement, account.id, actor) do
      {:ok, {:completed, _statement}} ->
        send(self(), {:reconciliation_completed})
        send(self(), {:put_flash, :info, "Reconciliation completed successfully!"})
        {:noreply, assign(socket, reconciling: false, reconciliation: nil)}

      {:ok, {:review, updated}} ->
        send(self(), {:reconciliation_toggled, updated})

        send(
          self(),
          {:put_flash, :info, "Review the refreshed balance and selections before completing."}
        )

        {:noreply, assign(socket, :reconciliation, updated)}

      {:error, error} ->
        fail(socket, "Failed to complete reconciliation: #{Exception.message(error)}")
    end
  end

  defp fail(socket, message) do
    send(self(), {:put_flash, :error, message})
    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="bank-reconciliation-component">
      <%= if @reconciling && is_nil(@reconciliation) do %>
        <.reconciliation_setup_modal form={@reconcile_form} myself={@myself} />
      <% end %>

      <%= if @reconciliation do %>
        <.reconciliation_status_bar
          reconciliation={@reconciliation}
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
  attr(:myself, :any, required: true)

  defp reconciliation_status_bar(assigns) do
    difference = assigns.reconciliation.difference || Decimal.new(0)
    is_balanced = CurrencyReconciliation.balanced?(assigns.reconciliation)

    assigns =
      assigns
      |> assign(:difference, difference)
      |> assign(:is_balanced, is_balanced)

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
              <span class="font-medium">{@reconciliation.transaction_count}</span> bank transactions selected
            </span>
            <%= if @is_balanced do %>
              <span class="badge badge-success gap-1">
                <.icon name="hero-check-circle" class="size-4" /> Balanced
              </span>
            <% end %>
          </div>

          <div class="flex items-center gap-2">
            <button
              :if={@reconciliation.reconciled_transaction_ids == []}
              type="button"
              phx-click="discard_reconciliation"
              phx-target={@myself}
              data-confirm="Discard this reconciliation draft?"
              class="btn btn-sm btn-ghost"
            >
              Discard draft
            </button>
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
              class="btn btn-sm btn-primary"
            >
              <.icon name="hero-check" class="size-4 mr-1" /> {if @is_balanced, do: "Complete Reconciliation", else: "Refresh Book Balance"}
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

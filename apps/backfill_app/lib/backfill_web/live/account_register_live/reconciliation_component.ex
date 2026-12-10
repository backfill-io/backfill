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
  - `{:reconciliation_started, reconciliation}`
  - `{:create_adjustment_and_complete, params}`
  - `{:reconciliation_completed, reconciliation}`
  - `{:reconciliation_changed, reason, reconciliation}`
  - `{:reconciliation_discarded}`
  - `{:put_flash, kind, msg}`
  """
  use BackfillWeb, :live_component

  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Platform}
  alias Backfill.Ledger.{BalanceAdjustment, PeriodLock, ReconciliationOpening}
  alias BackfillWeb.AccountRegisterLive.Data

  import BackfillWeb.Live.UserAuthHooks, only: [with_fresh_actor: 2]
  import BackfillWeb.CoreComponents, only: [icon: 1]
  import BackfillWeb.Components.Modal
  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2, format_date: 1]

  @impl true
  def update(%{action: :start, register: register}, socket) do
    case Banking.open_gl_reconciliation(socket.assigns.account.id, statement_opts(socket)) do
      {:ok, nil} ->
        end_date = Date.add(Date.beginning_of_month(Date.utc_today()), -1)
        closing = if register, do: register.closing_balance, else: Decimal.new(0)

        {:ok,
         assign(socket,
           reconciling: true,
           adjustment_preview: nil,
           reconcile_form: %{
             "statement_start_date" => Date.to_iso8601(Date.beginning_of_month(end_date)),
             "statement_end_date" => Date.to_iso8601(end_date),
             "statement_ending_balance" => format_balance_for_input(closing)
           }
         )}

      {:ok, statement} ->
        send(self(), {:reconciliation_started, statement})

        send(
          self(),
          {:put_flash, :info,
           "Resumed reconciliation ending #{format_date(statement.statement_end_date)}."}
        )

        {:ok, assign(socket, reconciling: false, adjustment_preview: nil)}

      {:error, _reason} ->
        send(self(), {:put_flash, :error, "Could not check for an open reconciliation."})
        {:ok, socket}
    end
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(
        Map.take(assigns, [
          :tenant,
          :actor,
          :user_token,
          :impersonation_token,
          :account,
          :register,
          :reconciliation,
          :progress
        ])
      )
      |> assign_new(:reconciling, fn -> false end)
      |> assign_new(:reconcile_form, &default_reconcile_form/0)
      |> assign_new(:adjustment_preview, fn -> nil end)

    {:ok, socket}
  end

  @impl true
  def handle_event("cancel_reconciliation", _params, socket) do
    {:noreply, assign(socket, :reconciling, false)}
  end

  @impl true
  def handle_event(
        "discard_reconciliation",
        _params,
        %{assigns: %{reconciliation: nil}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("discard_reconciliation", _params, socket) do
    with_fresh_actor(socket, &discard_reconciliation/1)
  end

  @impl true
  def handle_event("update_reconcile_form", params, socket) do
    {:noreply, update_reconcile_form(socket, params)}
  end

  @impl true
  def handle_event("begin_reconciliation", params, socket) do
    with_fresh_actor(socket, &begin_reconciliation(params, &1))
  end

  @impl true
  def handle_event("complete_reconciliation", _params, socket) do
    with_fresh_actor(socket, &complete_reconciliation/1)
  end

  @impl true
  def handle_event(
        "show_adjustment",
        _params,
        %{assigns: %{reconciliation: statement, progress: %{difference: difference}}} = socket
      ) do
    opts =
      Keyword.put(statement_opts(socket), :query,
        select: [:books_closed_through, :closing_date_enforcement]
      )

    with {:ok, _amount} <- BalanceAdjustment.cast_adjustment(statement, difference),
         {:ok, tenant} <- Platform.get_tenant(socket.assigns.tenant.id, opts) do
      period = adjustment_period(tenant, statement.statement_end_date, socket.assigns.actor)
      preview = %{statement: statement, difference: difference, period: period}
      {:noreply, assign(socket, :adjustment_preview, preview)}
    else
      {:error, reason} ->
        message =
          Data.register_error_message(
            reason,
            "Could not check the closing date for this adjustment."
          )

        send(self(), {:put_flash, :error, message})

        {:noreply, assign(socket, :adjustment_preview, nil)}
    end
  end

  def handle_event("show_adjustment", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("cancel_adjustment", _params, socket) do
    {:noreply, assign(socket, :adjustment_preview, nil)}
  end

  @impl true
  def handle_event(
        "confirm_adjustment",
        params,
        %{assigns: %{adjustment_preview: %{period: period} = preview}} = socket
      )
      when period in [:open, :password] do
    send(
      self(),
      {:create_adjustment_and_complete,
       %{
         reconciliation: preview.statement,
         difference: preview.difference,
         period_unlock_password: params["period_unlock_password"]
       }}
    )

    {:noreply, assign(socket, :adjustment_preview, nil)}
  end

  def handle_event("confirm_adjustment", _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <%= if @reconciling && is_nil(@reconciliation) do %>
        <.reconciliation_setup_modal form={@reconcile_form} currency={@tenant.functional_currency} myself={@myself} />
      <% end %>

      <%= if @reconciliation && @progress do %>
        <.reconciliation_status_bar
          reconciliation={@reconciliation}
          progress={@progress}
          myself={@myself}
        />
      <% end %>

      <.discard_button :if={@reconciliation && is_nil(@progress)} myself={@myself} />

      <%= if @adjustment_preview && @reconciliation && @progress do %>
        <.adjustment_confirmation_modal
          reconciliation={@adjustment_preview.statement}
          difference={@adjustment_preview.difference}
          account={@account}
          period={@adjustment_preview.period}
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
  attr(:currency, :string, required: true)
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
            <label for="reconciliation-ending-balance" class="label">
              <span class="label-text font-medium">Statement Ending Balance ({@currency})</span>
            </label>
            <input
              id="reconciliation-ending-balance"
              type="text"
              name="statement_ending_balance"
              value={@form["statement_ending_balance"]}
              class="input input-bordered w-full"
            />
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
  attr(:progress, :map, required: true)
  attr(:myself, :any, required: true)

  defp reconciliation_status_bar(assigns) do
    assigns =
      assign(
        assigns,
        :is_balanced,
        BalanceAdjustment.statement_balanced?(assigns.reconciliation, assigns.progress)
      )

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
                {format_currency(@progress.cleared_balance, @reconciliation.statement_currency)}
              </span>
            </div>
            <div>
              <span class="text-sm text-base-content/60">Difference:</span>
              <span class={[
                "ml-2 font-mono font-bold",
                @is_balanced && "text-success",
                not @is_balanced && "text-error"
              ]}>
                {format_currency(@progress.difference, @reconciliation.statement_currency)}
              </span>
            </div>
          </div>

          <div class="flex items-center gap-4">
            <span class="text-sm text-base-content/60">
              <span class="font-medium">{@progress.cleared_count}</span> of {@progress.total_count} journal {if @progress.total_count == 1, do: "entry", else: "entries"} cleared
            </span>
            <%= if @is_balanced do %>
              <span class="badge badge-success gap-1">
                <.icon name="hero-check-circle" class="size-4" /> Balanced
              </span>
            <% end %>
          </div>

          <div class="flex items-center gap-2">
            <.discard_button myself={@myself} />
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

  attr(:myself, :any, required: true)

  defp discard_button(assigns) do
    ~H"""
    <button type="button" phx-click="discard_reconciliation" phx-target={@myself} class="btn btn-sm btn-ghost"
      data-confirm="Discard this reconciliation draft and its cleared selections?">
      Discard draft
    </button>
    """
  end

  defp statement_opts(socket) do
    [tenant: socket.assigns.tenant.id, actor: socket.assigns.actor, authorize?: true]
  end

  attr(:reconciliation, :map, required: true)
  attr(:difference, :any, required: true)
  attr(:account, :map, required: true)
  attr(:period, :atom, required: true, values: [:open, :password, :hard_block, :admin_required])
  attr(:myself, :any, required: true)

  defp adjustment_confirmation_modal(assigns) do
    assigns =
      assigns
      |> assign(
        :is_debit,
        BalanceAdjustment.debit_adjustment?(assigns.account.type, assigns.difference)
      )
      |> assign(:abs_difference, Decimal.abs(assigns.difference))

    ~H"""
    <.modal
      title="Create Reconciliation Adjustment"
      subtitle="Review the journal entry for this statement."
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
        <%= if @period != :open do %>
          <div class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-sm text-warning">
            <div class="flex items-center gap-2 font-medium">
              <.icon name="hero-lock-closed" class="size-4" /> Closed period
            </div>
            <%= if @period == :password do %>
              <label for="reconciliation-closing-password" class="mt-3 block text-sm font-medium text-base-content/70">
                Closing-Date Password
              </label>
              <input
                id="reconciliation-closing-password"
                type="password"
                name="period_unlock_password"
                required
                autocomplete="off"
                class="mt-1 w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 text-base-content focus:ring-2 focus:ring-primary"
              />
            <% end %>
            <p :if={@period == :hard_block} class="mt-2 text-warning">Hard block mode rejects locked-period adjustments.</p>
            <p :if={@period == :admin_required} class="mt-2 text-warning">Only an administrator can post this adjustment in a closed period.</p>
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
          disabled={@period in [:hard_block, :admin_required]}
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

  defp discard_reconciliation(socket) do
    case Banking.discard_gl_reconciliation(socket.assigns.reconciliation, statement_opts(socket)) do
      :ok ->
        send(self(), {:reconciliation_discarded})
        {:noreply, assign(socket, reconciliation: nil, adjustment_preview: nil)}

      {:error, _reason} ->
        send(
          self(),
          {:put_flash, :error,
           "Could not discard the draft. Reload the register to check its current status."}
        )

        {:noreply, socket}
    end
  end

  defp begin_reconciliation(params, socket) do
    socket = update_reconcile_form(socket, params)
    tenant = socket.assigns.tenant
    account = socket.assigns.account
    form = socket.assigns.reconcile_form

    with {:ok, start_date} <- Date.from_iso8601(form["statement_start_date"]),
         {:ok, end_date} <- Date.from_iso8601(form["statement_end_date"]),
         {:ok, reconciliation} <-
           ReconciliationOpening.start_statement(
             tenant,
             account,
             socket.assigns.actor,
             start_date,
             end_date,
             unformat_balance(form["statement_ending_balance"])
           ) do
      send(self(), {:reconciliation_started, reconciliation})
      send(self(), {:put_flash, :info, "Reconciliation started"})

      {:noreply, assign(socket, :reconciling, false)}
    else
      {:error, reason} ->
        send(
          self(),
          {:put_flash, :error,
           Data.register_error_message(reason, "Could not start the reconciliation.")}
        )

        {:noreply, socket}
    end
  end

  defp complete_reconciliation(socket) do
    tenant = socket.assigns.tenant
    reconciliation = socket.assigns.reconciliation

    if BalanceAdjustment.statement_balanced?(reconciliation, socket.assigns.progress) do
      case BalanceAdjustment.complete_reconciliation(
             tenant,
             socket.assigns.account,
             reconciliation,
             :without_adjustment,
             actor: socket.assigns[:actor]
           ) do
        {:ok, {reason, current}} when reason in [:balance_changed, :selections_changed] ->
          send(self(), {:reconciliation_changed, reason, current})
          {:noreply, socket}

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
            {:put_flash, :error,
             Data.register_error_message(reason, "Could not complete the reconciliation.")}
          )

          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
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

  defp update_reconcile_form(socket, params) do
    form = socket.assigns.reconcile_form
    assign(socket, :reconcile_form, Map.merge(form, Map.take(params, Map.keys(form))))
  end

  defp unformat_balance(value) when is_binary(value) do
    number = value |> String.trim() |> String.replace(~r/\A([+-]?)\$\s*/, "\\1")

    if Regex.match?(~r/\A[+-]?[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?\z/, number),
      do: String.replace(number, ",", ""),
      else: number
  end

  defp unformat_balance(_), do: nil

  defp adjustment_period(tenant, date, actor) do
    cond do
      not PeriodLock.locked?(tenant, date) -> :open
      tenant.closing_date_enforcement == :hard_block -> :hard_block
      Actor.admin?(actor) -> :password
      true -> :admin_required
    end
  end
end

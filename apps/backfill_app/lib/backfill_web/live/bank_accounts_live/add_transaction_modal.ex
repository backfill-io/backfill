# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankAccountsLive.AddTransactionModal do
  @moduledoc """
  LiveComponent for adding a manual transaction to a bank account.

  ## Communication with parent

  Sends these messages to the parent LiveView:
  - `{:manual_transaction_created}` — parent should reload transactions
  - `{:put_flash, kind, msg}`
  """
  use BackfillWeb, :live_component

  alias BackfillWeb.BankAccountsLive.Data

  import BackfillWeb.CoreComponents, only: [icon: 1, styled_select: 1]
  import BackfillWeb.Components.Modal

  @impl true
  def update(%{action: :open} = assigns, socket) do
    {:ok,
     socket
     |> assign(:tenant, assigns[:tenant] || socket.assigns.tenant)
     |> assign(:account, assigns[:account] || socket.assigns.account)
     |> assign(:actor, assigns.actor)
     |> assign(:show, true)
     |> assign(:form, default_form())}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant, assigns.tenant)
      |> assign(:account, assigns[:account])
      |> assign(:actor, assigns.actor)

    socket =
      if socket.assigns[:initialized] do
        socket
      else
        socket
        |> assign(:show, false)
        |> assign(:form, default_form())
        |> assign(:initialized, true)
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("close_add_transaction", _params, socket) do
    {:noreply, assign(socket, :show, false)}
  end

  @impl true
  def handle_event("update_add_transaction_form", params, socket) do
    form = socket.assigns.form

    updated_form =
      form
      |> Map.put("date", params["date"] || form["date"])
      |> Map.put("description", params["description"] || form["description"])
      |> Map.put("amount", params["amount"] || form["amount"])
      |> Map.put("transaction_type", params["transaction_type"] || form["transaction_type"])

    {:noreply, assign(socket, :form, updated_form)}
  end

  @impl true
  def handle_event("add_manual_transaction", _params, socket) do
    tenant = socket.assigns.tenant
    account = socket.assigns.account
    form = socket.assigns.form

    if is_nil(account) do
      send(self(), {:put_flash, :error, "No account selected"})
      {:noreply, socket}
    else
      case Data.create_manual_transaction(tenant, account, form, socket.assigns.actor) do
        {:ok, _transaction} ->
          send(self(), {:manual_transaction_created})
          send(self(), {:put_flash, :info, "Transaction added successfully"})

          {:noreply,
           socket
           |> assign(:show, false)
           |> assign(:form, default_form())}

        {:error, reason} ->
          send(self(), {:put_flash, :error, "Failed to add transaction: #{format_error(reason)}"})
          {:noreply, socket}
      end
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <%= if @show do %>
        <.modal
          title="Add Transaction"
          subtitle="Manually add a transaction to this account"
          on_close="close_add_transaction"
          id="add-transaction-modal"
          size="md"
          phx_target={@myself}
        >
          <form
            id="add-transaction-form"
            phx-change="update_add_transaction_form"
            phx-submit="add_manual_transaction"
            phx-target={@myself}
          >
            <div class="space-y-4">
              <div>
                <label class="label">
                  <span class="label-text font-medium">Date</span>
                </label>
                <input
                  type="date"
                  name="date"
                  value={@form["date"]}
                  class="input input-bordered w-full"
                  required
                />
              </div>

              <div>
                <label class="label">
                  <span class="label-text font-medium">Type</span>
                </label>
                <.styled_select
                  name="transaction_type"
                  value={@form["transaction_type"]}
                  options={[
                    {"Expense / Withdrawal", "expense"},
                    {"Deposit / Credit", "deposit"},
                    {"Transfer Out", "transfer_out"},
                    {"Transfer In", "transfer_in"},
                    {"Bank Fee", "bank_fee"},
                    {"Refund", "refund"}
                  ]}
                />
              </div>

              <div>
                <label class="label">
                  <span class="label-text font-medium">Description / Merchant</span>
                </label>
                <input
                  type="text"
                  name="description"
                  value={@form["description"]}
                  placeholder="e.g., Office Supplies, Client Payment"
                  class="input input-bordered w-full"
                  required
                />
              </div>

              <div>
                <label class="label">
                  <span class="label-text font-medium">Amount</span>
                </label>
                <div class="relative">
                  <span class="absolute left-3 top-1/2 -translate-y-1/2 text-base-content/50">$</span>
                  <input
                    type="text"
                    name="amount"
                    value={@form["amount"]}
                    placeholder="0.00"
                    class="input input-bordered w-full pl-7"
                    required
                  />
                </div>
                <p class="text-xs text-base-content/50 mt-1">
                  Enter a positive amount. Sign will be determined by transaction type.
                </p>
              </div>
            </div>
          </form>

          <:footer>
            <button
              type="button"
              phx-click="close_add_transaction"
              phx-target={@myself}
              class="btn btn-ghost"
            >
              Cancel
            </button>
            <button type="submit" form="add-transaction-form" class="btn btn-primary">
              <.icon name="hero-plus" class="size-4 mr-1" /> Add Transaction
            </button>
          </:footer>
        </.modal>
      <% end %>
    </div>
    """
  end

  defp default_form do
    %{
      "date" => Date.to_iso8601(Date.utc_today()),
      "description" => "",
      "amount" => "",
      "transaction_type" => "expense"
    }
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end

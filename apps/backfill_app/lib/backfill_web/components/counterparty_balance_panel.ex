# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.CounterpartyBalancePanel do
  @moduledoc "Displays AR or AP balances separately for each transaction currency."
  use Phoenix.Component

  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  attr(:id, :string, required: true)
  attr(:title, :string, required: true)
  attr(:balance, :map, required: true)
  attr(:default_currency, :string, required: true)
  attr(:open_count, :integer, required: true)
  attr(:open_label, :string, required: true)

  def balance_panel(assigns) do
    currencies =
      case Map.to_list(assigns.balance.totals_by_currency) do
        [] -> [{assigns.default_currency, assigns.balance}]
        currencies -> Enum.sort_by(currencies, &elem(&1, 0))
      end

    assigns = assign(assigns, :currencies, currencies)

    ~H"""
    <div id={@id} class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">{@title}</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div :for={{currency, amounts} <- @currencies} id={"#{@id}-#{currency}"} class="space-y-3">
          <h4 class="font-medium">{currency}</h4>
          <div class="flex justify-between">
            <span class="text-base-content/60">Outstanding</span>
            <span data-balance="outstanding" class="font-medium">{format_currency(amounts.balance_due, currency)}</span>
          </div>
          <div class="flex justify-between">
            <span class="text-base-content/60">Unapplied Credits</span>
            <span data-balance="credits" class="font-medium">{format_currency(amounts.unapplied_credits, currency)}</span>
          </div>
          <div :if={Map.has_key?(amounts, :unapplied_payments)} class="flex justify-between">
            <span class="text-base-content/60">Unapplied Payments</span>
            <span data-balance="payments" class="font-medium">{format_currency(amounts.unapplied_payments, currency)}</span>
          </div>
          <div class="border-t border-neutral pt-2 flex justify-between font-medium">
            <span class="text-base-content/60">Net Balance</span>
            <span data-balance="net" class={net_class(amounts.net_balance)}>
              {format_currency(amounts.net_balance, currency)}
            </span>
          </div>
          <p :if={is_nil(amounts.net_balance)} class="text-warning">
            Review incomplete payment allocations to determine the net balance.
          </p>
        </div>
        <div class="flex justify-between text-base-content/60">
          <span>{@open_label}</span>
          <span>{@open_count}</span>
        </div>
      </div>
    </div>
    """
  end

  defp net_class(nil), do: "text-base-content/60"

  defp net_class(balance),
    do: if(Decimal.positive?(balance), do: "text-warning", else: "text-success")
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.Activity.Obligations do
  @moduledoc "Invoice and vendor bill settlements, including restored balances."

  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]
  alias BackfillWeb.Helpers.DocumentReference

  @sources %{
    "finance.payment" => "payment",
    "finance.bill_payment" => "bill payment",
    "finance.credit_memo" => "credit memo",
    "finance.vendor_credit" => "vendor credit"
  }

  def present(item, fact) do
    before = format_currency(fact.from, fact.currency)
    after_change = format_currency(fact.to, fact.currency)
    amount = format_currency(Decimal.abs(fact.delta), fact.currency)
    source = String.trim("#{@sources[fact.source]} #{DocumentReference.visible(fact.number)}")

    Map.merge(item, %{
      current_label: "Current version",
      amount_label: "#{after_change} due",
      summary_lines: [summary(fact, source, amount)],
      extra_fields: [%{label: "Balance due", old_text: before, new_text: after_change}]
    })
  end

  defp summary(%{operation: :void}, source, amount), do: "Voided #{source} · #{amount} restored"

  defp summary(%{operation: :tombstone}, source, amount),
    do: "Deleted #{source} · #{amount} restored"

  defp summary(fact, source, amount) do
    if Decimal.negative?(fact.delta),
      do: "Removed #{amount} applied by #{source}",
      else: "Applied #{amount} from #{source}"
  end
end

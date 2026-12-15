# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.Activity.Payments do
  @moduledoc "Customer and bill payment activity."

  alias BackfillWeb.Helpers.Activity.Applications
  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  def present(item, payment) do
    fields = amount_change(payment)
    summary = summary(payment, fields)

    Map.merge(item, %{
      version_label: Applications.version_label(payment),
      current_label: "Current version",
      amount_label: Applications.balance(payment, "unapplied"),
      summary_lines: summary ++ Applications.lines(payment),
      extra_fields: fields ++ Applications.fields(payment, "Payment")
    })
  end

  defp summary(_payment, [field]),
    do: ["Payment amount changed from #{field.old_text} to #{field.new_text}"]

  defp summary(%{operation: op} = payment, []) when op in [:create, :void, :tombstone],
    do: ["Payment of #{format_currency(payment.amount, payment.currency)}"]

  defp summary(_payment, []), do: []

  defp amount_change(%{previous_amount: nil}), do: []

  defp amount_change(payment) do
    [
      %{
        label: "Payment amount",
        old_text: format_currency(payment.previous_amount, payment.currency),
        new_text: format_currency(payment.amount, payment.currency)
      }
    ]
  end
end

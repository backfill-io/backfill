# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.Activity.Credits do
  @moduledoc "Credit memo and vendor credit activity."

  alias BackfillWeb.Helpers.Activity.Applications
  alias BackfillWeb.Helpers.Formatting

  # A transfer between documents can leave the credit version unchanged.
  def present(%{type: :event} = item, credit) do
    Map.merge(item, %{
      timestamp_label: Formatting.format_datetime(item.timestamp),
      summary: "Credit reallocated",
      amount_label: Applications.balance(credit, "left"),
      summary_lines: Applications.lines(credit)
    })
  end

  def present(%{data: version} = item, credit) do
    amount = Formatting.format_currency(version.total_amount, version.currency)

    summary =
      cond do
        credit.issued? -> ["Issued #{amount} credit"]
        credit.operation in [:void, :tombstone] -> ["Credit of #{amount}"]
        true -> []
      end

    Map.merge(item, %{
      version_label: Applications.version_label(credit),
      current_label: "Current version",
      amount_label: Applications.balance(credit, "left"),
      summary_lines: summary ++ Applications.lines(credit),
      extra_fields: Applications.fields(credit, "Credit")
    })
  end
end

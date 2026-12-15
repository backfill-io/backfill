# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.Activity.Applications do
  @moduledoc "Shared application summaries and comparison rows for credits and payments."

  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  def lines(fact) do
    for change <- fact.changes do
      amount = format_currency(Decimal.abs(change.delta), fact.currency)

      if Decimal.negative?(change.delta),
        do: "Removed #{amount} from #{change.number}",
        else: "Applied #{amount} to #{change.number}"
    end
  end

  def fields(fact, label) do
    for change <- fact.changes do
      %{
        label: "#{label} on #{change.number}",
        old_text: format_currency(change.from, fact.currency),
        new_text: format_currency(change.to, fact.currency)
      }
    end
  end

  # Both operations can produce a tombstone version. Show the actual action.
  def version_label(%{operation: :void}), do: "Voided"
  def version_label(%{operation: :tombstone}), do: "Deleted"
  def version_label(_fact), do: nil

  def balance(%{operation: op}, _suffix) when op in [:void, :tombstone], do: ""
  def balance(%{remaining: nil}, _suffix), do: nil
  def balance(fact, suffix), do: "#{format_currency(fact.remaining, fact.currency)} #{suffix}"
end

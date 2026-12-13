# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.StatementRows do
  @moduledoc false

  alias Backfill.PDF.Helpers

  def render(rows, currency, padding) do
    Enum.map_join(rows, "", &render_node(&1, &1.account_name, currency, padding))
  end

  defp render_node(row, name, currency, padding) do
    amount = Map.get(row, :amount, Map.get(row, :balance, Decimal.new(0)))

    case Map.get(row, :children, []) do
      [] ->
        account_row(name, amount, padding, currency)

      children ->
        # Keep space for account names even for deeply nested charts.
        child_padding = min(padding + 18, 144)

        own_row =
          if Decimal.eq?(amount, 0),
            do: "",
            else: account_row(name, amount, child_padding, currency)

        child_rows =
          Enum.map_join(children, "", fn child ->
            child_name = Map.get(child, :display_name) || child.account_name
            render_node(child, child_name, currency, child_padding)
          end)

        account_row(name, nil, padding, currency) <>
          own_row <>
          child_rows <>
          subtotal_row(name, row.children_total, padding, currency)
    end
  end

  defp subtotal_row(name, total, padding, currency) do
    """
    #grid(
      columns: (1fr, 120pt),
      inset: (x: 5pt, y: 6pt),
      [#h(#{padding}pt) #text(weight: 600, size: 8pt)[Total for #{Helpers.escape(name)}]],
      [#align(right)[#text(weight: "bold", font: ("IBM Plex Mono", "Courier New"), size: 9pt)[#{Helpers.format_amount(total, currency)}]]],
    )
    #line(length: 100%, stroke: 0.5pt + rgb("#e5e7eb"))
    """
  end

  defp account_row(name, amount, padding, currency) do
    amount_str = if amount, do: Helpers.format_amount(amount, currency), else: ""

    """
    #grid(
      columns: (1fr, 120pt),
      inset: (x: 5pt, y: 6pt),
      [#h(#{padding}pt) #{Helpers.escape(name)}],
      [#align(right)[#text(size: 9pt, font: ("IBM Plex Mono", "Courier New"))[#{amount_str}]]],
    )
    #line(length: 100%, stroke: 0.5pt + rgb("#e5e7eb"))
    """
  end
end

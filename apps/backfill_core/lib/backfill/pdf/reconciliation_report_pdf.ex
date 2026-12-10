# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.ReconciliationReportPDF do
  @moduledoc """
  Generates PDF documents for Reconciliation Reports using Typst.
  """

  alias Backfill.PDF.Helpers

  @template_dir Path.join(
                  :code.priv_dir(:backfill_core) |> to_string(),
                  "pdf/templates"
                )
  @external_resource Path.join(@template_dir, "reconciliation_report.typ")
  @template EEx.compile_string(File.read!(Path.join(@template_dir, "reconciliation_report.typ")))

  @spec generate(map(), keyword()) :: {:ok, binary()} | {:error, term()}
  def generate(report_data, opts \\ []) do
    company_name = Keyword.get(opts, :company_name, "")
    assigns = build_assigns(report_data, company_name)
    {markup, _} = Code.eval_quoted(@template, assigns: assigns)
    Helpers.render_to_pdf(markup)
  end

  defp build_assigns(data, company_name) do
    currency = data.statement_currency
    missing_count = Map.get(data, :missing_count, 0)

    balanced? =
      Map.get_lazy(data, :balanced?, fn -> data.difference && Decimal.eq?(data.difference, 0) end)

    %{
      title: if(data[:draft?], do: "Draft Reconciliation Report", else: "Reconciliation Report"),
      company_name_markup: company_name_markup(company_name),
      account_name: escape(data.account_name),
      date_range:
        "#{Helpers.format_date(data.statement_start_date)} to #{Helpers.format_date(data.statement_end_date)}",
      status_badge: render_status(balanced?),
      statement_balance: Helpers.format_amount(data.statement_balance, currency),
      cleared_section:
        render_transaction_section(
          if(data[:gl?], do: "Cleared Journal Lines", else: "Cleared Transactions"),
          data.cleared_transactions,
          data.cleared_total,
          currency,
          missing_count
        ),
      outstanding_section:
        render_transaction_section(
          if(data[:gl?], do: "Outstanding Journal Lines", else: "Outstanding Items"),
          data.outstanding_transactions,
          nil,
          currency
        ),
      summary_rows:
        Enum.map_join(summary(data), "\n", fn {label, amount, row_currency} ->
          "[#{escape(label)}], [#align(right)[#text(font: (\"IBM Plex Mono\", \"Courier New\"))[#{Helpers.format_amount(amount, row_currency)}]]],"
        end),
      feed_note:
        if(is_nil(data.outstanding_transactions) and data.cleared_transactions != [],
          do:
            "Cleared items show the current details of the bank transactions saved with this reconciliation.",
          else: ""
        ),
      difference: Helpers.format_amount(data.difference, currency),
      difference_color:
        if(balanced?,
          do: ~s'rgb("#166534")',
          else: ~s'rgb("#dc2626")'
        ),
      metadata_section: render_metadata(data),
      generated_at: Helpers.format_datetime(DateTime.utc_now())
    }
  end

  defp summary(%{summary: rows, statement_currency: currency}) do
    Enum.map(rows, fn
      {label, amount} -> {label, amount, currency}
      {_, _, _} = row -> row
    end)
  end

  defp summary(data) do
    [
      {"Opening Balance", data.opening_balance, data.statement_currency},
      {"+ Cleared Items", data.cleared_total, data.statement_currency},
      {"= Cleared Balance", data.cleared_balance, data.statement_currency},
      {"Statement Balance", data.statement_balance, data.statement_currency}
    ]
  end

  defp company_name_markup(""), do: ""

  defp company_name_markup(name) do
    "#text(size: 11pt, weight: \"medium\", fill: rgb(\"#6b7280\"))[#{escape(name)}]\n"
  end

  defp render_status(nil), do: "Difference unavailable"

  defp render_status(true),
    do:
      ~s'#box(fill: rgb("#dcfce7"), inset: (x: 10pt, y: 6pt), radius: 5pt)[#text(weight: "medium", size: 10pt, fill: rgb("#166534"))[✓ Balanced]]'

  defp render_status(false),
    do:
      ~s'#box(fill: rgb("#fef3c7"), inset: (x: 10pt, y: 6pt), radius: 5pt)[#text(weight: "medium", size: 10pt, fill: rgb("#92400e"))[⚠ Unbalanced]]'

  defp render_transaction_section(title, transactions, total, currency, missing_count \\ 0)

  defp render_transaction_section(title, nil, _total, _currency, _missing_count) do
    """
    #block(inset: (x: 5pt), text(weight: "bold", size: 10pt)[#{escape(title)}])
    #text(size: 9pt)[Outstanding items were not recorded with this bank reconciliation.]
    """
  end

  defp render_transaction_section(title, transactions, total, currency, missing_count) do
    count = length(transactions) + missing_count

    note =
      if missing_count > 0,
        do: "Saved transactions with unavailable details: #{missing_count}",
        else: ""

    if Enum.empty?(transactions) do
      """
      #block(inset: (x: 5pt), text(weight: "bold", size: 10pt, fill: rgb("#374151"))[#{escape(title)} (#{count})])
      #v(5pt)
      #block(inset: (x: 5pt), text(size: 9pt, fill: rgb("#9ca3af"), style: "italic")[#{if note == "", do: "No items", else: note}])
      """
    else
      rows =
        transactions
        |> Enum.map_join("\n    ", fn txn ->
          amount = format_transaction_amount(txn, currency)
          memo = txn.line_memo || txn.entry_memo || "-"

          """
          table.cell(stroke: (bottom: 0.5pt + rgb("#f3f4f6")))[#{Helpers.format_date(txn.entry_date)}],
            table.cell(stroke: (bottom: 0.5pt + rgb("#f3f4f6")))[#{escape(memo)}],
            table.cell(stroke: (bottom: 0.5pt + rgb("#f3f4f6")), align: right)[#text(font: ("IBM Plex Mono", "Courier New"))[#{amount}]],
          """
        end)

      total_row =
        if total do
          """
          table.cell(stroke: (top: 1pt + rgb("#e5e7eb")), fill: rgb("#f9fafb"), colspan: 2)[#text(weight: "bold")[Total]],
            table.cell(stroke: (top: 1pt + rgb("#e5e7eb")), fill: rgb("#f9fafb"), align: right)[#text(weight: "bold", font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(total, currency)}]],
          """
        else
          ""
        end

      """
      #block(inset: (x: 5pt), text(weight: "bold", size: 10pt, fill: rgb("#374151"))[#{escape(title)} (#{count})])
      #{note}
      #v(5pt)
      #table(
        columns: (auto, 1fr, 120pt),
        stroke: none,
        inset: (x: 5pt, y: 6pt),
        table.header(
          table.cell(fill: rgb("#f9fafb"), stroke: (bottom: 1pt + rgb("#e5e7eb")))[
            #text(size: 7.5pt, weight: 400, fill: rgb("#6b7280"), tracking: 0.5pt)[DATE]
          ],
          table.cell(fill: rgb("#f9fafb"), stroke: (bottom: 1pt + rgb("#e5e7eb")))[
            #text(size: 7.5pt, weight: 400, fill: rgb("#6b7280"), tracking: 0.5pt)[MEMO]
          ],
          table.cell(fill: rgb("#f9fafb"), stroke: (bottom: 1pt + rgb("#e5e7eb")), align: right)[
            #text(size: 7.5pt, weight: 400, fill: rgb("#6b7280"), tracking: 0.5pt)[AMOUNT]
          ],
        ),
        #{rows}
        #{total_row}
      )
      """
    end
  end

  defp render_metadata(data) do
    parts = []

    parts =
      if data.adjustment_je_id do
        parts ++
          [
            "Adjustment Entry: #text(font: \"Courier New\")[#{escape(String.slice(data.adjustment_je_id, 0, 8))}]"
          ]
      else
        parts
      end

    parts =
      if data.completed_at do
        parts ++ ["Completed: #{Helpers.format_datetime(data.completed_at)}"]
      else
        parts
      end

    if parts == [] do
      ""
    else
      lines = Enum.join(parts, "\n  #linebreak()\n  ")

      """

      #v(12pt)
      #text(size: 9pt, fill: rgb("#6b7280"))[
        #{lines}
      ]
      """
    end
  end

  defp format_transaction_amount(%{currency: nil}, _currency), do: "Amount unavailable"

  defp format_transaction_amount(txn, currency) do
    Helpers.format_amount(transaction_net_amount(txn), Map.get(txn, :currency, currency))
  end

  defp transaction_net_amount(%{amount: amount}), do: amount

  defp transaction_net_amount(txn) do
    zero = Decimal.new(0)

    cond do
      txn.debit_amount && Decimal.gt?(txn.debit_amount, zero) ->
        txn.debit_amount

      txn.credit_amount && Decimal.gt?(txn.credit_amount, zero) ->
        Decimal.negate(txn.credit_amount)

      true ->
        zero
    end
  end

  defdelegate escape(text), to: Helpers
end

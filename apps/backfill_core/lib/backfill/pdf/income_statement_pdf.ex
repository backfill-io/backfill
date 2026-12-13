# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.IncomeStatementPDF do
  @moduledoc """
  Generates PDF documents for Profit & Loss reports using Typst.
  """

  alias Backfill.PDF.Helpers
  alias Backfill.PDF.StatementRows

  @template_dir Path.join(
                  :code.priv_dir(:backfill_core) |> to_string(),
                  "pdf/templates"
                )
  @external_resource Path.join(@template_dir, "income_statement.typ")
  @template EEx.compile_string(File.read!(Path.join(@template_dir, "income_statement.typ")))

  @spec generate(map(), keyword()) :: {:ok, binary()} | {:error, term()}
  def generate(report, opts \\ []) do
    company_name = Keyword.get(opts, :company_name, "")
    assigns = build_assigns(report, company_name)
    {markup, _} = Code.eval_quoted(@template, assigns: assigns)
    Helpers.render_to_pdf(markup)
  end

  defp build_assigns(report, company_name) do
    currency = report.functional_currency

    method_label =
      if report.accounting_method == :cash, do: "Cash Basis", else: "Accrual Basis"

    %{
      company_name_markup: company_name_markup(company_name),
      start_date: Helpers.format_date(report.start_date),
      end_date: Helpers.format_date(report.end_date),
      method_label: method_label,
      net_income_badge: render_net_income_badge(report.net_income, currency),
      income_section: render_section("Income", report.income.rows, report.income.total, currency),
      cogs_section: render_cogs_section(report, currency),
      gross_profit_row: render_subtotal_row("Gross Profit", report.gross_profit, currency),
      expenses_section:
        render_section("Expenses", report.expenses.rows, report.expenses.total, currency),
      net_operating_income_row:
        render_subtotal_row("Net Operating Income", report.net_operating_income, currency),
      other_sections: render_other_sections(report, currency),
      net_income: Helpers.format_amount(report.net_income, currency),
      generated_at: Helpers.format_datetime(DateTime.utc_now())
    }
  end

  defp company_name_markup(""), do: ""

  defp company_name_markup(name) do
    "#text(size: 11pt, weight: \"medium\", fill: rgb(\"#6b7280\"))[#{escape(name)}]\n"
  end

  defp render_net_income_badge(net_income, currency) do
    if Decimal.negative?(net_income) do
      """
      #box(fill: rgb("#fef2f2"), inset: (x: 16pt, y: 15pt), radius: 6pt, stroke: 1pt + rgb("#fecaca"))[
          #align(center)[
            #text(size: 8pt, weight: "medium", fill: rgb("#dc2626"), tracking: 0.5pt)[NET LOSS]
            #linebreak()
            #block(above: 10pt, text(size: 15pt, weight: "bold", fill: rgb("#dc2626"), font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(Decimal.abs(net_income), currency)}])
          ]
        ]\
      """
    else
      """
      #box(fill: rgb("#dcfce7"), inset: (x: 16pt, y: 15pt), radius: 6pt, stroke: 1pt + rgb("#bbf7d0"))[
          #align(center)[
            #text(size: 8pt, weight: "medium", fill: rgb("#166534"), tracking: 0.5pt)[NET INCOME]
            #linebreak()
            #block(above: 10pt, text(size: 15pt, weight: "bold", fill: rgb("#166534"), font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(net_income, currency)}])
          ]
        ]\
      """
    end
  end

  defp render_section(title, rows, total, currency) do
    """
    #v(10pt)
    #block(inset: (x: 5pt), text(weight: "bold", size: 9pt, fill: rgb("#111827"))[#{escape(title)}])
    #v(5pt)
    #{StatementRows.render(rows, currency, 18)}
    #v(5pt)
    #box(width: 100%, inset: (x: 5pt, top: 5pt))[
      #grid(
        columns: (1fr, 120pt),
        [#text(weight: "bold", size: 9pt, fill: rgb("#374151"))[Total #{escape(title)}]],
        [#align(right)[#text(weight: "bold", size: 9pt, fill: rgb("#374151"), font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(total, currency)}]]],
      )
    ]\
    """
  end

  defp render_cogs_section(report, currency) do
    if Enum.empty?(report.cogs.rows) do
      ""
    else
      render_section("Cost of Goods Sold", report.cogs.rows, report.cogs.total, currency)
    end
  end

  defp render_other_sections(report, currency) do
    other_income =
      if Enum.empty?(report.other_income.rows),
        do: "",
        else:
          render_section(
            "Other Income",
            report.other_income.rows,
            report.other_income.total,
            currency
          )

    other_expenses =
      if Enum.empty?(report.other_expenses.rows),
        do: "",
        else:
          render_section(
            "Other Expenses",
            report.other_expenses.rows,
            report.other_expenses.total,
            currency
          )

    net_other =
      if Enum.empty?(report.other_income.rows) and Enum.empty?(report.other_expenses.rows),
        do: "",
        else: render_subtotal_row("Net Other Income", report.net_other_income, currency)

    other_income <> other_expenses <> net_other
  end

  defp render_subtotal_row(label, amount, currency) do
    """
    #box(fill: rgb("#f9fafb"), width: 100%, inset: (x: 5pt, y: 10pt), stroke: (top: 0.5pt + rgb("#d1d5db"), bottom: 0.5pt + rgb("#d1d5db")))[
      #grid(
        columns: (1fr, 120pt),
        [#text(weight: "bold", size: 9pt)[#{escape(label)}]],
        [#align(right)[#text(weight: "bold", size: 9pt, font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(amount, currency)}]]],
      )
    ]\
    """
  end

  defdelegate escape(text), to: Helpers
end

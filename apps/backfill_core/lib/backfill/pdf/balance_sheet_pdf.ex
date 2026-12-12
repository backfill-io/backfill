# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.BalanceSheetPDF do
  @moduledoc """
  Generates PDF documents for Balance Sheet reports using Typst.
  """

  alias Backfill.Ledger.Reports.BalanceSheet
  alias Backfill.PDF.Helpers

  @section_labels %{
    bank: "Bank",
    accounts_receivable: "Accounts Receivable",
    other_current_asset: "Other Current Assets",
    fixed_asset: "Fixed Assets",
    other_asset: "Other Assets",
    accounts_payable: "Accounts Payable",
    credit_card: "Credit Card",
    other_current_liability: "Other Current Liabilities",
    long_term_liability: "Long-Term Liabilities",
    owner_equity: "Owner's Equity",
    retained_earnings: "Retained Earnings",
    opening_balance: "Opening Balance",
    net_income: "Net Income"
  }

  @template_dir Path.join(
                  :code.priv_dir(:backfill_core) |> to_string(),
                  "pdf/templates"
                )
  @external_resource Path.join(@template_dir, "balance_sheet.typ")
  @template EEx.compile_string(File.read!(Path.join(@template_dir, "balance_sheet.typ")))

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
      as_of_date: Helpers.format_date(report.as_of_date),
      method_label: method_label,
      balance_status: render_balance_status(report.balanced?),
      assets_section:
        render_major_section("Assets", report.asset_sections, report.total_assets, currency),
      liabilities_section:
        render_major_section(
          "Liabilities",
          report.liability_sections,
          report.total_liabilities,
          currency
        ),
      equity_section: render_equity_section(report, currency),
      total_liabilities_equity:
        Helpers.format_amount(
          Decimal.add(report.total_liabilities, report.total_equity),
          currency
        ),
      generated_at: Helpers.format_datetime(DateTime.utc_now())
    }
  end

  defp company_name_markup(""), do: ""

  defp company_name_markup(name) do
    "#text(size: 11pt, weight: \"medium\", fill: rgb(\"#6b7280\"))[#{escape(name)}]\n"
  end

  defp render_balance_status(true) do
    ~s'#box(fill: rgb("#dcfce7"), inset: (x: 10pt, y: 6pt), radius: 5pt)[#text(weight: "medium", size: 10pt, fill: rgb("#166534"))[✓ Balanced]]'
  end

  defp render_balance_status(false) do
    ~s'#box(fill: rgb("#fef3c7"), inset: (x: 10pt, y: 6pt), radius: 5pt)[#text(weight: "medium", size: 10pt, fill: rgb("#92400e"))[⚠ Unbalanced]]'
  end

  defp render_equity_section(report, currency) do
    earnings = Enum.group_by(BalanceSheet.earnings_rows(report), & &1.section)
    sections = Map.delete(report.equity_sections, :net_income)

    net_income_row =
      Enum.map_join(Map.get(earnings, :net_income, []), "", fn row ->
        """
        #grid(
          columns: (1fr, 120pt),
          inset: (x: 5pt, y: 6pt),
          [#text(weight: "bold")[#{escape(row.account_name)}]],
          [#align(right)[#text(font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(row.balance, currency)}]]],
        )
        """
      end)

    sub_sections =
      sections
      |> Enum.filter(fn {_key, section} ->
        not Enum.empty?(section.rows) or
          not Decimal.eq?(section.total, Decimal.new(0))
      end)
      |> Enum.sort_by(fn {key, _} -> key end)
      |> Enum.map_join("", fn {key, section} ->
        label = Map.get(@section_labels, key, Atom.to_string(key))
        rows = section.rows ++ Map.get(earnings, key, [])
        render_sub_section(label, rows, section.total, currency)
      end)

    """
    // Equity
    #v(10pt)
    #block(inset: (x: 5pt), text(weight: "bold", size: 11pt, fill: rgb("#111827"), tracking: 0.3pt)[EQUITY])
    #v(5pt)
    #{net_income_row}
    #{sub_sections}
    #box(fill: rgb("#f3f4f6"), width: 100%, inset: (x: 5pt, y: 8pt), stroke: (top: 1.5pt + rgb("#9ca3af"), bottom: 1.5pt + rgb("#9ca3af")))[
      #grid(
        columns: (1fr, 120pt),
        [#text(weight: "bold", size: 9pt)[Total Equity]],
        [#align(right)[#text(weight: "bold", size: 9pt, font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(report.total_equity, currency)}]]],
      )
    ]
    """
  end

  defp render_major_section(title, sections, total, currency) do
    sub_sections =
      sections
      |> Enum.filter(fn {_key, section} ->
        not Enum.empty?(section.rows) or
          not Decimal.eq?(section.total, Decimal.new(0))
      end)
      |> Enum.sort_by(fn {key, _} -> key end)
      |> Enum.map_join("", fn {key, section} ->
        label = Map.get(@section_labels, key, Atom.to_string(key))
        render_sub_section(label, section.rows, section.total, currency)
      end)

    """
    #v(10pt)
    #block(inset: (x: 5pt), text(weight: "bold", size: 10pt, fill: rgb("#111827"), tracking: 0.3pt)[#{escape(String.upcase(title))}])
    #v(5pt)
    #{sub_sections}
    #box(fill: rgb("#f3f4f6"), width: 100%, inset: (x: 5pt, y: 8pt), stroke: (top: 1.5pt + rgb("#9ca3af"), bottom: 1.5pt + rgb("#9ca3af")))[
      #grid(
        columns: (1fr, 120pt),
        [#text(weight: "bold", size: 9pt)[Total #{escape(title)}]],
        [#align(right)[#text(weight: "bold", size: 10pt, font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(total, currency)}]]],
      )
    ]
    """
  end

  defp render_sub_section(title, rows, total, currency) do
    """
    #v(8pt)
    #block(inset: (x: 5pt), text(weight: "bold", size: 9pt, fill: rgb("#374151"))[#{escape(title)}])
    #v(5pt)
    #{render_hierarchical_rows(rows, currency)}
    #grid(
      columns: (1fr, 120pt),
      inset: (x: 5pt, y: 5pt),
      [#text(weight: "bold", size: 9pt, fill: rgb("#374151"))[Total #{escape(title)}]],
      [#align(right)[#text(weight: "bold", size: 9pt, fill: rgb("#374151"), font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(total, currency)}]]],
    )
    #line(length: 100%, stroke: 0.5pt + rgb("#e5e7eb"))
    """
  end

  defp render_hierarchical_rows(rows, currency) do
    Enum.map_join(rows, "", fn row ->
      children = Map.get(row, :children, [])

      if children != [] do
        parent_row = render_account_row(row.account_name, nil, 1, currency)

        own_amount = Map.get(row, :balance, Decimal.new(0))

        own_row =
          if not Decimal.eq?(own_amount, Decimal.new(0)) do
            name = Map.get(row, :display_name, row.account_name)
            render_account_row(name, own_amount, 2, currency)
          else
            ""
          end

        child_rows =
          Enum.map_join(children, "", fn child ->
            name = Map.get(child, :display_name, child.account_name)
            balance = Map.get(child, :balance, Decimal.new(0))
            render_account_row(name, balance, 2, currency)
          end)

        children_total = Map.get(row, :children_total, Decimal.new(0))

        subtotal_row = """
        #grid(
          columns: (1fr, 120pt),
          inset: (x: 5pt, y: 6pt),
          [#h(24pt) #text(weight: 600, size: 8pt)[Total for #{escape(row.account_name || "")}]],
          [#align(right)[#text(weight: "bold", font: ("IBM Plex Mono", "Courier New"), size: 9pt)[#{Helpers.format_amount(children_total, currency)}]]],
        )
        #line(length: 100%, stroke: 0.5pt + rgb("#e5e7eb"))
        """

        parent_row <> own_row <> child_rows <> subtotal_row
      else
        balance = Map.get(row, :balance, Decimal.new(0))
        render_account_row(row.account_name, balance, 1, currency)
      end
    end)
  end

  defp render_account_row(name, amount, indent, currency) do
    padding = if indent == 1, do: "24pt", else: "42pt"

    amount_str = if amount, do: Helpers.format_amount(amount, currency), else: ""

    """
    #grid(
      columns: (1fr, 120pt),
      inset: (x: 5pt, y: 6pt),
      [#h(#{padding}) #{escape(name || "")}],
      [#align(right)[#text(size: 9pt, font: ("IBM Plex Mono", "Courier New"))[#{amount_str}]]],
    )
    #line(length: 100%, stroke: 0.5pt + rgb("#e5e7eb"))
    """
  end

  defdelegate escape(text), to: Helpers
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.Form1099PDF do
  @moduledoc """
  Generates PDF summaries for Form 1099 reports using Typst.
  """

  alias Backfill.Ledger.Reports.Form1099
  alias Backfill.PDF.Helpers

  @template_dir Path.join(
                  :code.priv_dir(:backfill_core) |> to_string(),
                  "pdf/templates"
                )
  @external_resource Path.join(@template_dir, "form_1099.typ")
  @template EEx.compile_string(File.read!(Path.join(@template_dir, "form_1099.typ")))

  @spec generate(map(), keyword()) :: {:ok, binary()} | {:error, term()}
  def generate(report, opts \\ []) do
    company_name = Keyword.get(opts, :company_name, "")
    assigns = build_assigns(report, company_name)
    {markup, _} = Code.eval_quoted(@template, assigns: assigns)
    Helpers.render_to_pdf(markup)
  end

  defp build_assigns(report, company_name) do
    currency = report.reporting_currency

    %{
      company_name_markup: company_name_markup(company_name),
      year: escape(to_string(report.year)),
      threshold_summary: threshold_summary(report, currency),
      threshold_warning: escape(Map.get(report, :threshold_warning)),
      grand_total: Helpers.format_amount(report.totals.grand, currency),
      nec_total: Helpers.format_amount(report.totals.nec, currency),
      misc_total: Helpers.format_amount(report.totals.misc, currency),
      filable_vendor_count: escape(to_string(report.totals.filable_vendor_count)),
      below_threshold_count: escape(to_string(report.totals.below_threshold_count)),
      exception_count: escape(to_string(report.totals.exception_count)),
      rows_section: render_rows(report.rows, currency),
      exceptions_section: render_exceptions(report.exceptions, currency),
      generated_at: Helpers.format_datetime(DateTime.utc_now())
    }
  end

  defp threshold_summary(%{threshold_summary: summary}, _) when is_binary(summary),
    do: escape(summary)

  defp threshold_summary(report, currency), do: Helpers.format_amount(report.threshold, currency)

  defp company_name_markup(""), do: ""

  defp company_name_markup(name) do
    "#text(size: 11pt, weight: \"medium\", fill: rgb(\"#6b7280\"))[#{escape(name)}]\n"
  end

  defp render_rows([], _currency) do
    """
    #box(width: 100%, inset: (x: 8pt, y: 10pt), fill: rgb("#f9fafb"))[
      #text(fill: rgb("#6b7280"))[No 1099-eligible cash payments found.]
    ]
    """
  end

  defp render_rows(rows, currency) do
    Enum.map_join(rows, "", fn row ->
      """
      #block(breakable: false)[
        #grid(
          columns: (1.7fr, 70pt, 70pt, 70pt, 60pt, 70pt),
          inset: (x: 5pt, y: 6pt),
          [#{escape(row.vendor_name)}],
          [#align(right)[#text(font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(row.nec_total, currency)}]]],
          [#align(right)[#text(font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(row.misc_total, currency)}]]],
          [#align(right)[#text(font: ("IBM Plex Mono", "Courier New"), weight: "bold")[#{Helpers.format_amount(row.total, currency)}]]],
          [#text(size: 8pt)[#{reporting_status(row)}]],
          [#text(size: 8pt)[#{escape(tin_label(row))}]],
        )
        #{render_categories(Map.get(row, :category_totals, []), currency)}
        #line(length: 100%, stroke: 0.5pt + rgb("#e5e7eb"))
      ]
      """
    end)
  end

  defp render_categories(categories, currency) do
    Enum.map_join(categories, "", fn category ->
      """
      #pad(left: 12pt, bottom: 4pt)[
        #text(size: 8pt, fill: rgb("#4b5563"))[
          #{escape(category.label)} · Paid #{Helpers.format_amount(category.amount, currency)}
          · Threshold #{Helpers.format_amount(category.threshold, currency)}
          · #{reporting_status(category)}
        ]
      ]
      """
    end)
  end

  defp reporting_status(%{backup_withholding?: true}), do: "Backup withholding"
  defp reporting_status(%{meets_threshold?: true}), do: "Meets threshold"
  defp reporting_status(_), do: "Below threshold"

  defp tin_label(row) do
    case Form1099.masked_tin(row) do
      nil -> "Missing"
      tin when row.tax_id_source == :metadata -> tin <> " (last four only)"
      tin -> tin
    end
  end

  defp render_exceptions([], _currency) do
    """
    #box(width: 100%, inset: (x: 8pt, y: 10pt), fill: rgb("#f0fdf4"), stroke: 0.7pt + rgb("#bbf7d0"))[
      #text(fill: rgb("#166534"), weight: "medium")[No blocking 1099 exceptions.]
    ]
    """
  end

  defp render_exceptions(exceptions, currency) do
    Enum.map_join(exceptions, "", fn row ->
      reasons = row.exceptions |> Enum.map_join(", ", &exception_label/1)

      """
      #grid(
        columns: (1.5fr, 90pt, 1.6fr),
        inset: (x: 5pt, y: 6pt),
        [#{escape(row.vendor_name)}],
        [#align(right)[#text(font: ("IBM Plex Mono", "Courier New"))[#{Helpers.format_amount(row.total, currency)}]]],
        [#text(fill: rgb("#b45309"))[#{escape(reasons)}]],
      )
      #line(length: 100%, stroke: 0.5pt + rgb("#fde68a"))
      """
    end)
  end

  defp exception_label(:missing_tin), do: "Missing TIN"
  defp exception_label(:ambiguous_tin_type), do: "Ambiguous TIN type"
  defp exception_label(:missing_recipient_name), do: "Missing recipient name"
  defp exception_label(:missing_address), do: "Missing address"
  defp exception_label(:missing_w9), do: "Missing W-9"
  defp exception_label(reason), do: reason |> to_string() |> String.replace("_", " ")

  defdelegate escape(text), to: Helpers
end

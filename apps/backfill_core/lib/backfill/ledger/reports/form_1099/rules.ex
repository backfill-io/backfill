# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Form1099.Rules do
  @moduledoc """
  Federal 1099-NEC and 1099-MISC rules by payment year. Review the annual
  inflation adjustment in the IRS revenue procedure for each new year.

  * https://www.irs.gov/instructions/i1099mec
  * https://www.irs.gov/irb/2026-48_irb (Rev. Proc. 2026-35, section 3.52)
  """

  alias Backfill.Canonical.PaymentMethodType
  alias Backfill.Cldr.Number

  @general %{2025 => 600, 2026 => 2_000, 2027 => 2_100}
  @latest_year @general |> Map.keys() |> Enum.max()
  @categories [
    {"1099-NEC", "Nonemployee compensation", :general},
    {"1099-MISC-1", "Rents", :general},
    {"1099-MISC-2", "Royalties", :royalties},
    {"1099-MISC-3", "Other income", :general},
    {"1099-MISC-6", "Medical and health care payments", :general},
    {"1099-MISC-8", "Substitute payments", :royalties},
    {"1099-MISC-9", "Crop insurance proceeds", :general},
    {"1099-MISC-10", "Attorney gross proceeds", :attorney_proceeds}
  ]
  @by_code Map.new(@categories, fn {code, label, rule} -> {code, {label, rule}} end)

  def options do
    [{"Use vendor setting", ""}, {"Exclude from 1099", "excluded"}] ++
      Enum.map(@categories, fn {code, label, _} ->
        form = if code == "1099-NEC", do: "1099-NEC", else: "1099-MISC"
        {"#{form} · #{label}", code}
      end)
  end

  def thresholds(year, nil) do
    general = Map.fetch!(@general, year |> max(2025) |> min(@latest_year))

    %{
      general: Decimal.new(general),
      royalties: Decimal.new(10),
      attorney_proceeds: Decimal.new(600),
      warning:
        if(year > @latest_year,
          do:
            "Thresholds for #{year} are unverified. Showing #{@latest_year} amounts. Check IRS guidance before filing."
        )
    }
  end

  def thresholds(_year, override) do
    amount = if is_float(override), do: Decimal.from_float(override), else: Decimal.new(override)
    %{general: amount, royalties: amount, attorney_proceeds: amount, warning: nil}
  end

  def summary(thresholds) do
    "General #{usd(thresholds.general)} · Royalties and substitute payments #{usd(thresholds.royalties)} · Attorney gross proceeds #{usd(thresholds.attorney_proceeds)}"
  end

  defp usd(amount) do
    digits = if Decimal.integer?(amount), do: 0, else: 2
    "$" <> Number.to_string!(amount, fractional_digits: digits)
  end

  # The original boolean defaults to false, even for transactions with no
  # explicit choice. Only an explicit exclusion overrides an eligible vendor.
  def eligible?(row, vendor) do
    selected? = row.form_type != "excluded" and (row.eligible or vendor_eligible?(vendor))
    (backup_withholding?(row) or selected?) and not settled_by_network?(row)
  end

  defp vendor_eligible?(nil), do: false
  defp vendor_eligible?(vendor), do: truthy?(vendor.metadata["is_1099"])

  def backup_withholding?(row), do: truthy?(row.metadata["backup_withholding"])

  defp settled_by_network?(row) do
    truthy?(row.metadata["1099_k"]) or
      Enum.any?([row.payment_method_type, row.payment_method], fn method ->
        PaymentMethodType.normalize(method) == "credit_card" or
          token(method) in ["PAYMENT-CARD", "THIRD-PARTY-NETWORK", "1099-K"]
      end)
  end

  def truthy?(value), do: value in [true, "true", "yes", "y", "1", 1]

  def category(row) do
    code = category_code(token(row.form_type), row)
    {label, rule} = Map.fetch!(@by_code, code)
    form = if code == "1099-NEC", do: "1099-NEC", else: "1099-MISC"
    %{code: code, label: label, rule: rule, form: form}
  end

  # Existing inputs may only specify the form. Keep their NEC default and
  # recognize explicit MISC boxes before falling back to general MISC income.
  defp category_code(form, row) when form in ["MISC", "1099-MISC"],
    do: misc_box(token(row.metadata["form_1099_box"]))

  defp category_code("1099-MISC-" <> box, _row), do: misc_box(box)
  defp category_code("MISC-" <> box, _row), do: misc_box(box)
  defp category_code(_form, _row), do: "1099-NEC"

  defp misc_box("BOX-" <> number), do: misc_box(number)
  defp misc_box("ROYALTIES"), do: "1099-MISC-2"
  defp misc_box("ATTORNEY-GROSS-PROCEEDS"), do: "1099-MISC-10"

  defp misc_box(box) do
    code = "1099-MISC-" <> box
    if Map.has_key?(@by_code, code), do: code, else: "1099-MISC-3"
  end

  defp token(value) when is_binary(value) or is_integer(value) do
    value |> to_string() |> String.trim() |> String.upcase() |> String.replace(~r/[\s_]+/, "-")
  end

  defp token(_), do: ""
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceFormLive.Form.Lines do
  @moduledoc false

  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.DocumentFormTotals

  def initial_line_item(index) do
    index
    |> LineItemsEditor.initial_line_item()
    |> Map.put("id", Ash.UUID.generate())
  end

  def build_payload_lines(lines) do
    lines
    |> DocumentFormTotals.normalize_line_taxes(nil)
    |> Enum.map(&payload_line/1)
  end

  defp payload_line(line) do
    # Calculate amount from qty * rate if not directly provided
    amount = if line["amount"] in [nil, ""], do: line_amount_string(line), else: line["amount"]

    base = %{
      "line_key" => line["id"],
      "line_type" => "line_item",
      "description" => presence(line["description"]) || "Line item",
      "amount" => amount || "0",
      "item_id" => line["item_id"]
    }

    base =
      base
      |> put_present("quantity", line["quantity"])
      |> put_present("unit_amount", line["rate"])
      |> put_present("unit_price", line["rate"])
      |> put_present("line_ref", line["line_ref"])
      |> put_present("account_id", line["account_id"])
      |> put_present("account_code", line["account_code"])
      |> put_present("discount_amount", line["discount_amount"])
      |> put_present("tax_code", line["tax_code"])
      |> put_present("taxable_amount", line["taxable_amount"])
      |> put_present("tax_rate", line["tax_rate"])
      |> put_present("tax_amount", line["tax_amount"])
      |> put_present("tax_status", line["tax_status"])
      |> put_present("tax_exempt_reason", line["tax_exempt_reason"])

    base =
      case line["tax_details"] do
        [_ | _] = details when is_list(details) -> Map.put(base, "tax_details", details)
        _ -> base
      end

    case line["dimensions"] do
      dims when map_size(dims) > 0 -> Map.put(base, "dimensions", dims)
      _ -> base
    end
  end

  defp line_amount_string(line) do
    line
    |> line_amount_decimal()
    |> Decimal.to_string()
  end

  def parse_lines(lines_map), do: LineItemsEditor.parse_lines(lines_map)

  def validate_lines(nil, _target, old_lines), do: old_lines

  def validate_lines(lines_map, target, old_lines) do
    lines_map
    |> parse_lines()
    |> preserve_prefilled_fields(old_lines, target)
    |> sync_line_amounts(target)
    |> DocumentFormTotals.normalize_line_taxes(target)
    |> ensure_invoice_trailing_line()
  end

  defp ensure_invoice_trailing_line([]), do: [initial_line_item(0)]

  defp ensure_invoice_trailing_line(lines) do
    if LineItemsEditor.line_blank?(List.last(lines)),
      do: lines,
      else: lines ++ [initial_line_item(length(lines))]
  end

  # Guard against the item-selection race: when the combobox pushes
  # `line_item_selected` it prefills rate/description server-side, but the
  # form's `phx-change="validate"` can fire concurrently with stale (blank)
  # rate/description form params. If the form's item_id matches the old line's
  # item_id and the old line has non-blank rate/description while the form
  # params are blank, keep the prefilled values — unless the user is explicitly
  # editing that field (target == that field).
  def preserve_prefilled_fields(new_lines, old_lines, target) do
    new_lines
    |> Enum.with_index()
    |> Enum.map(fn {line, idx} ->
      preserve_prefilled_line(line, old_lines, target, idx)
    end)
  end

  defp preserve_prefilled_line(line, old_lines, target, idx) do
    case Enum.find(old_lines, &(&1["id"] == line["id"])) do
      nil ->
        # Auto-recovery legitimately submits line IDs from the previous socket,
        # while a forged form can submit any ID. Preserve the submitted content
        # in both cases, but never adopt an identity the current socket did not
        # issue or load.
        Map.put(line, "id", Ash.UUID.generate())

      old ->
        line =
          line
          |> Map.put("id", old["id"])
          |> preserve_retained_line_fields(old, target, idx)

        if (line["item_id"] || "") != "" and
             (old["item_id"] || "") == (line["item_id"] || "") do
          line
          |> maybe_preserve_field("rate", old, target, idx)
          |> maybe_preserve_field("description", old, target, idx)
        else
          line
        end
    end
  end

  defp preserve_retained_line_fields(line, old, target, idx) do
    Enum.reduce(
      ~w(sku discount_amount tax_code taxable_amount tax_rate tax_amount tax_status tax_exempt_reason tax_details),
      line,
      fn field, acc ->
        maybe_preserve_field(acc, field, old, target, idx)
      end
    )
    |> maybe_preserve_dimensions(old, target, idx)
  end

  defp maybe_preserve_field(line, field, old, target, idx) do
    targeted? = target == ["lines", to_string(idx), field]

    if not targeted? and blank?(line[field]) and not blank?(old[field]) do
      Map.put(line, field, old[field])
    else
      line
    end
  end

  defp maybe_preserve_dimensions(line, old, target, idx) do
    targeted? = target == ["lines", to_string(idx), "dimensions"]
    dims = line["dimensions"]
    old_dims = old["dimensions"]

    if not targeted? and dims in [nil, %{}] and is_map(old_dims) and old_dims != %{} do
      Map.put(line, "dimensions", old_dims)
    else
      line
    end
  end

  def sync_line_amounts(lines, target) do
    case normalize_line_target(target) do
      {:line_field, index, field}
      when field in ["quantity", "rate", "discount_amount", "amount"] ->
        Enum.with_index(lines, fn
          line, ^index when field == "amount" -> line
          line, ^index -> recalculate_line_amount(line)
          line, _index -> maybe_fill_line_amount(line)
        end)

      _other ->
        Enum.map(lines, &maybe_fill_line_amount/1)
    end
  end

  defp maybe_fill_line_amount(line) do
    if blank?(line["amount"]) do
      recalculate_line_amount(line)
    else
      line
    end
  end

  defp recalculate_line_amount(line) do
    rate = parse_decimal(line["rate"])

    if Decimal.eq?(rate, Decimal.new(0)) do
      line
    else
      quantity = parse_decimal(line["quantity"], Decimal.new(1))
      discount = parse_decimal(line["discount_amount"])

      amount =
        quantity
        |> Decimal.mult(rate)
        |> Decimal.sub(discount)
        |> max_decimal(Decimal.new(0))
        |> Decimal.to_string()

      Map.put(line, "amount", amount)
    end
  end

  defp normalize_line_target(["lines", index, field])
       when is_binary(index) and field in ["quantity", "rate", "amount", "discount_amount"] do
    case Integer.parse(index) do
      {parsed_index, ""} -> {:line_field, parsed_index, field}
      _ -> :unknown
    end
  end

  defp normalize_line_target(_target), do: :unknown

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
  defdelegate presence(value), to: Parsing

  defp put_present(map, key, value) do
    case presence(value) do
      nil -> map
      present_value -> Map.put(map, key, present_value)
    end
  end

  defp line_amount_decimal(line) do
    amount = parse_decimal(line["amount"])

    if Decimal.eq?(amount, 0) do
      quantity = parse_decimal(line["quantity"], Decimal.new(1))
      rate = parse_decimal(line["rate"])
      discount = parse_decimal(line["discount_amount"])

      quantity
      |> Decimal.mult(rate)
      |> Decimal.sub(discount)
      |> max_decimal(Decimal.new(0))
    else
      amount
    end
  end

  def parse_line_index(nil), do: nil

  def parse_line_index(index) when is_integer(index), do: index

  def parse_line_index(index) when is_binary(index) do
    case Integer.parse(index) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  def parse_line_index(_index), do: nil

  def parse_decimal(value), do: LineItemsEditor.parse_decimal(value)
  def parse_decimal(value, default), do: LineItemsEditor.parse_decimal(value, default)
  defp max_decimal(a, b), do: if(Decimal.gt?(a, b), do: a, else: b)

  def format_datetime(nil), do: nil
  def format_datetime(""), do: nil

  def format_datetime(date_string) when is_binary(date_string) do
    case Date.from_iso8601(date_string) do
      {:ok, date} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC") |> DateTime.to_iso8601()
      _ -> nil
    end
  end
end

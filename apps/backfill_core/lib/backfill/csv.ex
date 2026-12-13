# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Csv do
  @moduledoc "Shared CSV encoding utilities."

  @formula_prefixes ["=", "+", "-", "@", "\t", "\n", "\r"]

  @doc """
  Escapes a value for CSV.

  Binary values that look like spreadsheet formulas are prefixed with a single
  quote before normal CSV escaping, so exported user-controlled text is inert
  when opened in Excel or Sheets.
  """
  def escape(nil), do: ""
  def escape({:percent, %Decimal{} = value}), do: Decimal.to_string(value, :normal) <> "%"

  def escape(value) when is_binary(value) do
    value
    |> neutralize_formula()
    |> quote_if_needed()
  end

  def escape(value), do: value |> to_string() |> quote_if_needed()

  @doc "Encodes a list of values as a CSV row string (no trailing newline)."
  def encode_row(values) when is_list(values) do
    Enum.map_join(values, ",", &escape/1)
  end

  @doc "Encodes headers + rows into full CSV iodata (with newlines)."
  def encode(headers, rows) when is_list(headers) and is_list(rows) do
    [encode_row(headers), "\n" | Enum.map(rows, &[encode_row(&1), "\n"])]
  end

  defp neutralize_formula(""), do: ""

  defp neutralize_formula(value) do
    if String.starts_with?(value, @formula_prefixes) do
      "'" <> value
    else
      value
    end
  end

  defp quote_if_needed(value) do
    if String.contains?(value, [",", "\"", "\n", "\r"]) do
      "\"" <> String.replace(value, "\"", "\"\"") <> "\""
    else
      value
    end
  end
end

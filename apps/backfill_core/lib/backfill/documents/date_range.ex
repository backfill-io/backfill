# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.DateRange do
  @moduledoc "Calendar dates shared by document lists and saved views."

  @doc "Returns the inclusive UTC start and exclusive end of the selected days."
  def utc_bounds(date_from, date_to) do
    {midnight(date_from, 0), midnight(date_to, 1)}
  end

  @doc "Treats empty or invalid dates as an open bound."
  def parse(%Date{} = date), do: date

  def parse(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      {:error, _reason} -> nil
    end
  end

  def parse(_value), do: nil

  defp midnight(value, day_offset) do
    case parse(value) do
      nil -> nil
      date -> DateTime.new!(Date.add(date, day_offset), ~T[00:00:00])
    end
  end
end

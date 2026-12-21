# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Audit.Redaction do
  @moduledoc "Keep tax identifiers out of audit jobs, stored events and historical reads."

  @tax_keys ~w(tax_id tax_id_number tax_ids tax_id_last4)a
  @tax_fields @tax_keys ++ Enum.map(@tax_keys, &Atom.to_string/1)

  def event(event) do
    event
    |> Map.replace_lazy(:metadata, &metadata/1)
    |> Map.replace_lazy("metadata", &metadata/1)
  end

  def metadata(value) when is_struct(value), do: value
  def metadata(value) when is_map(value), do: Map.new(value, &redact_entry/1)
  def metadata(value) when is_list(value), do: Enum.map(value, &metadata/1)
  def metadata(value), do: value

  defp redact_entry({key, _}) when key in @tax_fields, do: {key, %{"redacted" => true}}

  # Complex before/after values have historically been serialized with inspect/1.
  # Omit the whole string when it contains tax fields. Never parse inspected data.
  defp redact_entry({key, value}) when key in [:from, :to, "from", "to"] and is_binary(value) do
    if String.contains?(value, "tax_id"), do: {key, "[REDACTED]"}, else: {key, value}
  end

  defp redact_entry({key, value}), do: {key, metadata(value)}
end

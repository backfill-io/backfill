# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Audit.Redaction do
  @moduledoc "Keep tax identifiers out of audit jobs, stored events and historical reads."

  alias Backfill.TaxIdPrivacy

  def event(event) do
    event
    |> Map.replace_lazy(:metadata, &metadata/1)
    |> Map.replace_lazy("metadata", &metadata/1)
  end

  def metadata(value) when is_struct(value), do: value
  def metadata(value) when is_map(value), do: Map.new(value, &redact_entry/1)
  def metadata(value) when is_list(value), do: Enum.map(value, &metadata/1)
  def metadata(value) when is_binary(value), do: TaxIdPrivacy.without_identifiers(value)
  def metadata(value), do: value

  # Complex before/after values have historically been serialized with inspect/1.
  # Check possible keys without evaluating the historical representation.
  defp redact_entry({key, value}) when key in [:from, :to, "from", "to"] and is_binary(value) do
    keys = String.split(value, ~r/[^a-zA-Z0-9_. -]+/, trim: true)

    if String.contains?(value, "tax_id") or Enum.any?(keys, &TaxIdPrivacy.identifier_key?/1),
      do: {key, "[REDACTED]"},
      else: {key, metadata(value)}
  end

  defp redact_entry({key, value}) do
    if TaxIdPrivacy.identifier_key?(key),
      do: {key, %{"redacted" => true}},
      else: {key, metadata(value)}
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.ItemTypeNormalizer do
  @moduledoc """
  Shared normalization rules for item/product types.

  `contract_string/1` is used by write paths that should preserve unknown
  normalized values so contract validation can reject them later.

  `projection_string/1` is used by read paths that should only emit values that
  match the published item contract enum.

  `resource_atom/1` is used by resource/query paths that need the Ash enum atom.
  """

  @good_aliases MapSet.new(~w(good goods product inventory non_inventory non-inventory))
  @service_aliases MapSet.new(~w(service services))

  @doc "Legacy stored type names equivalent to the normalized item type."
  def aliases(:good), do: MapSet.to_list(@good_aliases)
  def aliases(:service), do: MapSet.to_list(@service_aliases)

  def contract_string(nil), do: nil
  def contract_string(type) when is_atom(type), do: contract_string(Atom.to_string(type))

  def contract_string(type) when is_binary(type) do
    normalized = String.downcase(type)

    cond do
      normalized in @good_aliases -> "good"
      normalized in @service_aliases -> "service"
      true -> normalized
    end
  end

  def contract_string(type), do: type

  def projection_string(type) do
    case contract_string(type) do
      "good" -> "good"
      "service" -> "service"
      _ -> nil
    end
  end

  def resource_atom(type) do
    case contract_string(type) do
      "good" -> :good
      "service" -> :service
      _ -> nil
    end
  end
end

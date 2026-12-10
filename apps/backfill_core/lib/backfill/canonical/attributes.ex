# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Canonical.Attributes do
  @moduledoc "Maps explicitly listed string keys from a canonical payload to resource attributes."

  @doc """
  Copies each listed field, including a nil value for a missing key.
  The explicit attributes supply the trusted identity, defaults and transformed values.
  """
  def from_canonical(canonical, fields, attributes) do
    fields
    |> Map.new(fn field -> {field, Map.get(canonical, Atom.to_string(field))} end)
    |> Map.merge(attributes)
  end
end

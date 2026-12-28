# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Types.Secret do
  use Ash.Type

  @moduledoc """
  Ash Type wrapper around Cloak-encrypted binary.
  Ensures that data is encrypted at rest via Ecto/Cloak but handled as binary in Ash.
  """

  def storage_type(_), do: :binary
  def storage_stability(_), do: :runtime

  def cast_input(value, _) when is_binary(value), do: {:ok, value}
  def cast_input(_, _), do: :error

  def cast_stored(value, _), do: {:ok, value}

  def dump_to_native(value, _), do: {:ok, value}

  def ecto_type, do: Backfill.Encrypted.Binary
end

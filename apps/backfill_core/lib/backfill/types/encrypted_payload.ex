# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Types.EncryptedPayload do
  @moduledoc """
  Ash Type wrapper for encrypted and compressed map payloads.

  Stores map data as encrypted binary with optional gzip compression for
  payloads larger than 4KB. Uses Backfill.Vault for envelope encryption.

  ## Usage

  ```elixir
  attribute :encrypted_payload, Backfill.Types.EncryptedPayload, sensitive?: true
  ```
  """
  use Ash.Type

  def storage_type(_), do: :binary
  def storage_stability(_), do: :runtime

  def cast_input(value, _) when is_map(value), do: {:ok, value}

  def cast_input(value, _) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, map} -> {:ok, map}
      _ -> :error
    end
  end

  def cast_input(nil, _), do: {:ok, nil}
  def cast_input(_, _), do: :error

  def cast_stored(nil, _), do: {:ok, nil}
  def cast_stored(value, _) when is_map(value), do: {:ok, value}
  def cast_stored(_, _), do: :error

  def dump_to_native(nil, _), do: {:ok, nil}
  def dump_to_native(value, _) when is_map(value), do: {:ok, value}
  def dump_to_native(_, _), do: :error

  def ecto_type, do: Backfill.Encrypted.CompressedMap
end

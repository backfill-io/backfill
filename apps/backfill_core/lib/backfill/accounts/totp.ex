# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Accounts.TOTP do
  @moduledoc "RFC 6238 authenticator codes, encrypted at rest and protected against replay."
  import Bitwise
  import Ecto.Query
  alias Backfill.{Accounts, Repo}
  alias Backfill.Accounts.{OperatorSession, User}

  def generate_secret, do: :crypto.strong_rand_bytes(20)

  def code(secret, counter) do
    mac = :crypto.mac(:hmac, :sha, secret, <<counter::unsigned-big-64>>)
    offset = band(:binary.last(mac), 15)
    <<number::unsigned-big-32>> = binary_part(mac, offset, 4)

    number
    |> band(0x7FFFFFFF)
    |> rem(1_000_000)
    |> Integer.to_string()
    |> String.pad_leading(6, "0")
  end

  def enable(user, secret, supplied) do
    if Accounts.sudo_mode?(user) do
      update(user, secret, supplied, :enable)
    else
      {:error, :reauthenticate}
    end
  end

  def verify(user, supplied), do: update(user, nil, supplied, :verify)
  def disable(user, supplied), do: update(user, nil, supplied, :disable)

  defp update(user, new_secret, supplied, action) do
    Repo.transact(fn -> update_locked_totp(user, new_secret, supplied, action) end)
  end

  defp update_locked_totp(user, new_secret, supplied, action) do
    locked = Repo.one!(from(u in User, where: u.id == ^user.id, lock: "FOR UPDATE"))

    secret =
      if action == :enable && !locked.totp_enabled, do: new_secret, else: locked.totp_secret

    matched = match_counter(secret, supplied, locked.totp_last_counter)

    if matched && is_nil(locked.deactivated_at) do
      attrs =
        case action do
          :enable -> [totp_enabled: true, totp_secret: secret, totp_last_counter: matched]
          :disable -> [totp_enabled: false, totp_secret: nil, totp_last_counter: nil]
          :verify -> [totp_last_counter: matched]
        end

      with {:ok, updated} <- locked |> Ecto.Changeset.change(attrs) |> Repo.update() do
        # A later device rotation can return totp_enabled to its previous value.
        # Invalidate tokens under the same user lock used by operator sign-in.
        if updated.totp_enabled != locked.totp_enabled, do: OperatorSession.revoke_all(updated)
        {:ok, updated}
      end
    else
      {:error, :invalid_code}
    end
  end

  defp match_counter(secret, supplied, last_counter)
       when is_binary(secret) and is_binary(supplied) and byte_size(supplied) == 6 do
    counter = div(System.system_time(:second), 30)

    Enum.find((counter - 1)..(counter + 1), fn step ->
      step > (last_counter || 0) && Plug.Crypto.secure_compare(code(secret, step), supplied)
    end)
  end

  defp match_counter(_, _, _), do: nil
end

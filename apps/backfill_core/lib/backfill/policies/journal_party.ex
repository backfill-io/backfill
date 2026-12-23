# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.JournalParty do
  @moduledoc """
  Resolves a missing journal memo name once when capturing policy inputs.
  Keeping it separate from the document preserves the inputs to posting rules.
  """

  import Ecto.Query

  alias Backfill.Policies
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Customer, Vendor}

  @customer_packs [
    Policies.InvoicePack,
    Policies.PaymentPack,
    Policies.CreditMemoPack,
    Policies.SalesReceiptPack,
    Policies.RefundReceiptPack,
    Policies.IncomePack
  ]
  @vendor_packs [
    Policies.VendorBillPack,
    Policies.BillPaymentPack,
    Policies.VendorCreditPack,
    Policies.ExpensePack
  ]

  def customer_name(payload, config, fallback \\ "Unknown Customer") do
    supplied_name(payload, "customer") || config[:journal_party_name] || fallback
  end

  def vendor_name(payload, config) do
    supplied_name(payload, "vendor") || config[:journal_party_name] || "Unknown Vendor"
  end

  def resolve(tenant_id, pack, payload) when pack in @customer_packs,
    do: lookup(tenant_id, Customer, "customer", payload)

  def resolve(tenant_id, pack, payload) when pack in @vendor_packs,
    do: lookup(tenant_id, Vendor, "vendor", payload)

  def resolve(_tenant_id, _pack, _payload), do: nil

  defp supplied_name(payload, key) do
    nonblank(nested(payload[key], "name")) || nonblank(payload[key <> "_name"])
  end

  defp nested(value, key) when is_map(value), do: value[key]
  defp nested(_value, _key), do: nil

  defp nonblank(value) when is_binary(value), do: if(String.trim(value) != "", do: value)
  defp nonblank(_value), do: nil

  defp lookup(tenant_id, resource, key, payload) do
    with nil <- supplied_name(payload, key),
         id when is_binary(id) <-
           nonblank(payload[key <> "_id"]) || nonblank(nested(payload[key], "id")),
         {:ok, identity} <- identity(id, payload),
         [name] <- matching_names(tenant_id, resource, identity) do
      nonblank(name)
    else
      _ -> nil
    end
  end

  defp matching_names(tenant_id, resource, identity) do
    query =
      from(p in resource,
        where: p.tenant_id == ^tenant_id,
        where: ^identity,
        select: p.name,
        limit: 2
      )

    Repo.with_tenant(tenant_id, fn -> Repo.all(query) end)
  end

  # A UUID identifies a canonical record only. External IDs are local to a
  # source and connection, including the unconnected (nil) scope.
  defp identity(id, payload) do
    case uuid(id) do
      {:ok, uuid} -> {:ok, dynamic([p], p.id == ^uuid)}
      :error -> source_identity(id, payload)
    end
  end

  defp source_identity(id, payload) do
    with source when is_binary(source) <- nonblank(payload["source_system"]),
         {:ok, connection} <- connection_id(payload["connection_id"]) do
      {:ok,
       dynamic(
         [p],
         p.source_id == ^id and p.source_system == ^source and
           fragment("? IS NOT DISTINCT FROM ?", p.connection_id, type(^connection, :binary_id))
       )}
    end
  end

  defp connection_id(nil), do: {:ok, nil}
  defp connection_id(value), do: uuid(value)

  # JSON references are text. Ecto.UUID.cast/1 also accepts any raw 16 bytes.
  defp uuid(value) when is_binary(value) and byte_size(value) == 36, do: Ecto.UUID.cast(value)
  defp uuid(_value), do: :error
end

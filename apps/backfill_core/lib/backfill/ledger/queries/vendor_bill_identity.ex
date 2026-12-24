# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.VendorBillIdentity do
  @moduledoc """
  Resolves bill vendor references with the same scope as canonical ingestion.

  A matching canonical vendor UUID takes precedence. Otherwise the reference
  must identify one vendor in the same tenant, source system and connection.
  Source IDs can themselves be UUIDs.
  """
  import Ecto.Query

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{BillPayment, Vendor, VendorBill}

  @doc "Returns a bill query for a canonical vendor UUID, scoped to the tenant."
  def for_vendor(tenant_id, vendor_id), do: for_vendor(tenant_id, vendor_id, VendorBill)

  @doc "Resolves bill payments using the same vendor identity as bills."
  def payments_for_vendor(tenant_id, vendor_id), do: for_vendor(tenant_id, vendor_id, BillPayment)

  defp for_vendor(tenant_id, vendor_id, resource) do
    vendor = Repo.one(from(v in Vendor, where: v.tenant_id == ^tenant_id and v.id == ^vendor_id))
    query = from(b in resource, where: b.tenant_id == ^tenant_id)

    case vendor do
      nil ->
        where(query, false)

      vendor ->
        if source_identity_unique?(tenant_id, vendor) do
          where(
            query,
            [b],
            fragment("lower(?)", b.vendor_id) == ^vendor.id or
              (b.vendor_id == ^vendor.source_id and b.source_system == ^vendor.source_system and
                 fragment(
                   "? IS NOT DISTINCT FROM ?",
                   b.connection_id,
                   type(^vendor.connection_id, :binary_id)
                 ))
          )
        else
          where(query, [b], fragment("lower(?)", b.vendor_id) == ^vendor.id)
        end
    end
  end

  @doc "Adds canonical vendor identity and display fields to bill snapshot maps."
  def resolve(tenant_id, bills) do
    lookup = lookup(vendors(tenant_id))

    Enum.map(bills, fn bill ->
      vendor = lookup.(bill)

      Map.merge(bill, %{
        vendor_id: vendor && vendor.id,
        vendor_identity: if(vendor, do: vendor.id, else: unmatched_identity(tenant_id, bill)),
        vendor_name: vendor && vendor.name,
        vendor_email: vendor && vendor.email
      })
    end)
  end

  @doc "Builds a scoped vendor lookup for bills, payments and expenses from one tenant."
  def lookup(vendors) do
    by_id = Map.new(vendors, &{&1.id, &1})
    by_source = Enum.group_by(vendors, &scope(&1, &1.source_id))
    &vendor_for_reference(&1, by_id, by_source)
  end

  @doc "Only textual UUIDs can be canonical IDs in a text vendor reference."
  # Ecto.UUID.cast/1 also accepts every 16-byte string as binary UUID data.
  def cast_reference(ref) when byte_size(ref) == 36, do: Ecto.UUID.cast(ref)
  def cast_reference(_), do: :error

  defp unmatched_identity(tenant_id, bill) do
    identity = Jason.encode!([tenant_id, bill.connection_id, bill.source_system, bill.vendor_id])
    "unassigned:" <> Base.url_encode64(:crypto.hash(:sha256, identity), padding: false)
  end

  defp vendor_for_reference(bill, by_id, by_source) do
    with {:ok, id} <- cast_reference(bill.vendor_id),
         {:ok, vendor} <- Map.fetch(by_id, id) do
      vendor
    else
      :error ->
        case Map.get(by_source, scope(bill, bill.vendor_id), []) do
          [vendor] -> vendor
          _missing_or_ambiguous -> nil
        end
    end
  end

  defp source_identity_unique?(tenant_id, vendor) do
    same_source =
      dynamic(
        [v],
        v.source_system == ^vendor.source_system and v.source_id == ^vendor.source_id and
          fragment(
            "? IS NOT DISTINCT FROM ?",
            v.connection_id,
            type(^vendor.connection_id, :binary_id)
          )
      )

    conflict =
      case cast_reference(vendor.source_id) do
        {:ok, id} -> dynamic([v], v.id == ^id or ^same_source)
        :error -> same_source
      end

    not Repo.exists?(
      from(v in Vendor,
        where: v.tenant_id == ^tenant_id and v.id != ^vendor.id,
        where: ^conflict
      )
    )
  end

  defp vendors(tenant_id), do: Repo.all(from(v in Vendor, where: v.tenant_id == ^tenant_id))
  defp scope(record, reference), do: {record.connection_id, record.source_system, reference}
end

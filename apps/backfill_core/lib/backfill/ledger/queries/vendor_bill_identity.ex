# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.VendorBillIdentity do
  @moduledoc """
  Resolves bill vendor references with the same scope as canonical ingestion.

  UUID references identify a canonical vendor. Other references identify a
  vendor only within its tenant, source system and connection. Ambiguous legacy
  identities are left unassigned rather than duplicating or misattributing debt.
  """
  import Ecto.Query

  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Vendor, VendorBill}

  @doc "Returns a bill query for a canonical vendor UUID, scoped to the tenant."
  def for_vendor(tenant_id, vendor_id) do
    vendor = Repo.one(from(v in Vendor, where: v.tenant_id == ^tenant_id and v.id == ^vendor_id))
    query = from(b in VendorBill, where: b.tenant_id == ^tenant_id)

    case vendor do
      nil ->
        where(query, false)

      vendor ->
        if source_identity_unique?(tenant_id, vendor) and
             Ecto.UUID.cast(vendor.source_id) == :error do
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

  defp unmatched_identity(tenant_id, bill) do
    identity = Jason.encode!([tenant_id, bill.connection_id, bill.source_system, bill.vendor_id])
    "unassigned:" <> Base.url_encode64(:crypto.hash(:sha256, identity), padding: false)
  end

  defp vendor_for_reference(bill, by_id, by_source) do
    case Ecto.UUID.cast(bill.vendor_id) do
      {:ok, id} ->
        Map.get(by_id, id)

      :error ->
        case Map.get(by_source, scope(bill, bill.vendor_id), []) do
          [vendor] -> vendor
          _missing_or_ambiguous -> nil
        end
    end
  end

  defp source_identity_unique?(tenant_id, vendor) do
    is_nil(
      Repo.one(
        from(v in Vendor,
          where: v.tenant_id == ^tenant_id and v.id != ^vendor.id,
          where: v.source_system == ^vendor.source_system and v.source_id == ^vendor.source_id,
          where:
            fragment(
              "? IS NOT DISTINCT FROM ?",
              v.connection_id,
              type(^vendor.connection_id, :binary_id)
            ),
          select: v.id,
          limit: 1
        )
      )
    )
  end

  defp vendors(tenant_id), do: Repo.all(from(v in Vendor, where: v.tenant_id == ^tenant_id))
  defp scope(record, reference), do: {record.connection_id, record.source_system, reference}
end

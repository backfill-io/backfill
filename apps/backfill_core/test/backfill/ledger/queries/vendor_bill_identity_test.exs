# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.VendorBillIdentityTest do
  use Backfill.DataCase, async: false

  alias Backfill.Domains.Platform
  alias Backfill.Ledger.Queries.VendorBillIdentity
  alias Backfill.Ledger.Reports.ApAging
  alias Backfill.Repo
  alias Backfill.TenantsFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    %{tenant: tenant, now: DateTime.utc_now()}
  end

  test "source references are scoped by provider and connection and never duplicate AP",
       context do
    connections =
      for number <- 1..2 do
        Platform.create_connection!(
          %{
            connector: "test",
            connection_id: "identity-#{number}",
            label: "Identity #{number}",
            enabled: true,
            config: %{}
          },
          tenant: context.tenant.id,
          authorize?: false
        )
      end

    [first, second] = connections
    intended = vendor!(context, "same-reference", "provider-a", first.id)
    other_connection = vendor!(context, "same-reference", "provider-a", second.id)
    other_provider = vendor!(context, "same-reference", "provider-b", first.id)
    imported_bill = bill!(context, "same-reference", "provider-a", first.id)
    manual_bill = bill!(context, intended, "manual", nil)
    uppercase_bill = bill!(context, String.upcase(intended), "manual", nil)

    report = ApAging.generate(context.tenant.id, ~D[2026-01-31])
    assert [row] = report.rows
    assert row.vendor_id == intended
    assert row.bill_count == 3
    assert Decimal.eq?(row.total, "300")

    assert Enum.sort(Enum.map(row.bills, & &1.id)) ==
             Enum.sort([imported_bill, manual_bill, uppercase_bill])

    assert Enum.sort(
             Enum.map(
               bills_for(context.tenant.id, intended),
               & &1.id
             )
           ) == Enum.sort([imported_bill, manual_bill, uppercase_bill])

    assert bills_for(context.tenant.id, other_connection) == []
    assert bills_for(context.tenant.id, other_provider) == []
  end

  test "UUID references do not alias a different vendor's UUID-shaped source reference",
       context do
    canonical = vendor!(context, "canonical", "provider-a", nil)
    lookalike = vendor!(context, canonical, "provider-a", nil)
    bill!(context, canonical, "provider-a", nil)
    assert [%{vendor_id: ^canonical}] = ApAging.generate(context.tenant.id, ~D[2026-01-31]).rows
    assert length(bills_for(context.tenant.id, canonical)) == 1
    assert bills_for(context.tenant.id, lookalike) == []
  end

  test "UUID and 16-byte source IDs resolve within their original source", context do
    for ref <- [Ecto.UUID.generate(), "0123456789abcdef"] do
      vendor = vendor!(context, ref, "api", nil)
      bill = bill!(context, ref, "api", nil)
      bill!(context, ref, "different-source", nil)
      report = ApAging.generate(context.tenant.id, ~D[2026-01-31])
      assert %{bills: [%{id: ^bill}]} = Enum.find(report.rows, &(&1.vendor_id == vendor))
      assert [%{id: ^bill}] = bills_for(context.tenant.id, vendor)
    end
  end

  test "16-byte text cannot be mistaken for another vendor's raw UUID" do
    ref = "0123456789abcdef"
    vendor = %{id: Ecto.UUID.generate(), source_id: ref, source_system: "api", connection_id: nil}
    other = %{vendor | id: Ecto.UUID.load!(ref), source_id: "another"}
    lookup = VendorBillIdentity.lookup([vendor, other])
    assert lookup.(%{vendor_id: ref, source_system: "api", connection_id: nil}) == vendor
  end

  test "a vendor from another tenant cannot claim current-tenant bills", context do
    other = TenantsFixtures.tenant_fixture()
    other_vendor = vendor!(%{context | tenant: other}, "shared", "provider-a", nil)
    bill!(context, other_vendor, "provider-a", nil)
    assert bills_for(context.tenant.id, other_vendor) == []

    assert [%{vendor_id: nil, vendor_name: "Unassigned"}] =
             ApAging.generate(context.tenant.id, ~D[2026-01-31]).rows
  end

  test "unmatched scope identities are distinct, stable and JSON serializable", context do
    connection =
      Platform.create_connection!(
        %{
          connector: "test",
          connection_id: "unmatched-scope",
          label: "Unmatched scope",
          enabled: true,
          config: %{}
        },
        tenant: context.tenant.id,
        authorize?: false
      )

    bill!(context, "shared-reference", "provider-a", nil)
    bill!(context, "shared-reference", "provider-b", nil)
    bill!(context, "shared-reference", "provider-a", connection.id)
    bill!(context, "other-reference", "provider-a", nil)

    report = ApAging.generate(context.tenant.id, ~D[2026-01-31])
    identities = Enum.map(report.rows, & &1.vendor_identity)
    assert length(Enum.uniq(identities)) == 4
    assert Enum.all?(report.rows, &is_nil(&1.vendor_id))
    assert Enum.all?(identities, &is_binary/1)
    assert report.vendor_count == 4
    assert {:ok, _} = Jason.encode(report)

    repeated_identities =
      ApAging.generate(context.tenant.id, ~D[2026-01-31]).rows
      |> Enum.map(& &1.vendor_identity)

    assert Enum.sort(identities) == Enum.sort(repeated_identities)
  end

  defp bills_for(tenant_id, vendor_id) do
    Repo.with_tenant(tenant_id, fn ->
      Repo.all(VendorBillIdentity.for_vendor(tenant_id, vendor_id))
    end)
  end

  defp vendor!(context, reference, source, connection_id) do
    id = Ecto.UUID.generate()

    Repo.with_tenant(context.tenant.id, fn ->
      Repo.insert_all("finance_vendors", [
        %{
          id: Ecto.UUID.dump!(id),
          tenant_id: Ecto.UUID.dump!(context.tenant.id),
          connection_id: dump(connection_id),
          source_id: reference,
          source_system: source,
          name: "Vendor #{source}",
          currency: "USD",
          tax_ids: [],
          metadata: %{},
          inserted_at: context.now,
          updated_at: context.now
        }
      ])
    end)

    id
  end

  defp bill!(context, vendor_id, source, connection_id) do
    id = Ecto.UUID.generate()

    Repo.with_tenant(context.tenant.id, fn ->
      Repo.insert_all("finance_vendor_bills", [
        %{
          id: Ecto.UUID.dump!(id),
          tenant_id: Ecto.UUID.dump!(context.tenant.id),
          connection_id: dump(connection_id),
          source_id: "bill-#{id}",
          source_system: source,
          vendor_id: vendor_id,
          approval_status: "approved",
          payment_status: "unpaid",
          currency: "USD",
          total_amount: Decimal.new(100),
          amount_paid: Decimal.new(0),
          amount_remaining: Decimal.new(100),
          bill_date: ~D[2026-01-01],
          due_date: ~D[2026-01-15],
          metadata: %{},
          inserted_at: context.now,
          updated_at: context.now
        }
      ])
    end)

    id
  end

  defp dump(nil), do: nil
  defp dump(value), do: Ecto.UUID.dump!(value)
end

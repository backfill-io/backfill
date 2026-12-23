# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.JournalPartyPostingTest do
  use Backfill.DataCase, async: false

  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.Connectors.Csv.Exports
  alias Backfill.Domains.{Document, Finance, Ledger}
  alias Backfill.Inbound.Finance.{InvoiceReactor, VendorBillReactor}
  alias Backfill.Ledger.Explorer
  alias Backfill.Policies.Engine

  @moduletag tmp_dir: true, sandbox_isolation: "REPEATABLE READ"

  setup do
    %{tenant: tenant_fixture(with_default_chart: true)}
  end

  test "an invoice stores the customer name at posting and keeps it after a rename and retry",
       %{tenant: tenant, tmp_dir: dir} do
    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "c1",
            "name" => "Sample Customer"
          }
        },
        tenant: tenant.id
      )

    invoice = %{
      "invoice_id" => "inv-1",
      "customer_id" => customer.id,
      "issued_at" => "2026-01-15T12:00:00Z"
    }

    {version, original} = post!(tenant, InvoiceReactor, invoice)
    assert original.memo == "Invoice for Sample Customer"

    Ash.update!(customer, %{name: "Updated Customer"}, action: :update, tenant: tenant.id)
    assert {:ok, [ok: :already_processed]} = Engine.run_for_canonical(version)

    {_, later} = post!(tenant, InvoiceReactor, %{invoice | "invoice_id" => "inv-2"})
    assert later.memo == "Invoice for Updated Customer"
    assert Ledger.read_one_journal_entry!(original.id, tenant: tenant.id).memo == original.memo
    assert_search_and_export(tenant, "Sample Customer", original, dir)
    assert_search_and_export(tenant, "Updated Customer", later, dir)
  end

  test "a bill with only a vendor ID stores a searchable vendor name", %{
    tenant: tenant,
    tmp_dir: dir
  } do
    vendor =
      Ledger.create_canonical_vendor!(
        %{tenant_id: tenant.id, source_system: "test", source_id: "v1", name: "Sample Vendor"},
        tenant: tenant.id
      )

    {_, entry} =
      post!(tenant, VendorBillReactor, %{
        "bill_id" => "bill-1",
        "vendor_id" => vendor.id,
        "bill_date" => "2026-01-15"
      })

    assert entry.memo == "Bill from Sample Vendor"
    assert_search_and_export(tenant, "Sample Vendor", entry, dir)
  end

  test "a vendor arriving later leaves an existing unknown memo untouched", %{tenant: tenant} do
    bill = %{"bill_id" => "bill-1", "vendor_id" => "late-vendor", "bill_date" => "2026-01-15"}
    {version, original} = post!(tenant, VendorBillReactor, bill)
    assert original.memo == "Bill from Unknown Vendor"

    Ledger.create_canonical_vendor!(
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: "late-vendor",
        name: "Sample Vendor"
      },
      tenant: tenant.id
    )

    assert {:ok, [ok: :already_processed]} = Engine.run_for_canonical(version)
    {_, later} = post!(tenant, VendorBillReactor, %{bill | "bill_id" => "bill-2"})
    assert later.memo == "Bill from Sample Vendor"
    assert Ledger.read_one_journal_entry!(original.id, tenant: tenant.id).memo == original.memo
  end

  defp post!(tenant, reactor, fields) do
    payload =
      Map.merge(fields, %{
        "source_system" => "test",
        "status" => "open",
        "currency" => "USD",
        "total_amount" => "100.00",
        "lines" => [%{"amount" => "100.00", "description" => "Service", "line_type" => "service"}]
      })

    assert {:ok, result} = Reactor.run(reactor, %{tenant: tenant, payload: payload})

    version =
      Document.get_canonical_document_version!(result.document_version_id, tenant: tenant.id)

    assert {:ok, [ok: %{status: :completed, journal_entry_id: id}]} =
             Engine.run_for_canonical(version)

    entry = Ledger.read_one_journal_entry!(id, tenant: tenant.id)
    assert entry.status == :posted
    {version, entry}
  end

  defp assert_search_and_export(tenant, name, expected, dir) do
    actor = Actor.for_api_client(tenant, scopes: ["finance:read"])

    filters = %{
      search: name,
      page: 1,
      sort_by: :entry_date,
      sort_order: :desc,
      account_filter: nil,
      status_filter: nil,
      date_from: nil,
      date_to: nil
    }

    assert {[entry], 1} = Explorer.entries(tenant.id, actor, filters, 25)
    assert entry.id == expected.id
    {_, path, _} = Exports.export_journal_entries!(tenant.id, [entry], base_dir: dir)
    assert File.read!(path) =~ expected.memo
  end
end

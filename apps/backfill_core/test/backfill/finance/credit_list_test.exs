# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.CreditListTest do
  use Backfill.DataCase, async: true

  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.DocumentGraph
  alias Backfill.Documents.ListFilters
  alias Backfill.Domains.Document
  alias Backfill.Finance.CreditList
  alias Backfill.Resources.Finance.{CreditMemo, VendorCredit}

  test "credit lists and saved views resolve atom and string statuses alike" do
    for resource <- [CreditMemo, VendorCredit] do
      assert ListFilters.credit_status(resource, :draft) == {:draft, nil}
      assert ListFilters.credit_status(resource, :open) == {:approved, :open}
      assert ListFilters.credit_status(resource, "open") == {:approved, :open}
    end
  end

  test "credit details and allocation forms agree on active outgoing applications" do
    tenant = tenant_fixture()
    opts = [tenant: tenant.id, actor: Actor.for_api_client(tenant, scopes: ["finance:read"])]
    memo = %CreditMemo{id: Ecto.UUID.generate()}
    vendor_credit = %VendorCredit{id: Ecto.UUID.generate()}
    credit = {memo.id, "credit_memo"}
    vendor = {vendor_credit.id, "vendor_credit"}
    invoice = Ecto.UUID.generate()
    bill = Ecto.UUID.generate()

    for {from, to, type, metadata} <- [
          {credit, {invoice, "invoice"}, :settles, %{"amount" => "8.50"}},
          {credit, {Ecto.UUID.generate(), "invoice"}, :settles,
           %{"application_status" => "withdrawn"}},
          {{Ecto.UUID.generate(), "invoice"}, credit, :settles, %{"amount" => "20"}},
          {vendor, {Ecto.UUID.generate(), "vendor_bill"}, :settles,
           %{"amount" => 3, "application_status" => "withdrawn"}},
          {vendor, {bill, "vendor_bill"}, :refunds, %{"amount" => 7}}
        ] do
      assert {:ok, _} = DocumentGraph.create_edge(tenant.id, from, to, type, metadata: metadata)
    end

    for {record, application} <- [
          {memo,
           %{invoice_id: invoice, edge_type: :settles, document: %{}, amount: Decimal.new("8.50")}},
          {vendor_credit,
           %{bill_id: bill, edge_type: :refunds, document: %{}, amount: Decimal.new(7)}}
        ] do
      assert {:ok, detail} = Document.load_document_detail(record.id, opts)
      assert CreditList.applications_from_edges(record, detail.related_documents) == [application]
      assert CreditList.applications(record, opts) == [application]
    end
  end
end

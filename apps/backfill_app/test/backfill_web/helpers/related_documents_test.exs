# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.RelatedDocumentsTest do
  @moduledoc """
  Tests for RelatedDocuments summary loaders, including sales_receipt and refund_receipt types.
  """
  use Backfill.DataCase, async: false

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures

  alias Backfill.DocumentGraph
  alias Backfill.Repo
  alias BackfillWeb.Helpers.DocumentDetail

  setup do
    tenant = tenant_fixture()
    Repo.put_tenant(tenant.id)

    %{tenant: tenant}
  end

  describe "load_summaries_for_type sales_receipt" do
    test "loads sales receipt summaries via document edges", %{tenant: tenant} do
      {:ok, sr} =
        create_sales_receipt(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "sr-rel-#{System.unique_integer([:positive])}",
            document_type: "finance.sales_receipt.manual",
            document_number: "SR-101",
            receipt_number: "LEGACY-101",
            currency: "USD",
            total_amount: Decimal.new("150.00"),
            receipt_date: ~D[2026-04-01],
            approval_status: :approved,
            customer_name: "Related SR Customer"
          },
          tenant: tenant.id
        )

      {:ok, rr} =
        create_refund_receipt(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "rr-rel-#{System.unique_integer([:positive])}",
            currency: "USD",
            total_amount: Decimal.new("150.00"),
            refund_date: ~D[2026-04-01],
            status: :pending,
            reason: "requested_by_customer"
          },
          tenant: tenant.id
        )

      # Create edge: refund_receipt -[:refunds]-> sales_receipt
      {:ok, _edge} =
        DocumentGraph.create_edge(
          tenant.id,
          {rr.id, "refund_receipt"},
          {sr.id, "sales_receipt"},
          :refunds,
          source_system: "manual"
        )

      # Load related documents from the refund receipt's perspective
      assert {:ok, %{related_documents: related}} =
               DocumentDetail.load(rr.id, tenant.id,
                 actor: Backfill.Actor.for_api_client(tenant, scopes: ["finance:read"])
               )

      assert length(related) == 1
      [doc] = related
      assert doc.summary.document_number == "SR-101"
      assert doc.summary.currency == "USD"
      assert doc.summary.status == :approved
    end
  end

  describe "load_summaries_for_type refund_receipt" do
    test "loads refund receipt summaries via document edges", %{tenant: tenant} do
      {:ok, sr} =
        create_sales_receipt(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "sr-rel2-#{System.unique_integer([:positive])}",
            document_type: "finance.sales_receipt.manual",
            currency: "USD",
            total_amount: Decimal.new("200.00"),
            receipt_date: ~D[2026-04-01],
            approval_status: :approved,
            customer_name: "Another Customer"
          },
          tenant: tenant.id
        )

      {:ok, rr} =
        create_refund_receipt(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "rr-rel2-#{System.unique_integer([:positive])}",
            currency: "USD",
            total_amount: Decimal.new("200.00"),
            refund_date: ~D[2026-04-01],
            status: :succeeded,
            reason: "duplicate"
          },
          tenant: tenant.id
        )

      {:ok, _edge} =
        DocumentGraph.create_edge(
          tenant.id,
          {rr.id, "refund_receipt"},
          {sr.id, "sales_receipt"},
          :refunds,
          source_system: "manual"
        )

      # Load related documents from the sales receipt's perspective
      assert {:ok, %{related_documents: related}} =
               DocumentDetail.load(sr.id, tenant.id,
                 actor: Backfill.Actor.for_api_client(tenant, scopes: ["finance:read"])
               )

      assert length(related) == 1
      [doc] = related
      assert doc.summary.currency == "USD"
      assert doc.summary.status == :succeeded
      assert doc.summary.reason == "duplicate"
    end
  end
end

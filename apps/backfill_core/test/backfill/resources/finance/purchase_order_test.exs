# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.PurchaseOrderTest do
  @moduledoc """
  Unit tests for PurchaseOrder resource CRUD and status transition actions.
  """
  use Backfill.DataCase, async: true
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Domains.Procurement
  alias Backfill.TenantsFixtures

  import Backfill.FinanceFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    %{tenant: tenant}
  end

  defp create_test_po!(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      currency: "USD",
      total_amount: Decimal.new("1000.00"),
      issued_at: ~U[2026-01-15 00:00:00Z]
    }

    create_purchase_order!(Map.merge(defaults, attrs), tenant: tenant.id, authorize?: false)
  end

  describe "create action" do
    test "creates PO with required attributes", %{tenant: tenant} do
      {:ok, po} =
        create_purchase_order(
          %{
            tenant_id: tenant.id,
            currency: "USD",
            total_amount: Decimal.new("1000.00")
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert po.currency == "USD"
      assert Decimal.equal?(po.total_amount, Decimal.new("1000.00"))
      assert po.source_system == "manual"
      assert po.document_type == "finance.purchase_order"
    end

    test "defaults approval_status to draft", %{tenant: tenant} do
      po = create_test_po!(tenant)
      assert po.approval_status == :draft
    end

    test "auto-generates source_id", %{tenant: tenant} do
      po = create_test_po!(tenant)
      assert po.source_id =~ "manual-"
    end

    test "accepts optional fields", %{tenant: tenant} do
      po =
        create_test_po!(tenant, %{
          document_number: "PO-001",
          description: "Test PO",
          vendor_name: "Acme Supplies",
          issued_at: ~U[2026-01-15 00:00:00.000000Z],
          expected_date: ~D[2026-02-15]
        })

      assert po.document_number == "PO-001"
      assert po.description == "Test PO"
      assert po.vendor_name == "Acme Supplies"
      assert po.issued_at == ~U[2026-01-15 00:00:00.000000Z]
      assert po.expected_date == ~D[2026-02-15]
    end

    test "requires currency", %{tenant: tenant} do
      assert {:error, _} =
               create_purchase_order(
                 %{
                   tenant_id: tenant.id,
                   total_amount: Decimal.new("100.00")
                 },
                 tenant: tenant.id,
                 authorize?: false
               )
    end

    test "requires total_amount", %{tenant: tenant} do
      assert {:error, _} =
               create_purchase_order(
                 %{
                   tenant_id: tenant.id,
                   currency: "USD"
                 },
                 tenant: tenant.id,
                 authorize?: false
               )
    end
  end

  describe "update action" do
    test "updates editable fields", %{tenant: tenant} do
      po = create_test_po!(tenant, %{document_number: "PO-001"})

      {:ok, updated} =
        Procurement.update_purchase_order(
          po,
          %{document_number: "PO-002", description: "Updated"},
          tenant: tenant.id,
          authorize?: false
        )

      assert updated.document_number == "PO-002"
      assert updated.description == "Updated"
    end
  end

  describe "ingest action" do
    setup %{tenant: tenant} do
      connection =
        Ash.create!(
          Backfill.Resources.TenantConnection,
          %{
            connector: "test",
            connection_id: "test_#{System.unique_integer([:positive])}",
            label: "Test Connection",
            enabled: true,
            config: %{}
          },
          tenant: tenant.id
        )

      %{connection: connection}
    end

    test "upserts via source_identity", %{tenant: tenant, connection: connection} do
      attrs = %{
        tenant_id: tenant.id,
        connection_id: connection.id,
        source_system: "qbo",
        source_id: "po-upsert-test",
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        status: "open"
      }

      {:ok, first} = ingest_purchase_order(attrs, tenant: tenant.id, authorize?: false)
      {:ok, second} = ingest_purchase_order(attrs, tenant: tenant.id, authorize?: false)

      assert first.id == second.id
    end

    test "maps status string to approval_status atom", %{tenant: tenant, connection: connection} do
      {:ok, po} =
        ingest_purchase_order(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "po-status-test",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            status: "open"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert po.approval_status == :approved
    end

    test "maps draft status correctly", %{tenant: tenant, connection: connection} do
      {:ok, po} =
        ingest_purchase_order(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "po-draft-test",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            status: "draft"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert po.approval_status == :draft
    end

    test "resolves vendor_id from UUID", %{tenant: tenant, connection: connection} do
      {:ok, vendor} =
        Backfill.Domains.Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "vendor_po_uuid_test",
            name: "UUID Vendor"
          },
          tenant: tenant.id
        )

      {:ok, po} =
        ingest_purchase_order(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "po-vendor-uuid",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            vendor_id: vendor.id
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert po.vendor_id == vendor.id
    end

    test "resolves vendor_id from name", %{tenant: tenant, connection: connection} do
      {:ok, vendor} =
        Backfill.Domains.Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "vendor_po_name_test",
            name: "Named PO Vendor"
          },
          tenant: tenant.id
        )

      {:ok, po} =
        ingest_purchase_order(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "po-vendor-name",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            vendor_id: "Named PO Vendor"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert po.vendor_id == vendor.id
    end
  end

  describe "submit_for_approval action" do
    test "transitions draft → pending_approval", %{tenant: tenant} do
      po = create_test_po!(tenant)
      assert po.approval_status == :draft

      {:ok, submitted} =
        Procurement.submit_purchase_order(po, tenant: tenant.id, authorize?: false)

      assert submitted.approval_status == :pending_approval
      assert submitted.submitted_at != nil
    end

    test "rejects non-draft POs", %{tenant: tenant} do
      po = create_test_po!(tenant)

      {:ok, submitted} =
        Procurement.submit_purchase_order(po, tenant: tenant.id, authorize?: false)

      assert {:error, _} =
               Procurement.submit_purchase_order(submitted, tenant: tenant.id, authorize?: false)
    end
  end

  describe "approve action" do
    test "transitions pending_approval → approved", %{tenant: tenant} do
      po = create_test_po!(tenant)

      {:ok, submitted} =
        Procurement.submit_purchase_order(po, tenant: tenant.id, authorize?: false)

      {:ok, approved} =
        Procurement.approve_purchase_order(submitted, %{approved_by: "test@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert approved.approval_status == :approved
      assert approved.approved_at != nil
      assert approved.approved_by == "test@example.com"
    end

    test "an approved order cannot be resubmitted or voided from a stale draft", %{tenant: tenant} do
      draft = create_test_po!(tenant)
      opts = [tenant: tenant.id, authorize?: false]
      pending = Procurement.submit_purchase_order!(draft, opts)
      approved = Procurement.approve_purchase_order!(pending, %{approved_by: "reviewer"}, opts)

      for result <- [
            Procurement.submit_purchase_order(draft, opts),
            Procurement.void_purchase_order(draft, opts),
            Procurement.update_purchase_order(draft, %{approval_status: :pending_approval}, opts)
          ] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} = result
      end

      saved = Procurement.get_canonical_purchase_order!(draft.id, opts)
      assert saved.approval_status == :approved
      assert saved.submitted_at == pending.submitted_at
      assert saved.approved_by == "reviewer"
      assert saved.approved_at == approved.approved_at
    end

    test "rejects already-approved POs", %{tenant: tenant} do
      po = create_test_po!(tenant)

      {:ok, approved} =
        Procurement.approve_purchase_order(po, %{approved_by: "test@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert {:error, _} =
               Procurement.approve_purchase_order(approved, %{approved_by: "test@example.com"},
                 tenant: tenant.id,
                 authorize?: false
               )
    end
  end

  describe "reject action" do
    test "transitions pending_approval → rejected", %{tenant: tenant} do
      po = create_test_po!(tenant)

      {:ok, submitted} =
        Procurement.submit_purchase_order(po, tenant: tenant.id, authorize?: false)

      {:ok, rejected} =
        Procurement.reject_purchase_order(submitted, tenant: tenant.id, authorize?: false)

      assert rejected.approval_status == :rejected
    end

    test "uses the stored status when a stale purchase order is rejected", %{tenant: tenant} do
      draft = create_test_po!(tenant)
      opts = [tenant: tenant.id, authorize?: false]
      pending = Procurement.submit_purchase_order!(draft, opts)

      assert {:ok, rejected} = Procurement.reject_purchase_order(draft, opts)
      assert rejected.approval_status == :rejected

      assert_enqueued(
        worker: Backfill.Workers.AuditLogWorker,
        args: %{
          action: "purchase_order.reject",
          resource_id: draft.id,
          metadata: %{changes: %{approval_status: %{from: "pending_approval", to: "rejected"}}}
        }
      )

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               Procurement.reject_purchase_order(pending, opts)

      assert [
               %Ash.Error.Changes.InvalidAttribute{
                 field: :approval_status,
                 message: "can only reject pending purchase orders, got: rejected"
               }
             ] = errors

      assert Ash.get!(Backfill.Resources.Finance.PurchaseOrder, draft.id, opts).approval_status ==
               :rejected
    end

    test "rejects non-pending POs", %{tenant: tenant} do
      po = create_test_po!(tenant)

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               Procurement.reject_purchase_order(po, tenant: tenant.id, authorize?: false)

      assert [
               %Ash.Error.Changes.InvalidAttribute{
                 field: :approval_status,
                 message: "can only reject pending purchase orders, got: draft"
               }
             ] = errors
    end
  end

  describe "void action" do
    test "voids a PO", %{tenant: tenant} do
      po = create_test_po!(tenant)

      {:ok, voided} =
        Procurement.void_purchase_order(po, tenant: tenant.id, authorize?: false)

      assert voided.approval_status == :void
    end

    test "rejects already-voided POs", %{tenant: tenant} do
      po = create_test_po!(tenant)
      {:ok, voided} = Procurement.void_purchase_order(po, tenant: tenant.id, authorize?: false)

      assert {:error, _} =
               Procurement.void_purchase_order(voided, tenant: tenant.id, authorize?: false)
    end
  end

  describe "line items across status transitions" do
    test "approve preserves line items from previous version", %{tenant: tenant} do
      alias Backfill.Documents.{LinesPersistence, Versioning}

      po = create_test_po!(tenant)

      # Create an initial version with line items
      {:ok, version} =
        Versioning.create_version(po, "finance.purchase_order", tenant.id,
          payload_map: %{"id" => po.source_id, "currency" => po.currency}
        )

      lines = [
        %{
          line_number: 1,
          line_type: "line_item",
          description: "Widget A",
          amount: Decimal.new("500.00"),
          quantity: Decimal.new("5"),
          received_quantity: "3",
          billed_quantity: "1"
        },
        %{
          line_number: 2,
          line_type: "line_item",
          description: "Widget B",
          amount: Decimal.new("500.00"),
          quantity: Decimal.new("10")
        }
      ]

      LinesPersistence.persist_lines(tenant.id, po.id, version.id, lines, authorize?: false)

      # Verify lines exist before approval
      {:ok, before_lines} = LinesPersistence.load_lines_for_document(po.id, tenant.id)
      assert length(before_lines) == 2

      # Approve the PO (creates a new version)
      {:ok, _approved} =
        Procurement.approve_purchase_order(po, %{approved_by: "test@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      # Lines should still be loadable from the new latest version
      {:ok, after_lines} = LinesPersistence.load_lines_for_document(po.id, tenant.id)
      assert length(after_lines) == 2

      descriptions = Enum.map(after_lines, & &1.description) |> Enum.sort()
      assert descriptions == ["Widget A", "Widget B"]

      copied_widget = Enum.find(after_lines, &(&1.description == "Widget A"))
      assert copied_widget.dimensions["received_quantity"] == "3"
      assert copied_widget.dimensions["billed_quantity"] == "1"
    end
  end

  describe "full workflow" do
    test "draft → submit → approve → void", %{tenant: tenant} do
      po = create_test_po!(tenant)
      assert po.approval_status == :draft

      {:ok, submitted} =
        Procurement.submit_purchase_order(po, tenant: tenant.id, authorize?: false)

      assert submitted.approval_status == :pending_approval

      {:ok, approved} =
        Procurement.approve_purchase_order(submitted, %{approved_by: "approver@test.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert approved.approval_status == :approved

      {:ok, voided} =
        Procurement.void_purchase_order(approved, tenant: tenant.id, authorize?: false)

      assert voided.approval_status == :void
    end
  end
end

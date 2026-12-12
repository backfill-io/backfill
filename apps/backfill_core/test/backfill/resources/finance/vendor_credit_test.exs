# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.VendorCreditTest do
  @moduledoc """
  Unit tests for VendorCredit resource CRUD and status transition actions.
  """
  use Backfill.DataCase, async: true

  alias Backfill.Domains.Procurement
  alias Backfill.TenantsFixtures

  import Backfill.FinanceFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    %{tenant: tenant}
  end

  defp create_test_vendor_credit!(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      currency: "USD",
      credit_date: ~D[2026-01-15],
      total_amount: Decimal.new("500.00")
    }

    create_vendor_credit!(Map.merge(defaults, attrs), tenant: tenant.id, authorize?: false)
  end

  describe "create action" do
    test "creates vendor credit with required attributes", %{tenant: tenant} do
      {:ok, vc} =
        create_vendor_credit(
          %{
            tenant_id: tenant.id,
            currency: "USD",
            total_amount: Decimal.new("500.00")
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert vc.currency == "USD"
      assert Decimal.equal?(vc.total_amount, Decimal.new("500.00"))
      assert vc.source_system == "manual"
      assert vc.document_type == "finance.vendor_credit"
    end

    test "defaults approval_status to draft", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)
      assert vc.approval_status == :draft
    end

    test "defaults application_status to open", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)
      assert vc.application_status == :open
    end

    test "auto-generates source_id", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)
      assert vc.source_id =~ "manual-"
    end

    test "sets amount_remaining equal to total_amount", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)
      assert Decimal.equal?(vc.amount_remaining, Decimal.new("500.00"))
      assert Decimal.equal?(vc.amount_applied, Decimal.new("0"))
    end

    test "accepts optional fields", %{tenant: tenant} do
      vc =
        create_test_vendor_credit!(tenant, %{
          document_number: "VC-001",
          description: "Test vendor credit",
          vendor_name: "Acme Supplies",
          credit_date: ~D[2026-01-15]
        })

      assert vc.document_number == "VC-001"
      assert vc.description == "Test vendor credit"
      assert vc.vendor_name == "Acme Supplies"
      assert vc.credit_date == ~D[2026-01-15]
    end

    test "requires currency", %{tenant: tenant} do
      assert {:error, _} =
               create_vendor_credit(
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
               create_vendor_credit(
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
      vc = create_test_vendor_credit!(tenant, %{document_number: "VC-001"})

      {:ok, updated} =
        Procurement.update_vendor_credit(
          vc,
          %{document_number: "VC-002", description: "Updated"},
          tenant: tenant.id,
          authorize?: false
        )

      assert updated.document_number == "VC-002"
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
        source_id: "vc-upsert-test",
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        status: "open"
      }

      {:ok, first} = ingest_vendor_credit(attrs, tenant: tenant.id, authorize?: false)
      {:ok, second} = ingest_vendor_credit(attrs, tenant: tenant.id, authorize?: false)

      assert first.id == second.id
    end

    test "maps status string to approval_status", %{tenant: tenant, connection: connection} do
      {:ok, vc} =
        ingest_vendor_credit(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "vc-status-test",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            status: "open"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert vc.approval_status == :approved
      assert vc.application_status == :open
    end

    test "maps draft status correctly", %{tenant: tenant, connection: connection} do
      {:ok, vc} =
        ingest_vendor_credit(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "vc-draft-test",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            status: "draft"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert vc.approval_status == :draft
    end

    test "resolves vendor_id from UUID", %{tenant: tenant, connection: connection} do
      {:ok, vendor} =
        Backfill.Domains.Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "vendor_vc_uuid_test",
            name: "UUID Vendor"
          },
          tenant: tenant.id
        )

      {:ok, vc} =
        ingest_vendor_credit(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "vc-vendor-uuid",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            vendor_id: vendor.id
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert vc.vendor_id == vendor.id
    end

    test "resolves vendor_id from name", %{tenant: tenant, connection: connection} do
      {:ok, vendor} =
        Backfill.Domains.Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "vendor_vc_name_test",
            name: "Named VC Vendor"
          },
          tenant: tenant.id
        )

      {:ok, vc} =
        ingest_vendor_credit(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "vc-vendor-name",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            vendor_id: "Named VC Vendor"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert vc.vendor_id == vendor.id
    end
  end

  describe "submit_for_approval action" do
    test "transitions draft -> pending_approval", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)
      assert vc.approval_status == :draft

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      assert submitted.approval_status == :pending_approval
      assert submitted.submitted_at != nil
    end

    test "rejects non-draft vendor credits", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      assert {:error, _} =
               Procurement.submit_vendor_credit(submitted, tenant: tenant.id, authorize?: false)
    end
  end

  describe "approve action" do
    test "transitions pending_approval -> approved", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      {:ok, approved} =
        Procurement.approve_vendor_credit(submitted, %{approved_by: "test@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert approved.approval_status == :approved
      assert approved.approved_at != nil
      assert approved.approved_by == "test@example.com"
    end

    test "rejects approval when posting accounts are missing" do
      tenant = TenantsFixtures.tenant_fixture()
      vc = create_test_vendor_credit!(tenant)

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      assert {:error, error} =
               Procurement.approve_vendor_credit(submitted, %{approved_by: "test@example.com"},
                 tenant: tenant.id,
                 authorize?: false
               )

      assert Exception.message(error) =~ "Cannot post: missing account"
    end

    test "rejects non-pending vendor credits", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      assert {:error, _} =
               Procurement.approve_vendor_credit(vc, %{approved_by: "admin@example.com"},
                 tenant: tenant.id,
                 authorize?: false
               )
    end
  end

  describe "reject action" do
    test "transitions pending_approval -> rejected", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      {:ok, rejected} =
        Procurement.reject_vendor_credit(submitted, tenant: tenant.id, authorize?: false)

      assert rejected.approval_status == :rejected
    end

    test "rejects non-pending vendor credits", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      assert {:error, _} =
               Procurement.reject_vendor_credit(vc, tenant: tenant.id, authorize?: false)
    end
  end

  describe "void action" do
    test "direct void fails closed for a draft vendor credit", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      assert {:error, error} =
               Procurement.void_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      assert Exception.message(error) =~ "authenticated_gl_tombstone_context_required"

      assert Ash.get!(vc.__struct__, vc.id, tenant: tenant.id, authorize?: false).approval_status ==
               :draft
    end

    test "direct void fails closed for a pending vendor credit", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      assert {:error, error} =
               Procurement.void_vendor_credit(submitted, tenant: tenant.id, authorize?: false)

      assert Exception.message(error) =~ "authenticated_gl_tombstone_context_required"

      persisted = Ash.get!(vc.__struct__, vc.id, tenant: tenant.id, authorize?: false)
      assert persisted.approval_status == :pending_approval
    end

    test "repeated direct void attempts remain fail closed and no-state", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      for _attempt <- 1..2 do
        assert {:error, error} =
                 Procurement.void_vendor_credit(vc, tenant: tenant.id, authorize?: false)

        assert Exception.message(error) =~ "authenticated_gl_tombstone_context_required"
      end

      assert Ash.get!(vc.__struct__, vc.id, tenant: tenant.id, authorize?: false).approval_status ==
               :draft
    end
  end

  describe "update_application_balance action" do
    test "updates balance and sets partially_applied", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, updated} =
        vc
        |> Ash.Changeset.for_update(:update_application_balance, %{
          amount_applied: Decimal.new("200.00")
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      assert Decimal.equal?(updated.amount_applied, Decimal.new("200.00"))
      assert Decimal.equal?(updated.amount_remaining, Decimal.new("300.00"))
      assert updated.application_status == :partially_applied
    end

    test "sets applied when fully used", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, updated} =
        vc
        |> Ash.Changeset.for_update(:update_application_balance, %{
          amount_applied: Decimal.new("500.00")
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      assert Decimal.equal?(updated.amount_remaining, Decimal.new("0"))
      assert updated.application_status == :applied
    end

    test "sets open when nothing applied", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, updated} =
        vc
        |> Ash.Changeset.for_update(:update_application_balance, %{
          amount_applied: Decimal.new("0")
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      assert Decimal.equal?(updated.amount_remaining, Decimal.new("500.00"))
      assert updated.application_status == :open
    end
  end

  describe "full workflow" do
    test "draft -> submit -> approve -> apply balance", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)
      assert vc.approval_status == :draft
      assert vc.application_status == :open

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      assert submitted.approval_status == :pending_approval

      {:ok, approved} =
        Procurement.approve_vendor_credit(submitted, %{approved_by: "mgr@co.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert approved.approval_status == :approved

      {:ok, partially} =
        approved
        |> Ash.Changeset.for_update(:update_application_balance, %{
          amount_applied: Decimal.new("250.00")
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      assert partially.application_status == :partially_applied
      assert Decimal.equal?(partially.amount_remaining, Decimal.new("250.00"))

      {:ok, fully} =
        partially
        |> Ash.Changeset.for_update(:update_application_balance, %{
          amount_applied: Decimal.new("500.00")
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      assert fully.application_status == :applied
      assert Decimal.equal?(fully.amount_remaining, Decimal.new("0"))
    end

    test "draft -> submit -> reject", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      {:ok, submitted} =
        Procurement.submit_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      {:ok, rejected} =
        Procurement.reject_vendor_credit(submitted, tenant: tenant.id, authorize?: false)

      assert rejected.approval_status == :rejected
    end

    test "draft -> direct void is rejected without changing lifecycle state", %{tenant: tenant} do
      vc = create_test_vendor_credit!(tenant)

      assert {:error, error} =
               Procurement.void_vendor_credit(vc, tenant: tenant.id, authorize?: false)

      assert Exception.message(error) =~ "authenticated_gl_tombstone_context_required"

      assert Ash.get!(vc.__struct__, vc.id, tenant: tenant.id, authorize?: false).approval_status ==
               :draft
    end
  end
end

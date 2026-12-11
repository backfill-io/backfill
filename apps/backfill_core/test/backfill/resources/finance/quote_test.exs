# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.QuoteTest do
  @moduledoc """
  Unit tests for Quote resource CRUD and status transition actions.
  """
  use Backfill.DataCase, async: true

  alias Backfill.Domains.Procurement
  alias Backfill.TenantsFixtures

  import Backfill.FinanceFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    %{tenant: tenant}
  end

  defp create_test_quote!(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      currency: "USD",
      total_amount: Decimal.new("500.00"),
      issued_at: ~U[2026-01-15 00:00:00Z]
    }

    create_quote!(Map.merge(defaults, attrs), tenant: tenant.id, authorize?: false)
  end

  test "sending a stale draft cannot override rejection", %{tenant: tenant} do
    opts = [tenant: tenant.id, authorize?: false]
    draft = create_test_quote!(tenant)
    draft |> Procurement.submit_quote!(opts) |> Procurement.reject_quote!(opts)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Procurement.send_quote(draft, opts)

    assert %{approval_status: :rejected, status: :draft} =
             Procurement.get_canonical_quote!(draft.id, opts)
  end

  test "stale quote actions cannot overwrite customer acceptance", %{tenant: tenant} do
    opts = [tenant: tenant.id, authorize?: false]
    draft = create_test_quote!(tenant)
    open = Procurement.send_quote!(draft, opts)
    Procurement.accept_quote!(open, opts)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Procurement.expire_quote(open, opts)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Procurement.void_quote(open, opts)

    assert %{status: :accepted} = Procurement.get_canonical_quote!(draft.id, opts)
  end

  describe "create action" do
    test "creates quote with required attributes", %{tenant: tenant} do
      {:ok, quote} =
        create_quote(
          %{
            tenant_id: tenant.id,
            currency: "USD",
            total_amount: Decimal.new("500.00")
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert quote.currency == "USD"
      assert Decimal.equal?(quote.total_amount, Decimal.new("500.00"))
      assert quote.source_system == "manual"
      assert quote.document_type == "finance.quote"
    end

    test "defaults approval_status to draft", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      assert quote.approval_status == :draft
    end

    test "defaults status to draft", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      assert quote.status == :draft
    end

    test "auto-generates source_id", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      assert quote.source_id =~ "manual-"
    end

    test "accepts optional fields", %{tenant: tenant} do
      quote =
        create_test_quote!(tenant, %{
          document_number: "Q-001",
          description: "Test quote",
          customer_name: "Acme Inc",
          issued_at: ~U[2026-01-15 00:00:00.000000Z],
          expires_at: ~U[2026-02-15 00:00:00.000000Z]
        })

      assert quote.document_number == "Q-001"
      assert quote.description == "Test quote"
      assert quote.customer_name == "Acme Inc"
      assert quote.issued_at == ~U[2026-01-15 00:00:00.000000Z]
      assert quote.expires_at == ~U[2026-02-15 00:00:00.000000Z]
    end

    test "requires currency", %{tenant: tenant} do
      assert {:error, _} =
               create_quote(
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
               create_quote(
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
      quote = create_test_quote!(tenant, %{document_number: "Q-001"})

      {:ok, updated} =
        Procurement.update_quote(quote, %{document_number: "Q-002", description: "Updated"},
          tenant: tenant.id,
          authorize?: false
        )

      assert updated.document_number == "Q-002"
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
        source_id: "quote-upsert-test",
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        status: "open"
      }

      {:ok, first} = ingest_quote(attrs, tenant: tenant.id, authorize?: false)
      {:ok, second} = ingest_quote(attrs, tenant: tenant.id, authorize?: false)

      assert first.id == second.id
    end

    test "maps status string to atom", %{tenant: tenant, connection: connection} do
      {:ok, quote} =
        ingest_quote(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "q-status-test",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            status: "open"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert quote.status == :open
      assert quote.approval_status == :approved
    end

    test "maps draft status correctly", %{tenant: tenant, connection: connection} do
      {:ok, quote} =
        ingest_quote(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "q-draft-test",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            status: "draft"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert quote.status == :draft
      assert quote.approval_status == :draft
    end

    test "uses explicit approval_status when provided", %{tenant: tenant, connection: connection} do
      {:ok, quote} =
        ingest_quote(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "q-explicit-approval-test",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            status: "draft",
            approval_status: "pending_approval"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert quote.status == :draft
      assert quote.approval_status == :pending_approval
    end

    test "resolves customer_id from UUID", %{tenant: tenant, connection: connection} do
      {:ok, customer} =
        Backfill.Domains.Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "test",
              "source_id" => "cust_quote_uuid_test",
              "name" => "UUID Customer"
            }
          },
          tenant: tenant.id
        )

      {:ok, quote} =
        ingest_quote(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "q-cust-uuid",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            customer_id: customer.id
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert quote.customer_id == customer.id
    end

    test "resolves customer_id from name", %{tenant: tenant, connection: connection} do
      {:ok, customer} =
        Backfill.Domains.Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "test",
              "source_id" => "cust_quote_name_test",
              "name" => "Named Quote Customer"
            }
          },
          tenant: tenant.id
        )

      {:ok, quote} =
        ingest_quote(
          %{
            tenant_id: tenant.id,
            connection_id: connection.id,
            source_system: "test",
            source_id: "q-cust-name",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            customer_id: "Named Quote Customer"
          },
          tenant: tenant.id,
          authorize?: false
        )

      assert quote.customer_id == customer.id
    end
  end

  describe "submit_for_approval action" do
    test "transitions draft → pending_approval", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      assert quote.approval_status == :draft

      {:ok, submitted} =
        Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)

      assert submitted.approval_status == :pending_approval
      assert submitted.submitted_at != nil
    end

    test "rejects non-draft quotes", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      {:ok, submitted} = Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)

      assert {:error, _} =
               Procurement.submit_quote(submitted, tenant: tenant.id, authorize?: false)
    end
  end

  describe "approve action" do
    test "transitions pending_approval → approved", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      {:ok, submitted} = Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)

      {:ok, approved} =
        Procurement.approve_quote(submitted, %{approved_by: "test@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert approved.approval_status == :approved
      assert approved.approved_at != nil
      assert approved.approved_by == "test@example.com"
    end

    test "also accepts draft quotes (direct approval)", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      {:ok, approved} =
        Procurement.approve_quote(quote, %{approved_by: "admin@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert approved.approval_status == :approved
    end

    test "rejects already approved quotes", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      {:ok, approved} =
        Procurement.approve_quote(quote, %{approved_by: "admin@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert {:error, _} =
               Procurement.approve_quote(approved, %{approved_by: "admin@example.com"},
                 tenant: tenant.id,
                 authorize?: false
               )
    end
  end

  describe "reject action" do
    test "transitions pending_approval → rejected", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      {:ok, submitted} = Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)

      {:ok, rejected} =
        Procurement.reject_quote(submitted, tenant: tenant.id, authorize?: false)

      assert rejected.approval_status == :rejected
    end

    test "rejects non-pending quotes", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      assert {:error, _} =
               Procurement.reject_quote(quote, tenant: tenant.id, authorize?: false)
    end
  end

  describe "void action" do
    test "voids a draft quote", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      {:ok, voided} = Procurement.void_quote(quote, tenant: tenant.id, authorize?: false)

      assert voided.approval_status == :void
      assert voided.status == :void
    end

    test "voids a pending_approval quote", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      {:ok, submitted} = Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)

      {:ok, voided} = Procurement.void_quote(submitted, tenant: tenant.id, authorize?: false)

      assert voided.approval_status == :void
      assert voided.status == :void
    end

    test "rejects already voided quote", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      {:ok, voided} = Procurement.void_quote(quote, tenant: tenant.id, authorize?: false)

      assert {:error, _} =
               Procurement.void_quote(voided, tenant: tenant.id, authorize?: false)
    end
  end

  describe "send_quote action" do
    test "a fresh read cannot send an open or closed quote again", %{tenant: tenant} do
      opts = [tenant: tenant.id, authorize?: false]
      sent = tenant |> create_test_quote!() |> Procurement.send_quote!(opts)
      assert {:error, _} = Procurement.send_quote(sent, opts)

      accepted = Procurement.accept_quote!(sent, opts)
      assert {:error, _} = Procurement.send_quote(accepted, opts)
      assert %{status: :accepted} = Procurement.get_canonical_quote!(accepted.id, opts)

      expired =
        tenant
        |> create_test_quote!()
        |> Procurement.send_quote!(opts)
        |> Procurement.expire_quote!(opts)

      assert {:error, _} = Procurement.send_quote(expired, opts)
      assert %{status: :expired} = Procurement.get_canonical_quote!(expired.id, opts)
    end

    test "transitions approved quote status to open", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      {:ok, approved} =
        Procurement.approve_quote(quote, %{approved_by: "admin@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, sent} = Procurement.send_quote(approved, tenant: tenant.id, authorize?: false)

      assert sent.status == :open
      assert sent.approval_status == :approved
    end

    test "transitions draft quote to open and auto-approves", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      assert quote.approval_status == :draft

      {:ok, sent} = Procurement.send_quote(quote, tenant: tenant.id, authorize?: false)

      assert sent.status == :open
      assert sent.approval_status == :approved
    end

    test "rejects pending_approval quotes", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      {:ok, submitted} = Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)

      assert {:error, _} =
               Procurement.send_quote(submitted, tenant: tenant.id, authorize?: false)
    end
  end

  describe "accept action" do
    test "transitions open → accepted", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      {:ok, approved} =
        Procurement.approve_quote(quote, %{approved_by: "admin@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, sent} = Procurement.send_quote(approved, tenant: tenant.id, authorize?: false)

      {:ok, accepted} = Procurement.accept_quote(sent, tenant: tenant.id, authorize?: false)

      assert accepted.status == :accepted
      assert accepted.accepted_at != nil
    end

    test "rejects non-open quotes", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      assert {:error, _} =
               Procurement.accept_quote(quote, tenant: tenant.id, authorize?: false)
    end
  end

  describe "expire action" do
    test "transitions open → expired", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      {:ok, approved} =
        Procurement.approve_quote(quote, %{approved_by: "admin@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, sent} = Procurement.send_quote(approved, tenant: tenant.id, authorize?: false)

      {:ok, expired} = Procurement.expire_quote(sent, tenant: tenant.id, authorize?: false)

      assert expired.status == :expired
    end

    test "rejects non-open quotes", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      assert {:error, _} =
               Procurement.expire_quote(quote, tenant: tenant.id, authorize?: false)
    end
  end

  describe "line items across status transitions" do
    test "approve preserves line items from previous version", %{tenant: tenant} do
      alias Backfill.Documents.{LinesPersistence, Versioning}

      quote = create_test_quote!(tenant)

      # Create an initial version with line items
      {:ok, version} =
        Versioning.create_version(quote, "finance.quote", tenant.id,
          payload_map: %{"id" => quote.source_id, "currency" => quote.currency}
        )

      lines = [
        %{
          line_number: 1,
          line_type: "line_item",
          description: "Consulting",
          amount: Decimal.new("300.00"),
          quantity: Decimal.new("1")
        },
        %{
          line_number: 2,
          line_type: "line_item",
          description: "Travel",
          amount: Decimal.new("200.00"),
          quantity: Decimal.new("1")
        }
      ]

      LinesPersistence.persist_lines(tenant.id, quote.id, version.id, lines, authorize?: false)

      # Verify lines exist before approval
      {:ok, before_lines} = LinesPersistence.load_lines_for_document(quote.id, tenant.id)
      assert length(before_lines) == 2

      # Approve the quote (creates a new version)
      {:ok, _approved} =
        Procurement.approve_quote(quote, %{approved_by: "test@example.com"},
          tenant: tenant.id,
          authorize?: false
        )

      # Lines should still be loadable from the new latest version
      {:ok, after_lines} = LinesPersistence.load_lines_for_document(quote.id, tenant.id)
      assert length(after_lines) == 2

      descriptions = Enum.map(after_lines, & &1.description) |> Enum.sort()
      assert descriptions == ["Consulting", "Travel"]
    end
  end

  describe "full workflow" do
    test "draft → submit → approve → send → accept", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      assert quote.approval_status == :draft
      assert quote.status == :draft

      {:ok, submitted} = Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)
      assert submitted.approval_status == :pending_approval

      {:ok, approved} =
        Procurement.approve_quote(submitted, %{approved_by: "mgr@co.com"},
          tenant: tenant.id,
          authorize?: false
        )

      assert approved.approval_status == :approved

      {:ok, sent} = Procurement.send_quote(approved, tenant: tenant.id, authorize?: false)
      assert sent.status == :open

      {:ok, accepted} = Procurement.accept_quote(sent, tenant: tenant.id, authorize?: false)
      assert accepted.status == :accepted
      assert accepted.accepted_at != nil
    end

    test "draft → submit → approve → send → expire", %{tenant: tenant} do
      quote = create_test_quote!(tenant)

      {:ok, submitted} = Procurement.submit_quote(quote, tenant: tenant.id, authorize?: false)

      {:ok, approved} =
        Procurement.approve_quote(submitted, %{approved_by: "mgr@co.com"},
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, sent} = Procurement.send_quote(approved, tenant: tenant.id, authorize?: false)

      {:ok, expired} = Procurement.expire_quote(sent, tenant: tenant.id, authorize?: false)
      assert expired.status == :expired
    end

    test "draft → send (no approval) → accept", %{tenant: tenant} do
      quote = create_test_quote!(tenant)
      assert quote.approval_status == :draft

      {:ok, sent} = Procurement.send_quote(quote, tenant: tenant.id, authorize?: false)
      assert sent.status == :open
      assert sent.approval_status == :approved

      {:ok, accepted} = Procurement.accept_quote(sent, tenant: tenant.id, authorize?: false)
      assert accepted.status == :accepted
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.InvoiceTest do
  @moduledoc """
  Unit tests for Invoice resource CRUD, status transitions, attachments, and calculations.
  Policy tests are in invoice_policy_test.exs.
  """
  use Backfill.DataCase, async: true

  alias Backfill.Domains.Finance
  alias Backfill.TenantsFixtures

  import Backfill.FinanceFixtures

  setup do
    tenant = TenantsFixtures.tenant_fixture()
    %{tenant: tenant}
  end

  defp create_invoice!(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      source_system: "test",
      source_id: "inv-#{System.unique_integer([:positive])}",
      document_type: "finance.invoice",
      currency: "USD",
      total_amount: Decimal.new("100.00")
    }

    {:ok, invoice} =
      create_canonical_invoice(Map.merge(defaults, attrs), tenant: tenant.id)

    invoice
  end

  describe "create_canonical_invoice/2" do
    test "creates invoice with required attributes", %{tenant: tenant} do
      {:ok, invoice} =
        create_canonical_invoice(
          %{
            tenant_id: tenant.id,
            source_system: "quickbooks",
            source_id: "INV-001",
            document_type: "finance.invoice",
            currency: "USD",
            total_amount: Decimal.new("500.00")
          },
          tenant: tenant.id
        )

      assert invoice.source_system == "quickbooks"
      assert invoice.source_id == "INV-001"
      assert invoice.currency == "USD"
      assert Decimal.equal?(invoice.total_amount, Decimal.new("500.00"))
    end

    test "defaults approval_status to draft", %{tenant: tenant} do
      invoice = create_invoice!(tenant)
      assert invoice.approval_status == :draft
    end

    test "accepts explicit approval_status and payment_status", %{tenant: tenant} do
      invoice = create_invoice!(tenant, %{approval_status: :approved, payment_status: :unpaid})
      assert invoice.approval_status == :approved
      assert invoice.payment_status == :unpaid
    end

    test "requires currency", %{tenant: tenant} do
      assert {:error, _} =
               create_canonical_invoice(
                 %{
                   tenant_id: tenant.id,
                   source_system: "test",
                   source_id: "inv-no-currency",
                   document_type: "finance.invoice",
                   total_amount: Decimal.new("100.00")
                 },
                 tenant: tenant.id
               )
    end

    test "requires total_amount", %{tenant: tenant} do
      assert {:error, _} =
               create_canonical_invoice(
                 %{
                   tenant_id: tenant.id,
                   source_system: "test",
                   source_id: "inv-no-amount",
                   document_type: "finance.invoice",
                   currency: "USD"
                 },
                 tenant: tenant.id
               )
    end

    test "stores optional document_date and effective_date", %{tenant: tenant} do
      invoice =
        create_invoice!(tenant, %{
          document_date: ~D[2026-01-15],
          effective_date: ~D[2026-02-15]
        })

      assert invoice.document_date == ~D[2026-01-15]
      assert invoice.effective_date == ~D[2026-02-15]
    end
  end

  describe "get_canonical_invoice/2" do
    test "retrieves invoice by ID", %{tenant: tenant} do
      invoice = create_invoice!(tenant)
      {:ok, found} = Finance.get_canonical_invoice(invoice.id, tenant: tenant.id)
      assert found.id == invoice.id
    end

    test "returns error for non-existent ID", %{tenant: tenant} do
      assert {:error, _} =
               Finance.get_canonical_invoice(Ash.UUID.generate(), tenant: tenant.id)
    end
  end

  describe "list_canonical_invoices/1" do
    test "returns all invoices for tenant", %{tenant: tenant} do
      inv1 = create_invoice!(tenant, %{source_id: "list-1"})
      inv2 = create_invoice!(tenant, %{source_id: "list-2"})

      {:ok, invoices} = Finance.list_canonical_invoices(tenant: tenant.id)

      ids = Enum.map(invoices, & &1.id)
      assert inv1.id in ids
      assert inv2.id in ids
    end
  end

  describe "update_invoice/3" do
    test "updates accepted attributes", %{tenant: tenant} do
      invoice = create_invoice!(tenant, %{approval_status: :approved, payment_status: :unpaid})

      {:ok, updated} =
        Finance.update_invoice(invoice, %{payment_status: :paid, document_number: "DOC-123"},
          tenant: tenant.id
        )

      assert updated.payment_status == :paid
      assert updated.document_number == "DOC-123"
    end
  end

  describe "mark_paid / mark_partially_paid" do
    test "mark_invoice_paid sets payment_status to paid", %{tenant: tenant} do
      invoice = create_invoice!(tenant, %{approval_status: :approved, payment_status: :unpaid})

      {:ok, paid} = Finance.mark_invoice_paid(invoice, tenant: tenant.id)
      assert paid.payment_status == :paid
    end

    test "mark_partially_paid action sets payment_status to partially_paid", %{tenant: tenant} do
      invoice = create_invoice!(tenant, %{approval_status: :approved, payment_status: :unpaid})

      {:ok, partial} =
        invoice
        |> Ash.Changeset.for_update(:mark_partially_paid, %{})
        |> Ash.update(tenant: tenant.id)

      assert partial.payment_status == :partially_paid
    end
  end

  describe "attach_file" do
    test "a scoped PDF writer cannot update a stale draft after submission", %{tenant: tenant} do
      draft = create_invoice!(tenant, %{approval_status: :draft})

      writer =
        Backfill.Actor.for_api_client(tenant,
          api_client_id: Ecto.UUID.generate(),
          scopes: ~w(finance:read receivables:write)
        )

      opts = [tenant: tenant.id, actor: %{writer | bookkeeping_operation: :invoice_pdf}]

      assert {:ok, attached} =
               Finance.attach_invoice_file(draft, %{attachment_filename: "reviewed.pdf"}, opts)

      assert {:ok, submitted} = Finance.submit_invoice(attached, tenant: tenant.id)

      for record <- [attached, submitted] do
        assert {:error, _} =
                 Finance.attach_invoice_file(record, %{attachment_filename: "late.pdf"}, opts)
      end

      assert Ash.reload!(submitted, opts).attachment_filename == "reviewed.pdf"
    end

    test "sets attachment fields", %{tenant: tenant} do
      invoice = create_invoice!(tenant)

      {:ok, attached} =
        Finance.attach_invoice_file(
          invoice,
          %{
            attachment_url: "https://storage.example.com/file.pdf",
            attachment_filename: "invoice.pdf",
            attachment_content_type: "application/pdf",
            attachment_storage_path: "/uploads/invoice.pdf"
          },
          tenant: tenant.id
        )

      assert attached.attachment_url == "https://storage.example.com/file.pdf"
      assert attached.attachment_filename == "invoice.pdf"
      assert attached.attachment_content_type == "application/pdf"
      assert attached.attachment_storage_path == "/uploads/invoice.pdf"
    end
  end

  describe "set_generated_pdf" do
    test "sets generated_pdf_path", %{tenant: tenant} do
      invoice = create_invoice!(tenant)

      {:ok, updated} =
        Finance.set_invoice_pdf(invoice, %{generated_pdf_path: "/pdfs/gen-123.pdf"},
          tenant: tenant.id
        )

      assert updated.generated_pdf_path == "/pdfs/gen-123.pdf"
    end
  end

  describe "calculations" do
    test "has_attachment is true when attachment_storage_path is set", %{tenant: tenant} do
      invoice = create_invoice!(tenant)

      {:ok, attached} =
        Finance.attach_invoice_file(
          invoice,
          %{attachment_storage_path: "/uploads/doc.pdf"},
          tenant: tenant.id
        )

      loaded = Ash.load!(attached, [:has_attachment], tenant: tenant.id)
      assert loaded.has_attachment == true
    end

    test "has_attachment is false when no attachment", %{tenant: tenant} do
      invoice = create_invoice!(tenant)
      loaded = Ash.load!(invoice, [:has_attachment], tenant: tenant.id)
      assert loaded.has_attachment == false
    end

    test "has_pdf is true when generated_pdf_path is set", %{tenant: tenant} do
      invoice = create_invoice!(tenant)

      {:ok, with_pdf} =
        Finance.set_invoice_pdf(invoice, %{generated_pdf_path: "/pdfs/gen.pdf"},
          tenant: tenant.id
        )

      loaded = Ash.load!(with_pdf, [:has_pdf], tenant: tenant.id)
      assert loaded.has_pdf == true
    end

    test "has_pdf is false when no PDF", %{tenant: tenant} do
      invoice = create_invoice!(tenant)
      loaded = Ash.load!(invoice, [:has_pdf], tenant: tenant.id)
      assert loaded.has_pdf == false
    end
  end

  describe "ingest_canonical_invoice/2" do
    test "creates invoice from canonical map", %{tenant: tenant} do
      {:ok, invoice} =
        ingest_canonical_invoice(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "stripe",
              "source_id" => "in_abc123",
              "currency" => "USD",
              "total_amount" => "250.00",
              "approval_status" => "approved",
              "payment_status" => "unpaid",
              "issued_at" => DateTime.utc_now() |> DateTime.to_iso8601()
            }
          },
          tenant: tenant.id
        )

      assert invoice.source_system == "stripe"
      assert invoice.source_id == "in_abc123"
      assert Decimal.equal?(invoice.total_amount, Decimal.new("250.00"))
    end

    test "preserves authoritative invoice input breakdowns", %{tenant: tenant} do
      {:ok, invoice} =
        ingest_canonical_invoice(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "stripe",
              "source_id" => "in_breakdowns",
              "currency" => "USD",
              "total_amount" => "250.00",
              "tax_behavior" => "exclusive",
              "discount_details" => [
                %{"discount_id" => "disc_123", "amount" => "10.00"}
              ],
              "shipping_details" => %{"method" => "ground", "carrier" => "UPS"},
              "billing_address" => %{"line1" => "100 Billing St", "city" => "Austin"},
              "shipping_address" => %{"line1" => "200 Shipping St", "city" => "Dallas"},
              "ship_method" => "ground"
            }
          },
          tenant: tenant.id
        )

      assert invoice.tax_behavior == "exclusive"
      assert invoice.discount_details == [%{"discount_id" => "disc_123", "amount" => "10.00"}]
      assert invoice.shipping_details == %{"method" => "ground", "carrier" => "UPS"}
      assert invoice.billing_address == %{"line1" => "100 Billing St", "city" => "Austin"}
      assert invoice.shipping_address == %{"line1" => "200 Shipping St", "city" => "Dallas"}
      assert invoice.ship_method == "ground"
    end

    test "uses explicit approval_status and accounting dates from canonical map", %{
      tenant: tenant
    } do
      {:ok, invoice} =
        ingest_canonical_invoice(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "stripe",
              "source_id" => "in_dates",
              "currency" => "USD",
              "total_amount" => "250.00",
              "status" => "paid",
              "approval_status" => "draft",
              "issued_at" => "2026-04-01T00:00:00Z",
              "due_at" => "2026-05-01T00:00:00Z",
              "document_date" => "2026-04-10",
              "effective_date" => "2026-04-15"
            }
          },
          tenant: tenant.id
        )

      assert invoice.approval_status == :draft
      assert invoice.payment_status == :paid
      assert invoice.document_date == ~D[2026-04-10]
      assert invoice.effective_date == ~D[2026-04-15]
    end

    test "defaults effective_date from document_date instead of due_at", %{tenant: tenant} do
      {:ok, invoice} =
        ingest_canonical_invoice(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "stripe",
              "source_id" => "in_default_dates",
              "currency" => "USD",
              "total_amount" => "250.00",
              "issued_at" => "2026-04-01T00:00:00Z",
              "due_at" => "2026-05-01T00:00:00Z",
              "document_date" => "2026-04-10"
            }
          },
          tenant: tenant.id
        )

      assert invoice.document_date == ~D[2026-04-10]
      assert invoice.effective_date == ~D[2026-04-10]
    end

    test "upserts on source_identity", %{tenant: tenant} do
      connection = create_connection!(tenant)

      canonical = %{
        "connection_id" => connection.id,
        "source_system" => "stripe",
        "source_id" => "in_upsert1",
        "currency" => "USD",
        "total_amount" => "100.00",
        "approval_status" => "approved",
        "payment_status" => "unpaid"
      }

      {:ok, first} =
        ingest_canonical_invoice(
          %{tenant_id: tenant.id, canonical: canonical},
          tenant: tenant.id
        )

      updated_canonical = Map.put(canonical, "total_amount", "200.00")

      {:ok, second} =
        ingest_canonical_invoice(
          %{tenant_id: tenant.id, canonical: updated_canonical},
          tenant: tenant.id
        )

      assert first.id == second.id
      assert Decimal.equal?(second.total_amount, Decimal.new("200.00"))
    end

    test "resolves customer_id from customer_name", %{tenant: tenant} do
      # Create a customer first
      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "test",
              "source_id" => "cust-resolve",
              "name" => "Acme Corp"
            }
          },
          tenant: tenant.id
        )

      # Ingest invoice with customer_name
      {:ok, invoice} =
        ingest_canonical_invoice(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "test",
              "source_id" => "inv-with-cust-name",
              "currency" => "USD",
              "total_amount" => "300.00",
              "customer_name" => "Acme Corp"
            }
          },
          tenant: tenant.id
        )

      assert invoice.customer_id == customer.id
    end
  end

  defp create_connection!(tenant) do
    {:ok, connection} =
      Backfill.Resources.TenantConnection
      |> Ash.Changeset.for_create(:create, %{
        connector: "test",
        connection_id: "conn-#{System.unique_integer([:positive])}",
        label: "Test Connection"
      })
      |> Ash.create(tenant: tenant.id)

    connection
  end

  describe "tenant isolation" do
    test "invoices from one tenant are not visible to another", %{tenant: tenant} do
      create_invoice!(tenant, %{source_id: "iso-inv"})

      tenant2 = TenantsFixtures.tenant_fixture()
      {:ok, t2_invoices} = Finance.list_canonical_invoices(tenant: tenant2.id)

      refute Enum.any?(t2_invoices, &(&1.source_id == "iso-inv"))
    end
  end
end

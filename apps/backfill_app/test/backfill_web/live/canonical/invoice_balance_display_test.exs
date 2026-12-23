# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceBalanceDisplayTest do
  @moduledoc """
  LiveView tests for invoice detail pane balance display,
  Record Payment button prefill, and payment_status badges.
  """
  use BackfillWeb.ConnCase

  import Backfill.FinanceFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger, Procurement}
  alias Backfill.Finance.PaymentService
  alias Backfill.Inbound.Finance.CreditMemoWorkflow
  alias BackfillWeb.Canonical.InvoiceLive.Views

  setup [:register_and_log_in_user]

  @accounting_date ~D[2026-04-01]
  @recorded_at ~U[2026-04-01 10:00:00Z]

  # ── Fixtures ──────────────────────────────────────────────────────────

  defp create_unpaid_invoice(%{tenant: tenant}) do
    customer = create_customer!(tenant)

    {:ok, invoice} =
      create_canonical_invoice(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "inv-disp-#{System.unique_integer([:positive])}",
          document_type: "invoice",
          document_number: "INV-DISP-001",
          customer_id: customer.id,
          approval_status: :approved,
          payment_status: :unpaid,
          currency: "USD",
          total_amount: Decimal.new("500.00"),
          balance_due: Decimal.new("500.00"),
          amount_paid: Decimal.new("0"),
          document_date: @accounting_date,
          effective_date: @accounting_date,
          recorded_at: @recorded_at
        },
        tenant: tenant.id
      )

    {:ok, invoice: invoice, customer: customer}
  end

  defp create_customer!(tenant) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "cust-disp-#{System.unique_integer([:positive])}",
            "name" => "Display Test Customer"
          }
        },
        tenant: tenant.id
      )

    customer
  end

  defp apply_credit_memo!(tenant, actor, customer, invoice, total_amount) do
    account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "cm-display-account-#{Ecto.UUID.generate()}",
          name: "Credit memo display revenue",
          type: "revenue",
          sub_type: "sales",
          active: true
        },
        tenant: tenant.id
      )

    {:ok, _invoice_version} =
      Versioning.create_version(invoice, "invoice", tenant.id,
        payload_map: %{
          "source_id" => invoice.source_id,
          "source_system" => invoice.source_system,
          "connection_id" => invoice.connection_id,
          "document_number" => invoice.document_number,
          "customer_id" => invoice.customer_id,
          "approval_status" => to_string(invoice.approval_status),
          "payment_status" => to_string(invoice.payment_status),
          "status" => to_string(invoice.approval_status),
          "currency" => invoice.currency,
          "total_amount" => Decimal.to_string(invoice.total_amount),
          "balance_due" => Decimal.to_string(invoice.balance_due),
          "amount_paid" => Decimal.to_string(invoice.amount_paid),
          "document_date" => Date.to_iso8601(invoice.document_date),
          "lines" => [],
          "metadata" => %{}
        }
      )

    amount = Decimal.to_string(total_amount)
    create_key = "cm-display-#{Ecto.UUID.generate()}"
    line_key = Ecto.UUID.generate()

    assert {:ok, %{document_id: credit_memo_id}} =
             CreditMemoWorkflow.process(
               tenant,
               %{
                 "document_number" => create_key,
                 "customer_id" => customer.id,
                 "status" => "open",
                 "approval_status" => "approved",
                 "currency" => "USD",
                 "total_amount" => amount,
                 "subtotal" => amount,
                 "tax_amount" => "0",
                 "discount_amount" => "0",
                 "document_date" => Date.to_iso8601(@accounting_date),
                 "effective_date" => Date.to_iso8601(@accounting_date),
                 "issued_at" => DateTime.to_iso8601(@recorded_at),
                 "lines" => [
                   %{
                     "line_key" => line_key,
                     "line_ref" => line_key,
                     "line_type" => "product",
                     "description" => "Invoice display credit",
                     "amount" => amount,
                     "quantity" => "1",
                     "unit_amount" => amount,
                     "account_id" => account.id,
                     "dimensions" => %{},
                     "metadata" => %{}
                   }
                 ],
                 "metadata" => %{}
               },
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :create,
                 idempotency_key: create_key,
                 correlation_id: create_key,
                 executor_id: "InvoiceBalanceDisplayTest:create"
               ],
               quarantine?: false
             )

    credit_memo =
      Procurement.get_canonical_credit_memo!(credit_memo_id,
        tenant: tenant.id,
        actor: actor
      )

    apply_key = "cm-display-apply-#{Ecto.UUID.generate()}"

    assert {:ok, _credit_memo} =
             CreditMemoWorkflow.apply_credit(
               tenant,
               credit_memo,
               %{invoice.id => total_amount},
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :apply,
                 target_document_id: credit_memo.id,
                 idempotency_scope: "credit_memo:ui:application",
                 idempotency_key: apply_key,
                 correlation_id: apply_key,
                 executor_id: "InvoiceBalanceDisplayTest:apply"
               ]
             )
  end

  test "invoice details preserve missing and explicit rates without deriving them from amounts" do
    lines = [
      %{"quantity" => "2", "amount" => "100"},
      %{"quantity" => "1", "unit_amount" => "0", "amount" => "100"},
      %{"quantity" => "2", "unit_amount" => "75", "amount" => "100"},
      %{"quantity" => "1", "unit_amount" => "0", "amount" => "0"}
    ]

    assert Views.detail_line_items(lines) == lines
  end

  test "an unknown remaining balance does not hide a recorded payment", %{
    conn: conn,
    tenant: tenant
  } do
    invoice =
      create_canonical_invoice!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "inv-uncollectible-#{Ecto.UUID.generate()}",
          document_type: "invoice",
          document_number: "INV-UNCOLLECTIBLE",
          approval_status: :approved,
          payment_status: :uncollectible,
          currency: "USD",
          total_amount: Decimal.new("120"),
          amount_paid: Decimal.new("50"),
          document_date: @accounting_date,
          effective_date: @accounting_date,
          recorded_at: @recorded_at
        },
        tenant: tenant.id
      )

    {:ok, detail, _html} = live(conn, ~p"/invoices/#{invoice.id}")
    assert has_element?(detail, "#invoice-summary-paid-row", "$50.00")
    refute has_element?(detail, "#invoice-summary-balance-due-row")
  end

  test "amount-only imports show the open balance in the list and detail", %{
    conn: conn,
    tenant: tenant
  } do
    invoice =
      create_canonical_invoice!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "inv-import-#{Ecto.UUID.generate()}",
          document_type: "invoice",
          document_number: "INV-IMPORT",
          approval_status: :approved,
          payment_status: :unpaid,
          currency: "USD",
          total_amount: Decimal.new("150"),
          document_date: @accounting_date,
          effective_date: @accounting_date,
          recorded_at: @recorded_at
        },
        tenant: tenant.id
      )

    assert is_nil(invoice.balance_due)

    assert {:ok, _version} =
             Versioning.create_version(invoice, "invoice", tenant.id,
               payload_map: %{
                 "source_id" => invoice.source_id,
                 "source_system" => invoice.source_system,
                 "currency" => invoice.currency,
                 "total_amount" => "150",
                 "lines" => [
                   %{
                     "description" => "Item A",
                     "quantity" => "1",
                     "unit_amount" => "0",
                     "amount" => "100"
                   },
                   %{"description" => "Item B", "quantity" => "2", "amount" => "50"}
                 ]
               }
             )

    {:ok, index, _html} = live(conn, ~p"/invoices?cols=document_number,balance_due")
    assert has_element?(index, "#invoice-#{invoice.id}-balance_due", "$150.00")

    {:ok, detail, _html} = live(conn, ~p"/invoices/#{invoice.id}")
    assert has_element?(detail, "#invoice-summary-balance-due-row", "$150.00")
  end

  # ── Balance display in detail pane ─────────────────────────────────────

  describe "invoice balance display in detail pane" do
    setup [:create_unpaid_invoice]

    test "shows Balance Due without a Paid row for unpaid invoices", %{
      conn: conn,
      invoice: invoice
    } do
      {:ok, view, _html} = live(conn, ~p"/invoices/#{invoice.id}")

      refute has_element?(view, "#invoice-summary-paid-row")
      assert has_element?(view, "#invoice-summary-balance-due-row", "$500.00")
    end

    test "shows Paid and Balance Due after partial credit", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice,
      customer: customer
    } do
      # Apply $200 credit
      apply_credit_memo!(tenant, conn.assigns.actor, customer, invoice, Decimal.new("200.00"))

      {:ok, _view, html} = live(conn, ~p"/invoices/#{invoice.id}")

      # Summary panel should show Paid and Balance Due
      assert html =~ ~s(id="invoice-summary-paid-row")
      assert html =~ ~s(id="invoice-summary-balance-due-row")
      assert html =~ "200"
      assert html =~ "300"
    end

    test "shows Paid and Balance Due after partial payment", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      # Apply $150 payment
      {:ok, _payment} =
        PaymentService.record_payment(
          tenant,
          %{
            amount: Decimal.new("150.00"),
            payment_method: "check",
            occurred_at: @recorded_at
          },
          %{invoice.source_id => Decimal.new("150.00")}
        )

      {:ok, _view, html} = live(conn, ~p"/invoices/#{invoice.id}")

      assert html =~ ~s(id="invoice-summary-paid-row")
      assert html =~ ~s(id="invoice-summary-balance-due-row")
      assert html =~ "150"
      assert html =~ "350"
    end

    test "shows Balance Due in summary when amount_paid > 0", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      # Apply $100 payment so amount_paid > 0
      {:ok, _payment} =
        PaymentService.record_payment(
          tenant,
          %{
            amount: Decimal.new("100.00"),
            payment_method: "check",
            occurred_at: @recorded_at
          },
          %{invoice.source_id => Decimal.new("100.00")}
        )

      {:ok, _view, html} = live(conn, ~p"/invoices/#{invoice.id}")

      # Summary panel shows the remaining balance after partial payment.
      assert html =~ ~s(id="invoice-summary-balance-due-row")
      assert html =~ "400"
    end
  end

  # ── Record Payment prefill ─────────────────────────────────────────────

  describe "Record Payment prefill uses balance_due" do
    setup [:create_unpaid_invoice]

    test "prefills payment with full balance for unpaid invoice", %{
      conn: conn,
      invoice: invoice
    } do
      {:ok, _view, html} =
        live(conn, ~p"/payments/new?#{%{invoice_id: invoice.id}}")

      # Payment form should be prefilled with full invoice amount
      assert html =~ "500"
    end

    test "prefills payment with remaining balance after credit", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice,
      customer: customer
    } do
      # Apply $200 credit
      apply_credit_memo!(tenant, conn.assigns.actor, customer, invoice, Decimal.new("200.00"))

      {:ok, _view, html} =
        live(conn, ~p"/payments/new?#{%{invoice_id: invoice.id}}")

      # Should prefill with remaining $300 balance
      assert html =~ "300"
    end

    test "hides Record Payment button on fully paid invoice", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      # Fully pay the invoice
      {:ok, _payment} =
        PaymentService.record_payment(
          tenant,
          %{
            amount: Decimal.new("500.00"),
            payment_method: "wire",
            occurred_at: @recorded_at
          },
          %{invoice.source_id => Decimal.new("500.00")}
        )

      {:ok, _view, html} = live(conn, ~p"/invoices/#{invoice.id}")

      # Record Payment button should not appear
      refute html =~ "Record Payment"
    end
  end

  # ── Payment status reflected in UI ───────────────────────────────────

  describe "payment_status reflected in UI" do
    setup [:create_unpaid_invoice]

    test "partially paid invoice shows Paid and Balance Due in summary", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      {:ok, _payment} =
        PaymentService.record_payment(
          tenant,
          %{
            amount: Decimal.new("200.00"),
            payment_method: "check",
            occurred_at: @recorded_at
          },
          %{invoice.source_id => Decimal.new("200.00")}
        )

      {:ok, _view, html} = live(conn, ~p"/invoices/#{invoice.id}")

      # Summary panel shows Paid row and Balance Due row
      assert html =~ ~s(id="invoice-summary-paid-row")
      assert html =~ ~s(id="invoice-summary-balance-due-row")
      assert html =~ "200"
      assert html =~ "300"
    end

    test "fully paid invoice shows Paid amount and hides Record Payment", %{
      conn: conn,
      tenant: tenant,
      invoice: invoice
    } do
      {:ok, _payment} =
        PaymentService.record_payment(
          tenant,
          %{
            amount: Decimal.new("500.00"),
            payment_method: "wire",
            occurred_at: @recorded_at
          },
          %{invoice.source_id => Decimal.new("500.00")}
        )

      {:ok, _view, html} = live(conn, ~p"/invoices/#{invoice.id}")

      # Paid amount shown in summary
      assert html =~ ~s(id="invoice-summary-paid-row")
      # Record Payment button should be hidden for fully paid invoices
      refute html =~ "Record Payment"
    end
  end
end

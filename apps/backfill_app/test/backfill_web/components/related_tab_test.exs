# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.RelatedTabTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias BackfillWeb.Components.RelatedTab

  describe "render/1" do
    test "renders nothing when no related documents" do
      html =
        render_component(&RelatedTab.render/1,
          related: [],
          document_id: "test-doc-id",
          document_type: "invoice"
        )

      refute html =~ "Related"
      refute html =~ "No related documents"
    end

    test "renders no relationship for a withdrawn settlement edge" do
      html =
        render_component(&RelatedTab.render/1,
          related: [
            %{
              source_document_id: "payment-withdrawn",
              source_document_type: "payment",
              target_document_id: "invoice-123",
              target_document_type: "invoice",
              edge_type: :settles,
              metadata: %{"application_status" => "withdrawn", "amount" => "25"}
            }
          ],
          document_id: "invoice-123",
          document_type: "invoice"
        )

      refute html =~ "Related"
      refute html =~ "settled by"
      refute html =~ "payment-withdrawn"
    end

    test "legacy vendor credit applications distinguish the applied amount from the bill total" do
      edge = %{
        source_document_id: "credit",
        source_document_type: "vendor_credit",
        target_document_id: "bill",
        target_document_type: "vendor_bill",
        edge_type: :refunds,
        metadata: %{"amount" => "15"},
        summary: %{document_number: "BILL-1", currency: "USD", total_amount: Decimal.new(100)}
      }

      html =
        render_component(&RelatedTab.render/1,
          related: [edge],
          document_id: "credit",
          document_type: "vendor_credit"
        )

      assert html =~ "Credit applied to"
      assert html =~ "$15.00 applied"
      assert html =~ "$100.00 total"
    end

    test "renders related payment from invoice" do
      edges = [
        %{
          source_document_id: "invoice-123",
          source_document_type: "invoice",
          target_document_id: "payment-456",
          target_document_type: "payment",
          edge_type: "settles"
        }
      ]

      html =
        render_component(&RelatedTab.render/1,
          related: edges,
          document_id: "invoice-123",
          document_type: "invoice"
        )

      assert html =~ "Payment"
      assert html =~ "Applied to this invoice"
      assert html =~ "payment-4"
    end

    test "renders the invoice a payment was applied to" do
      edges = [
        %{
          source_document_id: "invoice-123",
          source_document_type: "invoice",
          target_document_id: "payment-456",
          target_document_type: "payment",
          edge_type: "settles"
        }
      ]

      html =
        render_component(&RelatedTab.render/1,
          related: edges,
          document_id: "payment-456",
          document_type: "payment"
        )

      assert html =~ "Invoice"
      assert html =~ "Payment applied to"
      assert html =~ "invoice-1"
    end

    test "uses business references as labels and canonical IDs as destinations" do
      for {type, path, summary, expected} <- [
            {"bill_payment", "bill-payments", %{payment_number: "BP-12"}, "BP-12"},
            {"payment", "payments", %{reference_number: "WIRE-42"}, "WIRE-42"},
            {"sales_receipt", "sales-receipts", %{receipt_number: "SR-12"}, "SR-12"},
            {"refund_receipt", "refund-receipts", %{document_number: "RR-5"}, "RR-5"}
          ] do
        id = Ecto.UUID.generate()

        edge = %{
          source_document_id: "parent",
          source_document_type: "invoice",
          target_document_id: id,
          target_document_type: type,
          edge_type: :relates_to,
          summary: Map.put(summary, :source_id, "provider-123")
        }

        html =
          render_component(&RelatedTab.render/1,
            related: [edge],
            document_id: "parent",
            document_type: "invoice"
          )

        assert html =~ expected
        assert html =~ ~s(href="/#{path}/#{id}")
        refute html =~ "provider-123"
      end
    end

    test "renders link for supported document types" do
      edges = [
        %{
          source_document_id: "expense-123",
          source_document_type: "expense",
          target_document_id: "vendor-bill-456",
          target_document_type: "vendor_bill",
          edge_type: "references"
        }
      ]

      html =
        render_component(&RelatedTab.render/1,
          related: edges,
          document_id: "expense-123",
          document_type: "expense"
        )

      assert html =~ "Vendor Bill"
      assert html =~ "vendor-bills/vendor-bill-456"
    end

    test "renders multiple related documents" do
      edges = [
        %{
          source_document_id: "invoice-123",
          source_document_type: "invoice",
          target_document_id: "payment-1",
          target_document_type: "payment",
          edge_type: "settles"
        },
        %{
          source_document_id: "invoice-123",
          source_document_type: "invoice",
          target_document_id: "payment-2",
          target_document_type: "payment",
          edge_type: "settles"
        }
      ]

      html =
        render_component(&RelatedTab.render/1,
          related: edges,
          document_id: "invoice-123",
          document_type: "invoice"
        )

      assert html =~ "payment-1"
      assert html =~ "payment-2"
    end

    test "humanizes document types correctly" do
      test_cases = [
        {"payment", "Payment"},
        {"invoice", "Invoice"},
        {"expense", "Expense"},
        {"vendor_bill", "Vendor Bill"},
        {"bill_payment", "Bill Payment"},
        {"credit_memo", "Credit Memo"}
      ]

      for {doc_type, expected_label} <- test_cases do
        edges = [
          %{
            source_document_id: "test-123",
            source_document_type: "invoice",
            target_document_id: "target-456",
            target_document_type: doc_type,
            edge_type: "relates_to"
          }
        ]

        html =
          render_component(&RelatedTab.render/1,
            related: edges,
            document_id: "test-123",
            document_type: "invoice"
          )

        assert html =~ expected_label
      end
    end
  end
end

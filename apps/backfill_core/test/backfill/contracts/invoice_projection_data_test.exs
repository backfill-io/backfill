# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.InvoiceProjectionDataTest do
  use ExUnit.Case, async: true

  alias Backfill.Contracts.Surface.InvoiceProjectionData

  test "list rows use the version due date ahead of the persisted date" do
    invoice = Map.new(InvoiceProjectionData.list_attributes(), &{&1, nil})
    invoice = %{invoice | due_date: ~D[2026-05-16], effective_date: ~D[2026-05-01]}

    assert %{"due_date" => "2026-05-16"} = InvoiceProjectionData.list_row(invoice)

    assert %{"due_date" => "2026-05-16"} =
             InvoiceProjectionData.list_row(invoice, payload: %{"due_at" => ""})

    assert %{"due_date" => "2026-05-20"} =
             InvoiceProjectionData.list_row(invoice, payload: %{"due_at" => ~D[2026-05-20]})
  end

  test "lightweight list dates preserve the projection's due date fallbacks" do
    invoice = %{due_date: ~D[2026-05-16], effective_date: ~D[2026-05-01]}
    assert InvoiceProjectionData.due_at(invoice, ~D[2026-05-20]) == ~D[2026-05-20]
    assert InvoiceProjectionData.due_at(invoice, nil) == ~D[2026-05-16]
    assert InvoiceProjectionData.due_at(%{invoice | due_date: nil}, nil) == ~D[2026-05-01]
  end

  test "projects payment due date and balance due from canonical list sources" do
    projection =
      InvoiceProjectionData.from_document(
        %{
          id: "inv_due",
          source_id: "inv_due",
          source_system: "api",
          connection_id: "conn_due",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          balance_due: Decimal.new("25.00"),
          effective_date: ~D[2026-05-01],
          approval_status: :approved,
          metadata: %{},
          document_lines: []
        },
        payload: %{"due_at" => ~U[2026-05-16 00:00:00Z]}
      )

    assert projection["due_at"] == ~U[2026-05-16 00:00:00Z]
    assert projection["balance_due"] == Decimal.new("25.00")
  end

  test "falls back to total_amount when invoice resource rollups are missing" do
    projection =
      InvoiceProjectionData.from_document(%{
        id: "inv_1",
        source_id: "inv_1",
        source_system: "api",
        connection_id: "conn_1",
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        approval_status: :draft,
        metadata: %{},
        document_lines: []
      })

    assert projection["subtotal"] == Decimal.new("100.00")
    assert projection["tax_amount"] == Decimal.new("0")
    assert projection["discount_amount"] == Decimal.new("0")
    refute Map.has_key?(projection, "totals")
  end

  test "ignores legacy payload totals when invoice resource rollups are missing" do
    projection =
      InvoiceProjectionData.from_document(
        %{
          id: "inv_legacy_totals",
          source_id: "inv_legacy_totals",
          source_system: "api",
          connection_id: "conn_legacy_totals",
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          approval_status: :draft,
          metadata: %{},
          document_lines: []
        },
        payload: %{
          "totals" => %{
            "subtotal" => "1.00",
            "tax" => "2.00",
            "discount" => "3.00",
            "total" => "4.00"
          }
        }
      )

    assert projection["total_amount"] == Decimal.new("100.00")
    assert projection["subtotal"] == Decimal.new("100.00")
    assert projection["tax_amount"] == Decimal.new("0")
    assert projection["discount_amount"] == Decimal.new("0")
    refute Map.has_key?(projection, "totals")
  end

  test "derives rollups from lines when invoice resource rollups are missing" do
    projection =
      InvoiceProjectionData.from_document(%{
        id: "inv_2",
        source_id: "inv_2",
        source_system: "api",
        connection_id: "conn_2",
        currency: "USD",
        total_amount: Decimal.new("115.00"),
        approval_status: :draft,
        metadata: %{},
        document_lines: [
          %{
            line_number: 1,
            line_type: :service,
            description: "Consulting",
            amount: Decimal.new("100.00"),
            quantity: Decimal.new("1"),
            dimensions: %{}
          },
          %{
            line_number: 2,
            line_type: :discount,
            description: "Discount",
            amount: Decimal.new("5.00"),
            quantity: Decimal.new("1"),
            dimensions: %{}
          },
          %{
            line_number: 3,
            line_type: :tax,
            description: "Tax",
            amount: Decimal.new("20.00"),
            quantity: Decimal.new("1"),
            dimensions: %{}
          }
        ]
      })

    assert projection["subtotal"] == Decimal.new("100.00")
    assert projection["tax_amount"] == Decimal.new("20.00")
    assert projection["discount_amount"] == Decimal.new("5.00")
  end

  test "projects native tax fields from document line dimensions" do
    projection =
      InvoiceProjectionData.from_document(%{
        id: "inv_tax",
        source_id: "inv_tax",
        source_system: "api",
        connection_id: "conn_tax",
        currency: "USD",
        total_amount: Decimal.new("108.25"),
        approval_status: :draft,
        metadata: %{},
        document_lines: [
          %{
            line_number: 1,
            line_type: :service,
            description: "Taxable service",
            amount: Decimal.new("100.00"),
            quantity: Decimal.new("1"),
            dimensions: %{
              "tax_code" => "CA_STANDARD",
              "tax_amount" => "8.25",
              "taxable_amount" => "100.00",
              "tax_rate" => "0.0825",
              "tax_status" => "taxable",
              "tax_exempt_reason" => nil,
              "amount_includes_tax" => false
            }
          }
        ]
      })

    [line] = projection["lines"]
    assert line["tax_code"] == "CA_STANDARD"
    assert line["tax_amount"] == "8.25"
    assert line["taxable_amount"] == "100.00"
    assert line["tax_rate"] == "0.0825"
    assert line["tax_status"] == "taxable"
    assert line["tax_exempt_reason"] == nil
    assert line["amount_includes_tax"] == false
  end

  test "prefers calculation totals from payload metadata when invoice resource rollups are missing" do
    projection =
      InvoiceProjectionData.from_document(
        %{
          id: "inv_3",
          source_id: "inv_3",
          source_system: "api",
          connection_id: "conn_3",
          currency: "USD",
          total_amount: Decimal.new("117.00"),
          approval_status: :draft,
          metadata: %{},
          document_lines: []
        },
        payload: %{
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "subtotal" => "100.00",
                "tax" => "20.00",
                "discount" => "3.00",
                "total" => "117.00",
                "currency" => "USD"
              }
            }
          }
        }
      )

    assert projection["subtotal"] == Decimal.new("100.00")
    assert projection["tax_amount"] == Decimal.new("20.00")
    assert projection["discount_amount"] == Decimal.new("3.00")
  end
end

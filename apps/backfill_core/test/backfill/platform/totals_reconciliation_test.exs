# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.TotalsReconciliationTest do
  use Backfill.DataCase, async: true

  import Backfill.FinanceFixtures

  alias Backfill.Platform.TotalsReconciliation
  alias Backfill.Resources.{CanonicalVersion, DocumentLine}
  alias Backfill.TenantsFixtures

  test "classifies rows within tolerance when totals only differ by a cent" do
    row =
      TotalsReconciliation.classify_entry(%{
        document_type: :invoice,
        document_id: "doc-1",
        currency: "USD",
        compatibility_totals: %{
          "subtotal" => "100.00",
          "tax" => "5.00",
          "discounts" => "0.00",
          "total" => "105.00"
        },
        resource_totals: %{
          "subtotal" => "100.00",
          "tax" => "5.00",
          "discounts" => "0.00",
          "total" => "105.01"
        },
        calculation_totals: nil
      })

    assert row.classification == :within_tolerance
  end

  test "classifies rows as needs_review when calculation currency mismatches document currency" do
    row =
      TotalsReconciliation.classify_entry(%{
        document_type: :invoice,
        document_id: "doc-2",
        currency: "USD",
        compatibility_totals: %{
          "subtotal" => "100.00",
          "tax" => "0.00",
          "discounts" => "0.00",
          "total" => "100.00"
        },
        resource_totals: %{
          "subtotal" => "100.00",
          "tax" => "0.00",
          "discounts" => "0.00",
          "total" => "100.00"
        },
        calculation_totals: %{
          "currency" => "EUR",
          "subtotal" => "100.00",
          "discount" => "0.00",
          "shipping" => "0.00",
          "tax" => "0.00",
          "fee" => "0.00",
          "duty" => "0.00",
          "withholding" => "0.00",
          "rounding" => "0.00",
          "total" => "100.00"
        }
      })

    assert row.classification == :needs_review
  end

  test "classifies rows as identity_broken when non-legacy calculator components break the legacy sum identity" do
    row =
      TotalsReconciliation.classify_entry(%{
        document_type: :invoice,
        document_id: "doc-3",
        currency: "USD",
        compatibility_totals: %{
          subtotal: "100.00",
          tax: "5.00",
          discounts: "0.00",
          total: "104.00"
        },
        resource_totals: nil,
        calculation_totals: %{
          currency: "USD",
          subtotal: "100.00",
          discount: "0.00",
          shipping: "0.00",
          tax: "5.00",
          fee: "0.00",
          duty: "0.00",
          withholding: "0.00",
          rounding: "-1.00",
          total: "104.00"
        }
      })

    assert row.classification == :identity_broken
    assert row.identity_broken
  end

  test "classifies compatibility-only invoice rows as match when legacy totals are complete" do
    row =
      TotalsReconciliation.classify_entry(%{
        document_type: :invoice,
        document_id: "doc-compat-only",
        currency: "USD",
        compatibility_totals: %{
          "subtotal" => "100.00",
          "tax" => "5.00",
          "discounts" => "0.00",
          "total" => "105.00"
        },
        resource_totals: nil,
        calculation_totals: nil
      })

    assert row.classification == :match
    assert row.comparisons == []
  end

  test "keeps suspicious compatibility-only invoice totals in needs_review" do
    row =
      TotalsReconciliation.classify_entry(%{
        document_type: :invoice,
        document_id: "doc-compat-suspicious",
        currency: "USD",
        compatibility_totals: %{
          "subtotal" => "0.00",
          "tax" => "1881.25",
          "discounts" => "0.00",
          "total" => "1881.25"
        },
        resource_totals: nil,
        calculation_totals: nil
      })

    assert row.classification == :needs_review
    assert row.comparisons == []
  end

  test "builds trusted expense resource totals from amount and tax fallback" do
    tenant = TenantsFixtures.tenant_fixture()

    expense =
      create_expense!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "exp-reconcile",
          amount: Decimal.new("108.00"),
          tax_amount: Decimal.new("8.00"),
          expense_date: ~D[2026-04-19],
          currency: "USD",
          description: "Expense fallback"
        },
        tenant: tenant.id
      )

    report = TotalsReconciliation.report(tenant.id, document_types: [:expense])

    assert report.counts.total == 1
    assert report.counts.match == 1

    expense_row = Enum.find(report.rows, &(&1.document_id == expense.id))
    assert expense_row.classification == :match
    assert expense_row.compatibility_totals == nil
    assert expense_row.calculation_totals == nil
    assert expense_row.resource_totals.subtotal == Decimal.new("100.00")
    assert expense_row.resource_totals.tax == Decimal.new("8.00")
    assert expense_row.resource_totals.discounts == Decimal.new("0")
    assert expense_row.resource_totals.total == Decimal.new("108.00")
  end

  test "builds a tenant reconciliation baseline for invoices and sales receipts" do
    tenant = TenantsFixtures.tenant_fixture()

    invoice =
      ingest_canonical_invoice!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_id" => "inv-reconcile",
            "source_system" => "manual",
            "document_number" => "INV-001",
            "currency" => "USD",
            "total_amount" => Decimal.new("105.00"),
            "subtotal" => Decimal.new("100.00"),
            "tax_amount" => Decimal.new("10.00"),
            "discount_amount" => Decimal.new("5.00"),
            "status" => "approved",
            "issued_at" => ~U[2026-04-19 12:00:00Z]
          }
        },
        tenant: tenant.id
      )

    {:ok, invoice_version} =
      create_version_from_payload(
        tenant.id,
        invoice.id,
        "invoice",
        %{
          "currency" => "USD",
          "total_amount" => "105.00",
          "status" => "approved",
          "totals" => %{
            "subtotal" => "100.00",
            "tax" => "10.00",
            "discounts" => "5.00",
            "total" => "105.00"
          },
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "currency" => "USD",
                "subtotal" => "100.00",
                "discount" => "5.00",
                "shipping" => "0.00",
                "tax" => "10.00",
                "fee" => "0.00",
                "duty" => "0.00",
                "withholding" => "0.00",
                "rounding" => "0.00",
                "total" => "105.00"
              }
            }
          }
        }
      )

    assert invoice_version.latest

    sales_receipt =
      ingest_sales_receipt!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "sr-reconcile",
          document_number: "SR-001",
          approval_status: :approved,
          currency: "USD",
          total_amount: Decimal.new("108.00"),
          receipt_date: ~D[2026-04-19],
          metadata: %{}
        },
        tenant: tenant.id
      )

    {:ok, sales_receipt_version} =
      create_version_from_payload(
        tenant.id,
        sales_receipt.id,
        "sales_receipt",
        %{
          "currency" => "USD",
          "total_amount" => "108.00",
          "status" => "closed",
          "totals" => %{
            "subtotal" => "100.00",
            "tax" => "0.00",
            "discounts" => "0.00",
            "total" => "108.00"
          },
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "currency" => "USD",
                "subtotal" => "100.00",
                "discount" => "0.00",
                "shipping" => "8.00",
                "tax" => "0.00",
                "fee" => "0.00",
                "duty" => "0.00",
                "withholding" => "0.00",
                "rounding" => "0.00",
                "total" => "108.00"
              }
            }
          }
        }
      )

    DocumentLine
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        document_id: sales_receipt.id,
        version_id: sales_receipt_version.id,
        line_number: 1,
        line_type: "service",
        description: "Consulting",
        amount: Decimal.new("100.00"),
        quantity: Decimal.new("1"),
        dimensions: %{}
      },
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)

    report = TotalsReconciliation.report(tenant.id)

    assert report.counts.total == 2
    assert report.counts.match == 1
    assert report.counts.identity_broken == 1

    invoice_row = Enum.find(report.rows, &(&1.document_id == invoice.id))
    assert invoice_row.classification == :match

    sales_receipt_row = Enum.find(report.rows, &(&1.document_id == sales_receipt.id))
    assert sales_receipt_row.classification == :identity_broken
    assert sales_receipt_row.identity_broken
    assert Decimal.equal?(sales_receipt_row.resource_totals.subtotal, 100)
    assert Decimal.equal?(sales_receipt_row.resource_totals.total, 108)
  end

  defp create_version_from_payload(tenant_id, document_id, document_type, payload) do
    payload_hash =
      :crypto.hash(
        :sha256,
        "#{document_id}-#{document_type}-#{System.unique_integer([:positive])}"
      )
      |> Base.encode16(case: :lower)

    canonical = %{
      total_amount: payload["total_amount"],
      currency: payload["currency"],
      status: payload["status"],
      issued_at: ~U[2026-04-19 12:00:00Z]
    }

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create_from_canonical,
      %{
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: document_type,
        canonical: canonical,
        payload_map: payload,
        payload_hash: payload_hash
      },
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end
end

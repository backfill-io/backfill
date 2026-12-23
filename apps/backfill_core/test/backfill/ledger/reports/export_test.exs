# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.ExportTest do
  use Backfill.DataCase, async: false

  alias Backfill.Domains.Ledger

  alias Backfill.Ledger.Reports.{
    BalanceSheet,
    CashFlowStatement,
    Export,
    IncomeStatement,
    TrialBalance
  }

  alias Backfill.TenantsFixtures

  setup do
    tenant =
      TenantsFixtures.tenant_fixture(%{
        id: Ecto.UUID.generate(),
        name: "Report Export Test Tenant",
        slug: "export-test-#{System.unique_integer([:positive])}"
      })

    # Create chart of accounts
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "cash",
        name: "Cash",
        code: "1000",
        type: "asset",
        sub_type: "bank",
        slot: "cash",
        active: true
      },
      tenant: tenant.id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "ap",
        name: "Accounts Payable",
        code: "2000",
        type: "liability",
        active: true
      },
      tenant: tenant.id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "revenue",
        name: "Sales Revenue",
        code: "4000",
        type: "revenue",
        active: true
      },
      tenant: tenant.id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "expense",
        name: "Operating Expenses",
        code: "5000",
        type: "expense",
        active: true
      },
      tenant: tenant.id
    )

    # Create journal entries
    create_posted_entry(tenant.id, ~D[2025-01-15], [
      %{account_code: "1000", debit_amount: Decimal.new("100.00")},
      %{account_code: "4000", credit_amount: Decimal.new("100.00")}
    ])

    create_posted_entry(tenant.id, ~D[2025-01-20], [
      %{account_code: "5000", debit_amount: Decimal.new("30.00")},
      %{account_code: "1000", credit_amount: Decimal.new("30.00")}
    ])

    %{tenant: tenant}
  end

  describe "export_trial_balance/2" do
    test "generates CSV file and returns export_id and download_url", %{tenant: tenant} do
      report = TrialBalance.generate(tenant.id, ~D[2025-12-31], assert_balanced?: false)

      assert {:ok, export_id, file_name} = Export.export_trial_balance(tenant, report)

      assert is_binary(export_id)
      assert is_binary(file_name)
      assert String.contains?(file_name, export_id)

      # Verify file was created
      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil
      assert File.exists?(file_path)

      # Verify CSV content
      content = File.read!(file_path)
      assert String.contains?(content, "Account Code")
      assert String.contains?(content, "Trial Balance")
      assert String.contains?(content, "1000")
      assert String.contains?(content, "Cash")
    end
  end

  describe "export_income_statement/2" do
    test "generates CSV file and returns export_id and download_url", %{tenant: tenant} do
      report = IncomeStatement.generate(tenant.id, ~D[2025-01-01], ~D[2025-01-31])

      assert {:ok, export_id, file_name} = Export.export_income_statement(tenant, report)

      assert is_binary(export_id)
      assert is_binary(file_name)
      assert String.contains?(file_name, export_id)

      # Verify file was created
      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil
      assert File.exists?(file_path)

      # Verify CSV content
      content = File.read!(file_path)
      assert String.contains?(content, "Section")
      assert String.contains?(content, "Profit & Loss")
      assert String.contains?(content, "Revenue")
      assert String.contains?(content, "Expense")
      assert String.contains?(content, "Net Income")
    end
  end

  describe "export_balance_sheet/2" do
    test "generates CSV file and returns export_id and download_url", %{tenant: tenant} do
      create_posted_entry(tenant.id, ~D[2025-01-25], [
        %{account_code: "1000", debit_amount: Decimal.new("50.00")},
        %{account_code: "2000", credit_amount: Decimal.new("50.00")}
      ])

      report = BalanceSheet.generate(tenant.id, ~D[2025-12-31], assert_balanced?: false)

      assert {:ok, export_id, file_name} = Export.export_balance_sheet(tenant, report)

      assert is_binary(export_id)
      assert is_binary(file_name)
      assert String.contains?(file_name, export_id)

      # Verify file was created
      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil
      assert File.exists?(file_path)

      # Verify CSV content
      content = File.read!(file_path)
      assert String.contains?(content, "Section")
      assert String.contains?(content, "Balance Sheet")
      assert String.contains?(content, "Assets")
      assert String.contains?(content, "Liabilities")
    end
  end

  describe "export_cash_flow_statement/2" do
    test "generates CSV file and returns export_id and download_url", %{tenant: tenant} do
      report = CashFlowStatement.generate(tenant.id, ~D[2025-01-01], ~D[2025-01-31])

      assert {:ok, export_id, file_name} = Export.export_cash_flow_statement(tenant, report)

      assert is_binary(export_id)
      assert is_binary(file_name)
      assert String.contains?(file_name, export_id)

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil
      assert File.exists?(file_path)

      content = File.read!(file_path)
      assert String.contains?(content, "Statement of Cash Flows")
      assert String.contains?(content, "Operating Activities")
      assert String.contains?(content, "Net Change in Cash")
      assert String.contains?(content, "Reconciled")
      refute String.contains?(content, "'-")
    end
  end

  describe "export_ar_aging/2" do
    test "generates CSV file with aging buckets", %{tenant: tenant} do
      report = %{
        tenant_id: tenant.id,
        as_of_date: ~D[2025-01-31],
        historical_complete?: false,
        legacy_document_count: 1,
        rows: [
          %{
            customer_name: "Acme Corp",
            currency: "USD",
            current: Decimal.new("500.00"),
            days_1_30: Decimal.new("200.00"),
            days_31_60: Decimal.new("0"),
            days_61_90: Decimal.new("100.00"),
            days_90_plus: Decimal.new("0"),
            total: Decimal.new("800.00")
          }
        ],
        total_current: Decimal.new("500.00"),
        total_1_30: Decimal.new("200.00"),
        total_31_60: Decimal.new("0"),
        total_61_90: Decimal.new("100.00"),
        total_90_plus: Decimal.new("0"),
        total_outstanding: Decimal.new("800.00"),
        total_overdue: Decimal.new("300.00"),
        functional_currency: "USD",
        functional_total_outstanding: Decimal.new("800.00"),
        functional_totals_complete?: true,
        totals_by_currency: %{
          "USD" => %{
            total_current: Decimal.new("500.00"),
            total_1_30: Decimal.new("200.00"),
            total_31_60: Decimal.new("0"),
            total_61_90: Decimal.new("100.00"),
            total_90_plus: Decimal.new("0"),
            total_outstanding: Decimal.new("800.00")
          }
        },
        customer_count: 1
      }

      assert {:ok, export_id, file_name} = Export.export_ar_aging(tenant, report)
      assert String.contains?(file_name, "ar_aging")

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil

      content = File.read!(file_path)
      assert content =~ "Historical Balances Complete,false"
      assert content =~ "Documents Without Complete History,1"
      assert content =~ "use current balances and may omit amounts"
      assert String.contains?(content, "Customer")
      assert String.contains?(content, "AR Aging")
      assert String.contains?(content, "Acme Corp")
      assert String.contains?(content, "1-30 Days")
    end
  end

  describe "export_ap_aging/2" do
    test "generates CSV file with AP aging buckets", %{tenant: tenant} do
      report = %{
        tenant_id: tenant.id,
        as_of_date: ~D[2025-01-31],
        historical_complete?: false,
        legacy_document_count: 1,
        rows: [
          %{
            vendor_name: "Supplier Inc",
            currency: "USD",
            current: Decimal.new("1000.00"),
            days_1_30: Decimal.new("0"),
            days_31_60: Decimal.new("250.00"),
            days_61_90: Decimal.new("0"),
            days_90_plus: Decimal.new("0"),
            total: Decimal.new("1250.00")
          }
        ],
        total_current: Decimal.new("1000.00"),
        total_1_30: Decimal.new("0"),
        total_31_60: Decimal.new("250.00"),
        total_61_90: Decimal.new("0"),
        total_90_plus: Decimal.new("0"),
        total_outstanding: Decimal.new("1250.00"),
        total_overdue: Decimal.new("250.00"),
        functional_currency: "USD",
        functional_total_outstanding: Decimal.new("1250.00"),
        functional_totals_complete?: true,
        totals_by_currency: %{
          "USD" => %{
            total_current: Decimal.new("1000.00"),
            total_1_30: Decimal.new("0"),
            total_31_60: Decimal.new("250.00"),
            total_61_90: Decimal.new("0"),
            total_90_plus: Decimal.new("0"),
            total_outstanding: Decimal.new("1250.00")
          }
        },
        vendor_count: 1
      }

      assert {:ok, export_id, file_name} = Export.export_ap_aging(tenant, report)
      assert String.contains?(file_name, "ap_aging")

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil

      content = File.read!(file_path)
      assert content =~ "Historical Balances Complete,false"
      assert content =~ "Documents Without Complete History,1"
      assert content =~ "use current balances and may omit amounts"
      assert String.contains?(content, "Vendor")
      assert String.contains?(content, "AP Aging")
      assert String.contains?(content, "Supplier Inc")
    end
  end

  describe "export_sales_tax_liability/2" do
    test "generates CSV file with sales tax liability data", %{tenant: tenant} do
      report = %{
        tenant_id: tenant.id,
        start_date: ~D[2026-01-01],
        end_date: ~D[2026-01-31],
        rows: [
          %{
            jurisdiction: "California",
            agency: "CDTFA",
            taxable_sales: Decimal.new("100.00"),
            tax_collected: Decimal.new("8.25"),
            document_count: 2
          },
          %{
            jurisdiction: "Unassigned",
            agency: "Unassigned",
            taxable_sales: nil,
            tax_collected: Decimal.new("1.00"),
            document_count: 1
          }
        ],
        total_taxable_sales: nil,
        total_tax_collected: Decimal.new("9.25"),
        group_count: 2
      }

      assert {:ok, export_id, file_name} = Export.export_sales_tax_liability(tenant, report)
      assert String.contains?(file_name, "sales_tax_liability")

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil

      content = File.read!(file_path)
      assert String.contains?(content, "Sales Tax Liability")
      assert String.contains?(content, "Jurisdiction")
      assert String.contains?(content, "California")
      assert String.contains?(content, "CDTFA")
      assert String.contains?(content, "TOTAL,,,9.25")
    end
  end

  describe "export_form_1099/2" do
    test "generates CSV file with totals and exceptions", %{tenant: tenant} do
      report = form_1099_report(tenant.id)

      assert {:ok, export_id, file_name} = Export.export_form_1099(tenant, report)
      assert String.contains?(file_name, "form_1099")

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil
      assert Bitwise.band(File.stat!(file_path).mode, 0o777) == 0o600

      content = File.read!(file_path)
      assert String.contains?(content, "Form 1099")
      assert String.contains?(content, "Contractor LLC")
      assert content =~ "Contractor LLC,,EIN"
      refute content =~ "6789"
      assert String.contains?(content, "Missing W-9")
      assert String.contains?(content, "Filable Vendors")
    end

    test "exports category decisions and warnings without treating last four as a TIN", %{
      tenant: tenant
    } do
      report = form_1099_report(tenant.id)

      row =
        hd(report.rows)
        |> Map.merge(%{
          tax_id_number: nil,
          tin_type: nil,
          exceptions: [:missing_tin],
          backup_withholding?: true,
          category_totals: [
            %{
              label: "Nonemployee compensation",
              amount: Decimal.new("700.00"),
              threshold: Decimal.new("2100.00"),
              backup_withholding?: true,
              meets_threshold?: true
            }
          ]
        })

      report =
        Map.merge(report, %{
          year: 2099,
          threshold: Decimal.new("2100.00"),
          threshold_summary: "General $2,100 · Royalties $10",
          threshold_warning: "The threshold is unverified.",
          rows: [row],
          exceptions: [row]
        })

      assert {:ok, export_id, _} = Export.export_form_1099(tenant, report)
      csv = File.read!(Export.file_path_for_export(tenant.id, export_id))
      assert csv =~ "Contractor LLC,,,700.00,0,700.00,Yes,No,Missing TIN"
      refute csv =~ "6789"
      assert csv =~ report.threshold_summary
      assert csv =~ report.threshold_warning
      assert csv =~ "Contractor LLC,Nonemployee compensation,700.00,2100.00,Yes,Yes"

      assert {:ok, _, _, _} = Export.export_form_1099_pdf(tenant, report)
    end

    test "generates PDF summary file", %{tenant: tenant} do
      report = form_1099_report(tenant.id)

      assert {:ok, export_id, file_name, download_name} =
               Export.export_form_1099_pdf(tenant, report, company_name: tenant.name)

      assert download_name == "2025-12-31 - #{tenant.name} - Form 1099 Summary.pdf"
      assert String.contains?(file_name, "form_1099")

      file_path = Export.pdf_file_path_for_export(tenant.id, export_id)
      assert file_path != nil
      assert File.exists?(file_path)
      assert <<"%PDF", _rest::binary>> = File.read!(file_path)
    end
  end

  describe "export_revenue_collection/2" do
    test "generates CSV file with revenue data", %{tenant: tenant} do
      report = %{
        tenant_id: tenant.id,
        reporting_currency: tenant.functional_currency,
        start_date: ~D[2025-01-01],
        end_date: ~D[2025-01-31],
        rows: [
          %{
            customer_name: "Big Client",
            total_invoiced: Decimal.new("5000.00"),
            total_received: Decimal.new("3000.00"),
            outstanding: Decimal.new("2000.00"),
            collection_rate: 60.0,
            avg_days_to_pay: 15.5,
            on_time_pct: 80.0
          }
        ],
        total_expected: Decimal.new("5000.00"),
        total_received: Decimal.new("3000.00"),
        total_outstanding: Decimal.new("2000.00"),
        collection_rate: 60.0,
        avg_days_to_pay: 15.5,
        on_time_pct: 80.0,
        customer_count: 1
      }

      assert {:ok, export_id, file_name} = Export.export_revenue_collection(tenant, report)
      assert String.contains?(file_name, "revenue_collection")

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil

      content = File.read!(file_path)
      assert String.contains?(content, "Revenue Collection")
      assert String.contains?(content, "Big Client")
      assert String.contains?(content, "Collection Rate")
    end
  end

  describe "export_revenue_by_customer/2" do
    test "generates CSV file with per-customer revenue", %{tenant: tenant} do
      report = %{
        reporting_currency: tenant.functional_currency,
        start_date: ~D[2025-01-01],
        end_date: ~D[2025-01-31],
        rows: [
          %{
            customer_name: "Top Customer",
            customer_email: "top@example.com",
            invoice_count: 5,
            total_revenue: Decimal.new("10000.00"),
            pct_of_total: 75.0
          },
          %{
            customer_name: "Small Customer",
            customer_email: nil,
            invoice_count: 2,
            total_revenue: Decimal.new("3333.33"),
            pct_of_total: 25.0
          }
        ],
        total_revenue: Decimal.new("13333.33"),
        customer_count: 2
      }

      assert {:ok, export_id, file_name} = Export.export_revenue_by_customer(tenant, report)
      assert String.contains?(file_name, "revenue_by_customer")

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil

      content = File.read!(file_path)
      assert String.contains?(content, "Revenue by Customer")
      assert String.contains?(content, "Top Customer")
      assert String.contains?(content, "top@example.com")
      assert String.contains?(content, "% of Total")
    end
  end

  describe "export_revenue_by_product/2" do
    test "generates CSV file with per-product revenue", %{tenant: tenant} do
      report = %{
        reporting_currency: tenant.functional_currency,
        start_date: ~D[2025-01-01],
        end_date: ~D[2025-01-31],
        rows: [
          %{
            product_name: "Widget Pro",
            total_quantity: Decimal.new("100"),
            total_revenue: Decimal.new("5000.00"),
            avg_unit_price: Decimal.new("50.00"),
            pct_of_total: 100.0
          }
        ],
        total_revenue: Decimal.new("5000.00"),
        product_count: 1
      }

      assert {:ok, export_id, file_name} = Export.export_revenue_by_product(tenant, report)
      assert String.contains?(file_name, "revenue_by_product")

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil

      content = File.read!(file_path)
      assert String.contains?(content, "Revenue by Product")
      assert String.contains?(content, "Widget Pro")
      assert String.contains?(content, "Avg Unit Price")
    end
  end

  describe "export_income_statement/3 with comparison" do
    test "CSV includes comparison columns", %{tenant: tenant} do
      current = IncomeStatement.generate(tenant.id, ~D[2025-01-01], ~D[2025-01-31])

      # Generate a comparison period (prior month — no data, so zeros)
      comparison = IncomeStatement.generate(tenant.id, ~D[2024-12-01], ~D[2024-12-31])

      assert {:ok, export_id, _file_name} =
               Export.export_income_statement(tenant, current, comparison: comparison)

      file_path = Export.file_path_for_export(tenant.id, export_id)
      assert file_path != nil

      content = File.read!(file_path)
      assert String.contains?(content, "Prior Period")
      assert String.contains?(content, "$ Change")
      assert String.contains?(content, "% Change")
      assert String.contains?(content, "Comparison")
    end
  end

  describe "file_path_for_export/3" do
    test "returns nil when file does not exist", %{tenant: tenant} do
      assert Export.file_path_for_export(tenant.id, Ecto.UUID.generate()) == nil
    end

    test "finds file with explicit file_name", %{tenant: tenant} do
      report = TrialBalance.generate(tenant.id, ~D[2025-12-31], assert_balanced?: false)
      {:ok, export_id, _file_name} = Export.export_trial_balance(tenant, report)

      file_name = "trial_balance_#{export_id}.csv"
      file_path = Export.file_path_for_export(tenant.id, export_id, file_name: file_name)

      assert file_path != nil
      assert String.ends_with?(file_path, file_name)
    end
  end

  describe "pdf_file_path_for_export/3" do
    test "returns nil for non-existent export", %{tenant: tenant} do
      assert Export.pdf_file_path_for_export(tenant.id, Ecto.UUID.generate()) == nil
    end

    test "finds cash-flow PDF export", %{tenant: tenant} do
      report = CashFlowStatement.generate(tenant.id, ~D[2025-01-01], ~D[2025-01-31])

      assert {:ok, export_id, file_name, download_name} =
               Export.export_cash_flow_statement_pdf(tenant, report)

      assert download_name == "2025-01-31 - #{tenant.name} - Statement of Cash Flows.pdf"

      assert {:ok, other_id, other_file_name, ^download_name} =
               Export.export_cash_flow_statement_pdf(tenant, report)

      assert export_id != other_id
      assert file_name != other_file_name

      file_path = Export.pdf_file_path_for_export(tenant.id, export_id, file_name: file_name)
      assert file_path != nil
      assert File.exists?(file_path)
    end
  end

  # Helper
  defp create_posted_entry(tenant_id, entry_date, lines) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        entry_date: entry_date,
        status: :posted,
        lines:
          lines
          |> Enum.with_index(1)
          |> Enum.map(fn {line, idx} ->
            Map.merge(line, %{tenant_id: tenant_id, line_number: idx})
          end)
      },
      tenant: tenant_id
    )
  end

  defp form_1099_report(tenant_id) do
    %{
      tenant_id: tenant_id,
      reporting_currency: "USD",
      year: 2025,
      threshold: Decimal.new("600.00"),
      rows: [
        %{
          vendor_name: "Contractor LLC",
          tax_id_number: "123456789",
          tin: "**-***6789",
          tin_type: :ein,
          nec_total: Decimal.new("700.00"),
          misc_total: Decimal.new("0"),
          total: Decimal.new("700.00"),
          meets_threshold?: true,
          has_w9?: false,
          exceptions: [:missing_w9]
        }
      ],
      totals: %{
        nec: Decimal.new("700.00"),
        misc: Decimal.new("0"),
        grand: Decimal.new("700.00"),
        filable_vendor_count: 1,
        below_threshold_count: 0,
        exception_count: 1
      },
      exceptions: [
        %{
          vendor_name: "Contractor LLC",
          total: Decimal.new("700.00"),
          exceptions: [:missing_w9]
        }
      ]
    }
  end
end

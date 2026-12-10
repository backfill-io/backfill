# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PDF.GenerationSecurityTest do
  use ExUnit.Case, async: true

  alias Backfill.PDF.BalanceSheetPDF
  alias Backfill.PDF.CashFlowStatementPDF
  alias Backfill.PDF.Form1099PDF
  alias Backfill.PDF.IncomeStatementPDF
  alias Backfill.PDF.InvoicePDF
  alias Backfill.PDF.ReconciliationReportPDF

  # Both markers are deliberately undefined. Evaluating either as template/code
  # would fail instead of producing a PDF. They have no side effects.
  @literal ~S|<%= missing_invoice_reference %> ] #undefined_invoice_function() [ @missing_label "quoted" \ $5 _name_ Café|

  setup do
    amount = Decimal.new("10.00")
    zero = Decimal.new(0)
    child = %{account_name: @literal, display_name: @literal, amount: amount, balance: amount}

    row = %{
      account_name: @literal,
      display_name: @literal,
      amount: amount,
      balance: amount,
      children: [child],
      children_total: Decimal.new("20.00")
    }

    %{amount: amount, zero: zero, section: %{rows: [row], total: Decimal.new("20.00")}}
  end

  test "invoice text is literal and quantities must be numeric", %{amount: amount} do
    invoice = %{
      id: "5b7a51ee-1c79-402b-9a79-3b80fcae0576",
      document_number: @literal,
      document_date: ~D[2026-01-01],
      effective_date: ~D[2026-01-31],
      approval_status: :approved,
      currency: "USD",
      subtotal: amount,
      total_amount: amount,
      billing_address:
        Map.new(["line1", "city", "state", "postal_code", "country"], &{&1, @literal})
    }

    customer = %{name: @literal, company_name: @literal, email: @literal}

    lines = [
      %{
        "description" => @literal,
        "quantity" => "1e0",
        "unit_amount" => "10.00",
        "amount" => "10.00"
      }
    ]

    assert {:ok, "%PDF-" <> _} = InvoicePDF.generate(invoice, customer, lines)

    assert_raise Decimal.Error, fn ->
      InvoicePDF.generate(invoice, customer, [%{"quantity" => @literal}])
    end
  end

  test "balance sheet company and account names are literal", %{section: section, zero: zero} do
    report = %{
      functional_currency: "USD",
      accounting_method: :accrual,
      as_of_date: ~D[2026-01-31],
      balanced?: true,
      asset_sections: %{bank: section},
      liability_sections: %{accounts_payable: section},
      equity_sections: %{owner_equity: section},
      total_assets: section.total,
      total_liabilities: section.total,
      total_equity: section.total,
      net_income: zero
    }

    assert {:ok, "%PDF-" <> _} = BalanceSheetPDF.generate(report, company_name: @literal)
  end

  test "income statement company and account names are literal", %{
    section: section,
    amount: amount
  } do
    report = %{
      functional_currency: "USD",
      accounting_method: :accrual,
      start_date: ~D[2026-01-01],
      end_date: ~D[2026-01-31],
      income: section,
      cogs: section,
      expenses: section,
      other_income: section,
      other_expenses: section,
      gross_profit: amount,
      net_operating_income: amount,
      net_other_income: amount,
      net_income: amount
    }

    assert {:ok, "%PDF-" <> _} = IncomeStatementPDF.generate(report, company_name: @literal)
  end

  test "cash flow company and activity names are literal", %{
    section: section,
    amount: amount,
    zero: zero
  } do
    report = %{
      functional_currency: "USD",
      accounting_method: :accrual,
      start_date: ~D[2026-01-01],
      end_date: ~D[2026-01-31],
      reconciled?: true,
      operating: %{adjustments: section.rows, working_capital: section.rows, total: amount},
      investing: section,
      financing: section,
      net_income: amount,
      net_change_in_cash: amount,
      beginning_cash: zero,
      ending_cash: amount,
      reconciliation_difference: zero
    }

    assert {:ok, "%PDF-" <> _} = CashFlowStatementPDF.generate(report, company_name: @literal)
  end

  test "reconciliation account names and transaction memos are literal", %{
    amount: amount,
    zero: zero
  } do
    transaction = %{
      entry_date: ~D[2026-01-15],
      line_memo: @literal,
      entry_memo: nil,
      debit_amount: amount,
      credit_amount: zero
    }

    report = %{
      statement_currency: "USD",
      account_name: @literal,
      statement_start_date: ~D[2026-01-01],
      statement_end_date: ~D[2026-01-31],
      difference: zero,
      statement_balance: amount,
      opening_balance: zero,
      cleared_total: amount,
      cleared_balance: amount,
      cleared_transactions: [transaction],
      outstanding_transactions: [%{transaction | line_memo: nil, entry_memo: @literal}],
      adjustment_je_id: "5b7a51ee-1c79-402b-9a79-3b80fcae0576",
      completed_at: ~U[2026-01-31 12:00:00Z]
    }

    assert {:ok, "%PDF-" <> _} = ReconciliationReportPDF.generate(report, company_name: @literal)

    report_with_summary = Map.put(report, :summary, [{@literal, amount}])
    assert {:ok, "%PDF-" <> _} = ReconciliationReportPDF.generate(report_with_summary)
  end

  test "1099 vendor names, TINs, and exception descriptions are literal", %{
    amount: amount,
    zero: zero
  } do
    row = %{
      vendor_name: @literal,
      tin: @literal,
      nec_total: amount,
      misc_total: zero,
      total: amount,
      meets_threshold?: true,
      exceptions: [@literal]
    }

    report = %{
      reporting_currency: "USD",
      year: 2026,
      threshold: Decimal.new(600),
      totals: %{
        grand: amount,
        nec: amount,
        misc: zero,
        filable_vendor_count: 1,
        below_threshold_count: 0,
        exception_count: 1
      },
      rows: [row],
      exceptions: [row]
    }

    assert {:ok, "%PDF-" <> _} = Form1099PDF.generate(report, company_name: @literal)
  end
end

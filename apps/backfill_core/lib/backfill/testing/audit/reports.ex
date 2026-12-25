# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Testing.Audit.Reports do
  @moduledoc false

  import Ecto.Query

  alias Backfill.Ledger.Reports.{AgingHistory, ApAging, ArAging, BalanceSheet, CashFlowStatement}
  alias Backfill.Ledger.Reports.{IncomeStatement, TrialBalance}
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}
  alias Backfill.Testing.Audit.UnappliedPayments
  alias Backfill.Testing.Check

  @gl_statuses [:posted, :pending_reversal, :reversed]

  @spec ar_reconciles(String.t(), Date.t()) :: map()
  def ar_reconciles(tenant_id, as_of) do
    report = ArAging.generate(tenant_id, as_of)
    control = control_balance(tenant_id, "ar", as_of, :debit)
    report_total = report.functional_total_outstanding
    currency = report.functional_currency
    credits = unapplied_credits(tenant_id, :credit_memo, as_of, currency)
    payments = UnappliedPayments.total(tenant_id, :payment, as_of, currency)

    complete? =
      report.functional_totals_complete? and not is_nil(credits) and not is_nil(payments)

    net = if complete?, do: Decimal.sub(report_total, Decimal.add(credits, payments))
    passed? = complete? and Decimal.equal?(control, net)

    Check.result("subledger.ar_reconciles", passed?,
      expected: %{ar_control: control},
      actual: %{
        aging_total: report_total,
        unapplied_payments: payments,
        unapplied_credit_memos: credits,
        net_receivables: net,
        functional_totals_complete: complete?
      },
      message:
        if(passed?,
          do:
            "Open invoices less unapplied payments and credit memos reconcile to the AR control account",
          else:
            "Open invoices less unapplied payments and credit memos do not reconcile to the AR control account"
        )
    )
  end

  @spec ap_reconciles(String.t(), Date.t()) :: map()
  def ap_reconciles(tenant_id, as_of) do
    report = ApAging.generate(tenant_id, as_of)
    control = control_balance(tenant_id, "ap", as_of, :credit)
    report_total = report.functional_total_outstanding
    currency = report.functional_currency
    credits = unapplied_credits(tenant_id, :vendor_credit, as_of, currency)
    payments = UnappliedPayments.total(tenant_id, :bill_payment, as_of, currency)

    complete? =
      report.functional_totals_complete? and not is_nil(credits) and not is_nil(payments)

    net = if complete?, do: Decimal.sub(report_total, Decimal.add(credits, payments))
    passed? = complete? and Decimal.equal?(control, net)

    Check.result("subledger.ap_reconciles", passed?,
      expected: %{ap_control: control},
      actual: %{
        aging_total: report_total,
        unapplied_vendor_credits: credits,
        unapplied_bill_payments: payments,
        net_payables: net,
        functional_totals_complete: complete?
      },
      message:
        if(passed?,
          do:
            "Open bills less unapplied bill payments and vendor credits reconcile to the AP control account",
          else:
            "Open bills less unapplied bill payments and vendor credits do not reconcile to the AP control account"
        )
    )
  end

  # Issuance reduces the control balance. Applications already reduce aging,
  # so only the unused credit at this cutoff offsets open invoices or bills.
  defp unapplied_credits(tenant_id, kind, as_of, currency) do
    {credits, history} = AgingHistory.open_documents(tenant_id, kind, as_of)

    if history.historical_complete? and Enum.all?(credits, &(&1.currency == currency)) do
      Enum.reduce(credits, Decimal.new(0), &Decimal.add(&1.balance_due, &2))
    end
  end

  @spec financial_statements_reconcile(String.t(), Date.t()) :: map()
  def financial_statements_reconcile(tenant_id, as_of) do
    start_date = Date.new!(as_of.year, 1, 1)
    trial_balance = TrialBalance.generate(tenant_id, as_of, assert_balanced?: false)
    balance_sheet = BalanceSheet.generate(tenant_id, as_of, assert_balanced?: false)
    income_statement = IncomeStatement.generate(tenant_id, start_date, as_of)

    cash_flow =
      CashFlowStatement.generate(tenant_id, start_date, as_of, assert_reconciled?: false)

    passed? =
      trial_balance.balanced? and balance_sheet.balanced? and cash_flow.reconciled? and
        Decimal.equal?(balance_sheet.net_income, income_statement.net_income)

    Check.result("reports.financial_statements_reconcile", passed?,
      expected: %{
        trial_balance_balanced: true,
        balance_sheet_balanced: true,
        cash_flow_reconciled: true,
        income_matches_equity: true
      },
      actual: %{
        trial_balance_balanced: trial_balance.balanced?,
        balance_sheet_balanced: balance_sheet.balanced?,
        cash_flow_reconciled: cash_flow.reconciled?,
        trial_balance_debits: trial_balance.totals.debits,
        trial_balance_credits: trial_balance.totals.credits,
        income_statement_net_income: income_statement.net_income,
        balance_sheet_net_income: balance_sheet.net_income,
        cash_flow_difference: cash_flow.reconciliation_difference
      },
      message:
        if(passed?,
          do: "trial balance, balance sheet, income statement, and cash flow reconcile",
          else: "one or more financial statements do not reconcile"
        )
    )
  end

  defp control_balance(tenant_id, slot, as_of, normal_side) do
    %{debits: debits, credits: credits} =
      Repo.one(
        from(account in Account,
          join: line in JournalEntryLine,
          on: line.account_id == account.id and line.tenant_id == ^tenant_id,
          join: entry in JournalEntry,
          on: entry.id == line.journal_entry_id and entry.tenant_id == ^tenant_id,
          where: account.tenant_id == ^tenant_id and account.slot == ^slot,
          where: entry.status in ^@gl_statuses and entry.entry_date <= ^as_of,
          select: %{
            debits: fragment("COALESCE(SUM(?), 0)", line.functional_debit_amount),
            credits: fragment("COALESCE(SUM(?), 0)", line.functional_credit_amount)
          }
        )
      ) || %{debits: Decimal.new(0), credits: Decimal.new(0)}

    case normal_side do
      :debit -> Decimal.sub(debits, credits)
      :credit -> Decimal.sub(credits, debits)
    end
  end
end

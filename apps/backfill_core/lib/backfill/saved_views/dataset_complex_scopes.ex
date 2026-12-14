# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetComplexScopes do
  @moduledoc false

  alias Backfill.Contracts.Surface.BankTransferProjectionData
  alias Backfill.Contracts.Surface.BillPaymentProjectionData
  alias Backfill.Contracts.Surface.CreditMemoProjectionData
  alias Backfill.Contracts.Surface.DepositProjectionData
  alias Backfill.Contracts.Surface.ExpenseProjectionData
  alias Backfill.Contracts.Surface.InvoiceProjectionData
  alias Backfill.Contracts.Surface.PaymentProjectionData
  alias Backfill.Contracts.Surface.RefundReceiptProjectionData
  alias Backfill.Contracts.Surface.SalesReceiptProjectionData
  alias Backfill.Contracts.Surface.VendorBillProjectionData
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.Account
  alias Backfill.Resources.Finance.BillPayment
  alias Backfill.Resources.Finance.CreditMemo
  alias Backfill.Resources.Finance.Customer
  alias Backfill.Resources.Finance.Deposit
  alias Backfill.Resources.Finance.Expense
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Resources.Finance.Payment
  alias Backfill.Resources.Finance.RefundReceipt
  alias Backfill.Resources.Finance.SalesReceipt
  alias Backfill.Resources.Finance.VendorBill
  alias Backfill.SavedViews.DatasetCanonicalFilters

  import Ecto.Query

  def documents(filters, tenant_id) do
    doc_type = Map.get(filters, "doc_type", "invoice")

    query =
      from(cv in CanonicalVersion,
        where: cv.tenant_id == ^tenant_id,
        where: cv.document_type == ^doc_type,
        where: cv.latest == true,
        order_by: [desc: cv.inserted_at],
        select: %{
          id: cv.id,
          document_id: cv.document_id,
          type: cv.document_type,
          subtype: cv.subtype,
          status: cv.status,
          total_amount: cv.total_amount,
          currency: cv.currency,
          document_date: cv.document_date,
          timestamp: cv.inserted_at
        }
      )

    query = DatasetCanonicalFilters.apply_document_filters(query, filters)

    {query, fn rows -> Enum.map(rows, &serialize_document/1) end}
  end

  def ledger_entries(filters, tenant_id) do
    query =
      from(je in JournalEntry,
        where: je.tenant_id == ^tenant_id,
        order_by: [desc: je.entry_date, desc: je.inserted_at],
        select: %{
          id: je.id,
          entry_date: je.entry_date,
          memo: je.memo,
          status: je.status,
          primary_transaction_currency: je.primary_transaction_currency,
          functional_currency: je.functional_currency,
          currency_conversion_status: je.currency_conversion_status,
          transaction_currencies:
            type(
              fragment(
                "ARRAY(SELECT DISTINCT line.transaction_currency FROM finance_journal_entry_lines AS line WHERE line.journal_entry_id = ? AND line.transaction_currency IS NOT NULL ORDER BY line.transaction_currency)",
                je.id
              ),
              {:array, :string}
            ),
          functional_total_debits:
            type(
              fragment(
                "(SELECT COALESCE(SUM(line.functional_debit_amount), 0) FROM finance_journal_entry_lines AS line WHERE line.journal_entry_id = ?)",
                je.id
              ),
              :decimal
            ),
          functional_total_credits:
            type(
              fragment(
                "(SELECT COALESCE(SUM(line.functional_credit_amount), 0) FROM finance_journal_entry_lines AS line WHERE line.journal_entry_id = ?)",
                je.id
              ),
              :decimal
            ),
          total_debits:
            type(
              fragment(
                "(SELECT COALESCE(SUM(line.debit_amount), 0) FROM finance_journal_entry_lines AS line WHERE line.journal_entry_id = ?)",
                je.id
              ),
              :decimal
            ),
          total_credits:
            type(
              fragment(
                "(SELECT COALESCE(SUM(line.credit_amount), 0) FROM finance_journal_entry_lines AS line WHERE line.journal_entry_id = ?)",
                je.id
              ),
              :decimal
            )
        }
      )

    query = DatasetCanonicalFilters.apply_ledger_entry_filters(query, filters)

    {query, fn rows -> Enum.map(rows, &serialize_ledger_entry/1) end}
  end

  def invoices(filters, tenant_id) do
    query =
      from(inv in Invoice,
        left_join: customer in Customer,
        on: customer.id == inv.customer_id and customer.tenant_id == inv.tenant_id,
        where: inv.tenant_id == ^tenant_id,
        order_by: [desc: inv.document_date, desc: inv.inserted_at],
        select: %{
          id: inv.id,
          source_id: inv.source_id,
          source_system: inv.source_system,
          connection_id: inv.connection_id,
          document_number: inv.document_number,
          recorded_at: inv.recorded_at,
          total_amount: inv.total_amount,
          balance_due: inv.balance_due,
          currency: inv.currency,
          approval_status: inv.approval_status,
          document_date: inv.document_date,
          effective_date: inv.effective_date,
          subtotal: inv.subtotal,
          tax_amount: inv.tax_amount,
          discount_amount: inv.discount_amount,
          metadata: inv.metadata,
          customer: %{
            source_id: customer.source_id,
            name: customer.name,
            email: customer.email
          }
        }
      )

    query = DatasetCanonicalFilters.apply_invoice_filters(query, filters)

    {query,
     fn invoices ->
       payloads =
         invoices
         |> Enum.map(& &1.id)
         |> latest_payloads(tenant_id, "finance.invoice")

       Enum.map(invoices, fn invoice ->
         InvoiceProjectionData.list_row(invoice, payload: Map.get(payloads, invoice.id, %{}))
       end)
     end}
  end

  def payments(filters, tenant_id) do
    query =
      from(payment in Payment,
        left_join: customer in Customer,
        on: customer.id == payment.customer_id and customer.tenant_id == payment.tenant_id,
        where: payment.tenant_id == ^tenant_id,
        order_by: [desc: payment.occurred_at, desc: payment.inserted_at],
        select: %{
          id: payment.id,
          source_id: payment.source_id,
          source_system: payment.source_system,
          connection_id: payment.connection_id,
          amount: payment.amount,
          currency: payment.currency,
          status: payment.status,
          customer_id: payment.customer_id,
          invoice_id: payment.invoice_id,
          payment_method: payment.payment_method,
          payment_method_type: payment.payment_method_type,
          payment_method_details: payment.payment_method_details,
          occurred_at: payment.occurred_at,
          deposit_account_id: payment.deposit_account_id,
          fee_amount: payment.fee_amount,
          net_amount: payment.net_amount,
          exchange_rate: payment.exchange_rate,
          metadata: payment.metadata,
          customer: %{
            source_id: customer.source_id
          }
        }
      )

    query = DatasetCanonicalFilters.apply_payment_filters(query, filters)

    {query,
     fn payments ->
       payloads =
         payments
         |> Enum.map(& &1.id)
         |> latest_payloads(tenant_id, ["payment", "finance.payment"])

       Enum.map(payments, fn payment ->
         PaymentProjectionData.list_row(payment, payload: Map.get(payloads, payment.id, %{}))
       end)
     end}
  end

  def bill_payments(filters, tenant_id) do
    query =
      from(bp in BillPayment,
        where: bp.tenant_id == ^tenant_id,
        order_by: [desc: bp.payment_date, desc: bp.inserted_at],
        select: %{
          id: bp.id,
          source_id: bp.source_id,
          source_system: bp.source_system,
          connection_id: bp.connection_id,
          vendor_id: bp.vendor_id,
          bill_id: bp.bill_id,
          payment_number: bp.payment_number,
          amount: bp.amount,
          currency: bp.currency,
          payment_date: bp.payment_date,
          payment_method: bp.payment_method,
          payment_method_type: bp.payment_method_type,
          payment_method_details: bp.payment_method_details,
          status: bp.status,
          approval_status: bp.approval_status,
          metadata: bp.metadata
        }
      )

    query = DatasetCanonicalFilters.apply_bill_payment_filters(query, filters)

    {query, fn rows -> Enum.map(rows, &BillPaymentProjectionData.list_row/1) end}
  end

  def refund_receipts(filters, tenant_id) do
    query =
      from(r in RefundReceipt,
        where: r.tenant_id == ^tenant_id,
        left_join: c in Customer,
        on: c.id == r.customer_id and c.tenant_id == r.tenant_id,
        order_by: [desc: r.refund_date, desc: r.inserted_at],
        select: %{
          source_id: r.source_id,
          document_number: r.document_number,
          customer_id: r.customer_id,
          customer_name: c.name,
          status: r.status,
          reason: r.reason,
          currency: r.currency,
          total_amount: r.total_amount,
          net_amount: r.net_amount,
          refund_date: r.refund_date,
          source_system: r.source_system
        }
      )

    query = DatasetCanonicalFilters.apply_refund_receipt_filters(query, filters)

    {query, fn rows -> Enum.map(rows, &RefundReceiptProjectionData.list_row/1) end}
  end

  def transfers(filters, tenant_id) do
    alias Backfill.Resources.Finance.BankTransfer

    query =
      from(bt in BankTransfer,
        left_join: from_account in Account,
        on: from_account.id == bt.from_account_id and from_account.tenant_id == bt.tenant_id,
        left_join: to_account in Account,
        on: to_account.id == bt.to_account_id and to_account.tenant_id == bt.tenant_id,
        where: bt.tenant_id == ^tenant_id,
        order_by: [desc: bt.transfer_date, desc: bt.inserted_at],
        select: %{
          id: bt.id,
          source_id: bt.source_id,
          source_system: bt.source_system,
          transfer_number: bt.transfer_number,
          amount: bt.amount,
          currency: bt.currency,
          transfer_date: bt.transfer_date,
          memo: bt.memo,
          from_account_id: bt.from_account_id,
          to_account_id: bt.to_account_id,
          status: bt.status,
          approved_at: bt.approved_at,
          approved_by: bt.approved_by,
          metadata: bt.metadata,
          from_account: %{
            code: from_account.code,
            name: from_account.name
          },
          to_account: %{
            code: to_account.code,
            name: to_account.name
          }
        }
      )

    query = DatasetCanonicalFilters.apply_transfer_filters(query, filters)

    {query,
     fn transfers ->
       payloads =
         transfers
         |> Enum.map(& &1.id)
         |> latest_payloads(tenant_id, "finance.bank_transfer")

       Enum.map(transfers, fn transfer ->
         BankTransferProjectionData.list_row(transfer,
           payload: Map.get(payloads, transfer.id, %{})
         )
       end)
     end}
  end

  def deposits(filters, tenant_id) do
    query =
      from(d in Deposit,
        where: d.tenant_id == ^tenant_id,
        order_by: [desc: d.deposit_date, desc: d.inserted_at],
        select: %{
          id: d.id,
          source_id: d.source_id,
          source_system: d.source_system,
          connection_id: d.connection_id,
          document_number: d.document_number,
          status: d.status,
          currency: d.currency,
          total_amount: d.total_amount,
          deposit_date: d.deposit_date,
          memo: d.memo,
          deposit_to_account_id: d.deposit_to_account_id,
          line_count: d.line_count,
          cashback_amount: d.cashback_amount,
          metadata: d.metadata
        }
      )

    query = DatasetCanonicalFilters.apply_deposit_filters(query, filters)

    {query,
     fn deposits ->
       payloads =
         deposits
         |> Enum.map(& &1.id)
         |> latest_payloads(tenant_id, "finance.deposit")

       Enum.map(deposits, fn deposit ->
         DepositProjectionData.list_row(deposit, payload: Map.get(payloads, deposit.id, %{}))
       end)
     end}
  end

  def credit_memos(filters, tenant_id) do
    query =
      from(cm in CreditMemo,
        left_join: customer in Customer,
        on: customer.id == cm.customer_id and customer.tenant_id == cm.tenant_id,
        where: cm.tenant_id == ^tenant_id,
        order_by: [desc: cm.issued_at, desc: cm.inserted_at],
        select: %{
          id: cm.id,
          source_id: cm.source_id,
          source_system: cm.source_system,
          connection_id: cm.connection_id,
          document_number: cm.document_number,
          customer_id: cm.customer_id,
          customer_source_id: customer.source_id,
          customer_name: customer.name,
          approval_status: cm.approval_status,
          application_status: cm.application_status,
          currency: cm.currency,
          total_amount: cm.total_amount,
          amount_applied: cm.amount_applied,
          amount_remaining: cm.amount_remaining,
          issued_at: cm.issued_at,
          metadata: cm.metadata
        }
      )

    query = DatasetCanonicalFilters.apply_credit_memo_filters(query, filters)

    {query, fn rows -> Enum.map(rows, &CreditMemoProjectionData.list_row/1) end}
  end

  def sales_receipts(filters, tenant_id) do
    query =
      from(sr in SalesReceipt,
        where: sr.tenant_id == ^tenant_id,
        order_by: [desc: sr.receipt_date, desc: sr.inserted_at],
        select: %{
          id: sr.id,
          source_id: sr.source_id,
          source_system: sr.source_system,
          connection_id: sr.connection_id,
          document_number: sr.document_number,
          customer_id: sr.customer_id,
          customer_name: sr.customer_name,
          approval_status: sr.approval_status,
          currency: sr.currency,
          total_amount: sr.total_amount,
          amount: sr.amount,
          receipt_date: sr.receipt_date,
          description: sr.description,
          category: sr.category,
          deposit_account_id: sr.deposit_account_id,
          metadata: sr.metadata
        }
      )

    query = DatasetCanonicalFilters.apply_sales_receipt_filters(query, filters)

    {query,
     fn sales_receipts ->
       payloads =
         sales_receipts
         |> Enum.map(& &1.id)
         |> latest_payloads(tenant_id)

       Enum.map(sales_receipts, fn sales_receipt ->
         SalesReceiptProjectionData.list_row(
           sales_receipt,
           payload: Map.get(payloads, sales_receipt.id, %{})
         )
       end)
     end}
  end

  def vendor_bills(filters, tenant_id) do
    query =
      from(vb in VendorBill,
        where: vb.tenant_id == ^tenant_id,
        order_by: [desc: vb.document_date, desc: vb.inserted_at],
        select: %{
          id: vb.id,
          source_id: vb.source_id,
          source_system: vb.source_system,
          connection_id: vb.connection_id,
          document_number: vb.document_number,
          vendor_id: vb.vendor_id,
          amount_remaining: vb.amount_remaining,
          approval_status: vb.approval_status,
          payment_status: vb.payment_status,
          currency: vb.currency,
          total_amount: vb.total_amount,
          document_date: vb.document_date,
          bill_date: vb.bill_date,
          due_date: vb.due_date,
          metadata: vb.metadata
        }
      )

    query = DatasetCanonicalFilters.apply_vendor_bill_filters(query, filters)

    {query, fn rows -> Enum.map(rows, &VendorBillProjectionData.list_row/1) end}
  end

  def expenses(filters, tenant_id) do
    query =
      from(e in Expense,
        left_join: pa in Account,
        on: pa.id == e.payment_account_id and pa.tenant_id == e.tenant_id,
        where: e.tenant_id == ^tenant_id,
        order_by: [desc: e.expense_date, desc: e.inserted_at],
        select: %{
          id: e.id,
          source_id: e.source_id,
          source_system: e.source_system,
          connection_id: e.connection_id,
          amount: e.amount,
          currency: e.currency,
          tax_amount: e.tax_amount,
          expense_date: e.expense_date,
          approval_status: e.approval_status,
          category: e.category,
          description: e.description,
          expense_account_id: e.expense_account_id,
          expense_account_code: e.expense_account_code,
          vendor_id: e.vendor_id,
          vendor_name: e.vendor_name,
          payment_method: e.payment_method,
          payment_method_type: e.payment_method_type,
          payment_method_details: e.payment_method_details,
          payment_account_id: e.payment_account_id,
          payment_account: %{name: pa.name},
          metadata: e.metadata,
          inserted_at: e.inserted_at
        }
      )

    query = DatasetCanonicalFilters.apply_expense_filters(query, filters)

    {query,
     fn expenses ->
       payloads =
         expenses
         |> Enum.map(& &1.id)
         |> latest_payloads(tenant_id, "finance.expense")

       Enum.map(expenses, fn expense ->
         ExpenseProjectionData.list_row(expense, payload: Map.get(payloads, expense.id, %{}))
       end)
     end}
  end

  defp latest_payloads([], _tenant_id, _document_type), do: %{}

  defp latest_payloads(document_ids, tenant_id, document_type) do
    document_types = List.wrap(document_type)

    from(version in CanonicalVersion,
      where:
        version.tenant_id == ^tenant_id and version.document_type in ^document_types and
          version.latest == true and version.document_id in ^document_ids,
      select: {version.document_id, version.payload}
    )
    |> Repo.all()
    |> Map.new(fn {document_id, payload} -> {document_id, payload || %{}} end)
  end

  defp latest_payloads([], _tenant_id), do: %{}

  defp latest_payloads(document_ids, tenant_id) do
    from(version in CanonicalVersion,
      where:
        version.tenant_id == ^tenant_id and version.latest == true and
          version.document_id in ^document_ids,
      select: {version.document_id, version.payload}
    )
    |> Repo.all()
    |> Map.new(fn {document_id, payload} -> {document_id, payload || %{}} end)
  end

  defp serialize_document(row) do
    %{
      id: row.id,
      document_id: row.document_id,
      type: row.type,
      subtype: row.subtype,
      status: to_string(row.status),
      total_amount: decimal_to_string(row.total_amount),
      currency: row.currency,
      document_date: format_date(row.document_date),
      timestamp: format_datetime(row.timestamp)
    }
  end

  defp serialize_ledger_entry(row) do
    %{
      id: row.id,
      entry_date: format_date(row.entry_date),
      memo: row.memo,
      status: to_string(row.status),
      primary_transaction_currency: row.primary_transaction_currency,
      transaction_currencies: row.transaction_currencies,
      functional_currency: row.functional_currency,
      functional_total_debits: decimal_to_string(row.functional_total_debits),
      functional_total_credits: decimal_to_string(row.functional_total_credits),
      currency_conversion_status: to_string(row.currency_conversion_status),
      total_debits: decimal_to_string(row.total_debits),
      total_credits: decimal_to_string(row.total_credits)
    }
  end

  defp decimal_to_string(nil), do: ""
  defp decimal_to_string(%Decimal{} = d), do: Decimal.to_string(d)
  defp decimal_to_string(value), do: to_string(value)

  defp format_date(nil), do: ""
  defp format_date(%Date{} = d), do: Date.to_iso8601(d)
  defp format_date(_), do: ""

  defp format_datetime(nil), do: ""
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_datetime(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt)
  defp format_datetime(_), do: ""
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Csv.ListExport do
  @moduledoc """
  Canonical list CSV formats and their allowed query builders. Both immediate and
  queued exports run the same projection on one batch of records at a time.
  """

  alias Ash.Query
  alias Backfill.Actor
  alias Backfill.Contracts.Surface
  alias Backfill.Csv.ResourceExporter
  alias Backfill.Resources.Finance.Customer

  alias Backfill.Finance.{
    CashList,
    CreditList,
    DirectoryList,
    ListFilterSpec,
    PurchasingList,
    SalesList
  }

  # Jobs store query keys, including IDs, as JSON strings.
  @filters for scope <- ListFilterSpec.scopes(),
               scope != :accounts,
               {key, _} <- ListFilterSpec.keys(scope),
               into: %{},
               do: {Atom.to_string(key), key}

  @sources %{
    "bank_transfers" => {Surface.BankTransfer, &CashList.bank_transfers/4},
    "bill_payments" => {Surface.BillPayment, &PurchasingList.bill_payments/4},
    "credit_memos" => {Surface.CreditMemo, &CreditList.credit_memos/4},
    "customers" => {Surface.Customer, &DirectoryList.customers/4},
    "deposits" => {Surface.Deposit, &CashList.deposits/4},
    "expenses" => {Surface.Expense, &PurchasingList.expenses/4},
    "invoices" => {Surface.InvoiceProjectionMetadata, &SalesList.invoices/4},
    "items" => {Surface.Item, &DirectoryList.items/4},
    "payments" => {Surface.Payment, &CashList.payments/4},
    "purchase_orders" => {Surface.PurchaseOrder, &PurchasingList.purchase_orders/4},
    "quotes" => {Surface.Quote, &SalesList.quotes/4},
    "refund_receipts" => {Surface.RefundReceipt, &SalesList.refund_receipts/4},
    "sales_orders" => {Surface.SalesOrder, &SalesList.sales_orders/4},
    "sales_receipts" => {Surface.SalesReceipt, &SalesList.sales_receipts/4},
    "vendor_bills" => {Surface.VendorBill, &PurchasingList.vendor_bills/4},
    "vendor_credits" => {Surface.VendorCredit, &CreditList.vendor_credits/4},
    "vendors" => {Surface.Vendor, &DirectoryList.vendors/4}
  }

  def table(Surface.InvoiceProjectionMetadata), do: "invoices"
  def table(contract), do: contract.table_name()

  def run(
        %{"table" => table, "filters" => filters, "sort" => [field, dir], "export_id" => id},
        actor
      )
      when dir in ["asc", "desc"] do
    {contract, build} = Map.fetch!(@sources, table)
    filters = Map.new(filters, fn {key, value} -> {Map.fetch!(@filters, key), value} end)
    sort = {field, if(dir == "desc", do: :desc, else: :asc)}
    query = build.(Actor.tenant_id(actor), actor, filters, sort)
    export(contract, query, actor, export_id: id)
  end

  def export(contract, query, actor, opts) do
    tenant_id = Actor.tenant_id(actor)
    opts = Keyword.put(opts, :actor, actor)

    case projection(contract, tenant_id, actor) do
      {metadata, project} ->
        ResourceExporter.export_projected(
          table(contract),
          metadata.csv_headers(),
          projection_query(query, contract),
          tenant_id,
          opts,
          project
        )

      nil ->
        ResourceExporter.export(contract, query, tenant_id, opts)
    end
  end

  defp projection_query(query, Surface.InvoiceProjectionMetadata) do
    query
    |> Query.select([:customer_id | Surface.InvoiceProjectionData.list_attributes()])
    |> Query.load(:customer)
  end

  defp projection_query(query, Surface.VendorBill),
    do: Query.select(query, Surface.VendorBillProjectionData.list_attributes())

  # The full directory contracts include tax identifiers and unrestricted metadata.
  defp projection_query(query, Surface.Customer),
    do: Query.select(query, Surface.CustomerProjectionData.list_attributes())

  defp projection_query(query, Surface.Vendor),
    do: Query.select(query, Surface.VendorProjectionData.list_attributes())

  defp projection_query(query, Surface.Payment) do
    query
    |> Query.select(Surface.PaymentProjectionData.list_attributes())
    |> Query.load(:customer)
  end

  defp projection_query(query, Surface.SalesReceipt),
    do: Query.select(query, Surface.SalesReceiptProjectionData.list_attributes())

  defp projection_query(query, Surface.BankTransfer),
    do: Query.select(query, Surface.BankTransferProjectionData.list_attributes())

  defp projection_query(query, Surface.SalesOrder) do
    query
    |> Query.select(Surface.SalesOrderProjectionData.list_attributes())
    |> Query.load(customer: Query.select(Customer, [:name]))
  end

  defp projection_query(query, Surface.RefundReceipt) do
    query
    |> Query.select([:customer_id | Surface.RefundReceiptProjectionData.list_attributes()])
    |> Query.load(customer: Query.select(Customer, [:name]))
  end

  defp projection(Surface.InvoiceProjectionMetadata, tenant_id, actor) do
    {Surface.InvoiceProjectionMetadata, &SalesList.project_invoice_rows(&1, tenant_id, actor)}
  end

  defp projection(Surface.Payment, tenant_id, actor) do
    {Surface.PaymentProjectionMetadata,
     fn payments ->
       payloads = CashList.latest_payment_payloads(payments, tenant_id, actor)

       Enum.map(payments, fn payment ->
         Surface.PaymentProjectionData.list_row(payment,
           payload: Map.get(payloads, payment.id, %{})
         )
       end)
     end}
  end

  defp projection(Surface.SalesOrder, _, _) do
    {Surface.SalesOrderProjectionMetadata, &sales_order_rows/1}
  end

  defp projection(Surface.RefundReceipt, _, _) do
    {Surface.RefundReceiptProjectionMetadata, &refund_receipt_rows/1}
  end

  defp projection(Surface.SalesReceipt, tenant_id, actor) do
    {Surface.SalesReceiptProjectionMetadata,
     fn records ->
       records |> SalesList.sales_receipt_rows(tenant_id, actor) |> Enum.map(&elem(&1, 1))
     end}
  end

  defp projection(Surface.BankTransfer, _, _) do
    {Surface.BankTransferProjectionMetadata,
     fn rows -> Enum.map(rows, &Surface.BankTransferProjectionData.list_row/1) end}
  end

  defp projection(Surface.VendorBill, _, _) do
    {Surface.VendorBillProjectionMetadata,
     fn rows -> Enum.map(rows, &Surface.VendorBillProjectionData.list_row/1) end}
  end

  defp projection(Surface.Customer, _, _) do
    {Surface.CustomerProjectionMetadata,
     fn rows -> Enum.map(rows, &Surface.CustomerProjectionData.list_row/1) end}
  end

  defp projection(Surface.Vendor, _, _) do
    {Surface.VendorProjectionMetadata,
     fn rows -> Enum.map(rows, &Surface.VendorProjectionData.list_row/1) end}
  end

  defp projection(_, _, _), do: nil

  # Keep signed amounts numeric so CSV formula protection only quotes text.
  defp refund_receipt_rows(receipts) do
    for receipt <- receipts do
      row = Surface.RefundReceiptProjectionData.list_row(receipt)
      %{row | "total_amount" => receipt.total_amount, "net_amount" => receipt.net_amount}
    end
  end

  defp sales_order_rows(orders) do
    for order <- orders do
      row = Surface.SalesOrderProjectionData.list_row(order)
      %{row | "total_amount" => order.total_amount}
    end
  end
end

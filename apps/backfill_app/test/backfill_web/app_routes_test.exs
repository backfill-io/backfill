# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AppRoutesTest do
  use ExUnit.Case, async: true

  alias Backfill.Platform.AppRoutes

  alias BackfillWeb.{
    AccountRegisterLive,
    BankAccountsLive,
    Canonical,
    LedgerExplorerLive,
    ReportsLive
  }

  test "platform record paths open the matching canonical LiveView in detail mode" do
    for {kind, view} <- [
          invoice: Canonical.InvoiceLive,
          expense: Canonical.ExpenseLive,
          payment: Canonical.PaymentLive,
          sales_receipt: Canonical.SalesReceiptLive,
          customer: Canonical.CustomerLive,
          vendor: Canonical.VendorLive,
          item: Canonical.ItemLive,
          quote: Canonical.QuoteLive,
          sales_order: Canonical.SalesOrderLive,
          purchase_order: Canonical.PurchaseOrderLive,
          refund_receipt: Canonical.RefundReceiptLive,
          vendor_bill: Canonical.VendorBillLive,
          vendor_credit: Canonical.VendorCreditLive,
          bill_payment: Canonical.BillPaymentLive,
          credit_memo: Canonical.CreditMemoLive,
          bank_transfer: Canonical.BankTransferLive,
          deposit: Canonical.DepositLive,
          payout: Canonical.PayoutLive
        ] do
      assert %{phoenix_live_view: {^view, :show, _, _}, path_params: %{"id" => "record-id"}} =
               route_info(kind)
    end
  end

  test "bank activity opens the matching account and transaction" do
    assert %{
             phoenix_live_view: {BankAccountsLive, :show_account, _, _},
             path_params: %{"account_id" => "record-id"}
           } =
             route_info(:bank_account)

    assert %{
             phoenix_live_view: {BankAccountsLive, :show_transaction, _, _},
             path_params: %{"account_id" => "account-id", "txn_id" => "record-id"}
           } =
             route_info(:bank_transaction)
  end

  test "ledger and report paths open their matching LiveViews" do
    for {kind, view} <- [
          account: AccountRegisterLive,
          journal_entry: LedgerExplorerLive,
          profit_and_loss: ReportsLive.ProfitAndLoss,
          balance_sheet: ReportsLive.BalanceSheet
        ] do
      assert %{phoenix_live_view: {^view, :index, _, _}} = route_info(kind)
    end
  end

  defp route_info(kind) do
    path = AppRoutes.path!(kind, %{id: "record-id", account_id: "account-id"})
    Phoenix.Router.route_info(BackfillWeb.Router, "GET", URI.parse(path).path, "host")
  end
end

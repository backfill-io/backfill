# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.BankAccountsTest do
  use ExUnit.Case, async: true

  alias BackfillWeb.Helpers.BankAccounts

  # ===========================================================================
  # account_type_icon/1
  # ===========================================================================

  describe "account_type_icon/1" do
    test "returns banknotes icon for checking" do
      assert BankAccounts.account_type_icon("checking") == "hero-banknotes"
    end

    test "returns banknotes icon for savings" do
      assert BankAccounts.account_type_icon("savings") == "hero-banknotes"
    end

    test "returns credit-card icon for credit_card" do
      assert BankAccounts.account_type_icon("credit_card") == "hero-credit-card"
    end

    test "returns document icon for loan" do
      assert BankAccounts.account_type_icon("loan") == "hero-document-text"
    end

    test "returns chart icon for investment" do
      assert BankAccounts.account_type_icon("investment") == "hero-chart-bar"
    end

    test "returns default icon for unknown type" do
      assert BankAccounts.account_type_icon("unknown") == "hero-building-library"
    end
  end

  # ===========================================================================
  # account_type_bg/1
  # ===========================================================================

  describe "account_type_bg/1" do
    test "returns success classes for checking" do
      assert BankAccounts.account_type_bg("checking") =~ "success"
    end

    test "returns info classes for savings" do
      assert BankAccounts.account_type_bg("savings") =~ "info"
    end

    test "returns warning classes for credit_card" do
      assert BankAccounts.account_type_bg("credit_card") =~ "warning"
    end

    test "returns error classes for loan" do
      assert BankAccounts.account_type_bg("loan") =~ "error"
    end

    test "returns default classes for unknown type" do
      assert BankAccounts.account_type_bg("unknown") =~ "base-200"
    end
  end

  # ===========================================================================
  # transaction_status_classes/1
  # ===========================================================================

  describe "transaction_status_classes/1" do
    test "returns success classes for posted" do
      assert BankAccounts.transaction_status_classes("posted") =~ "success"
    end

    test "returns warning classes for pending" do
      assert BankAccounts.transaction_status_classes("pending") =~ "warning"
    end

    test "returns info classes for reconciled" do
      assert BankAccounts.transaction_status_classes("reconciled") =~ "info"
    end

    test "returns muted classes for excluded" do
      assert BankAccounts.transaction_status_classes("excluded") =~ "base-300"
    end

    test "returns default classes for unknown status" do
      assert BankAccounts.transaction_status_classes("other") =~ "base-200"
    end
  end

  # ===========================================================================
  # transaction_status_label/1
  # ===========================================================================

  describe "transaction_status_label/1" do
    test "returns Posted for posted" do
      assert BankAccounts.transaction_status_label("posted") == "Posted"
    end

    test "returns Pending for pending" do
      assert BankAccounts.transaction_status_label("pending") == "Pending"
    end

    test "returns Reconciled for reconciled" do
      assert BankAccounts.transaction_status_label("reconciled") == "Reconciled"
    end

    test "returns Excluded for excluded" do
      assert BankAccounts.transaction_status_label("excluded") == "Excluded"
    end

    test "capitalizes unknown status" do
      assert BankAccounts.transaction_status_label("custom") == "Custom"
    end

    test "returns Unknown for nil" do
      assert BankAccounts.transaction_status_label(nil) == "Unknown"
    end
  end

  # ===========================================================================
  # transaction_display_name/2
  # ===========================================================================

  describe "transaction_display_name/2" do
    test "prefers description over merchant_name" do
      txn = %{description: "office supplies", merchant_name: "Amazon"}
      assert BankAccounts.transaction_display_name(txn) == "Office supplies"
    end

    test "falls back to merchant_name when description is nil" do
      txn = %{description: nil, merchant_name: "starbucks"}
      assert BankAccounts.transaction_display_name(txn) == "Starbucks"
    end

    test "falls back to merchant_name when description is empty" do
      txn = %{description: "", merchant_name: "costco"}
      assert BankAccounts.transaction_display_name(txn) == "Costco"
    end

    test "falls back to default when both are nil" do
      txn = %{description: nil, merchant_name: nil}
      assert BankAccounts.transaction_display_name(txn) == "—"
    end

    test "falls back to custom default when both are empty" do
      txn = %{description: "", merchant_name: ""}
      assert BankAccounts.transaction_display_name(txn, "Unknown") == "Unknown"
    end

    test "capitalizes the result" do
      txn = %{description: "monthly RENT payment", merchant_name: nil}
      assert BankAccounts.transaction_display_name(txn) == "Monthly rent payment"
    end
  end

  # ===========================================================================
  # transaction_type_label/1
  # ===========================================================================

  describe "transaction_type_label/1" do
    test "returns Expense for expense" do
      assert BankAccounts.transaction_type_label("expense") == "Expense"
    end

    test "returns Deposit for deposit" do
      assert BankAccounts.transaction_type_label("deposit") == "Deposit"
    end

    test "returns Transfer In for transfer_in" do
      assert BankAccounts.transaction_type_label("transfer_in") == "Transfer In"
    end

    test "returns Transfer Out for transfer_out" do
      assert BankAccounts.transaction_type_label("transfer_out") == "Transfer Out"
    end

    test "returns CC Payment for credit_card_payment" do
      assert BankAccounts.transaction_type_label("credit_card_payment") == "CC Payment"
    end

    test "returns Bank Fee for bank_fee" do
      assert BankAccounts.transaction_type_label("bank_fee") == "Bank Fee"
    end

    test "returns Refund for refund" do
      assert BankAccounts.transaction_type_label("refund") == "Refund"
    end

    test "returns Uncategorized for nil" do
      assert BankAccounts.transaction_type_label(nil) == "Uncategorized"
    end

    test "capitalizes unknown type" do
      assert BankAccounts.transaction_type_label("custom_type") == "Custom_type"
    end
  end

  # ===========================================================================
  # detect_default_type/2
  # ===========================================================================

  test "categorization infers only uncategorized feed types and preserves explicit classifications" do
    for type <- [nil, "", "other"] do
      transaction = %{transaction_type: type, amount: Decimal.new("-42")}

      assert BankAccounts.categorization_type(transaction, %{account_type: "credit_card"}) ==
               "credit_card_charge"
    end

    for type <- ["bill_payment", "transfer_out", "unknown"] do
      assert BankAccounts.categorization_type(%{transaction_type: type}, nil) == type
    end
  end

  describe "detect_default_type/2" do
    # Bank account (checking) scenarios
    test "expense for negative amount on bank account" do
      txn = %{amount: Decimal.new("-50.00"), description: "Grocery store", merchant_name: nil}
      assert BankAccounts.detect_default_type(txn) == "expense"
    end

    test "deposit for positive amount on bank account" do
      txn = %{amount: Decimal.new("1000.00"), description: "Payroll deposit", merchant_name: nil}
      assert BankAccounts.detect_default_type(txn) == "deposit"
    end

    test "bank_fee for negative amount with fee keyword" do
      txn = %{amount: Decimal.new("-12.00"), description: "MONTHLY FEE", merchant_name: nil}
      assert BankAccounts.detect_default_type(txn) == "bank_fee"
    end

    test "bank_fee for NSF keyword" do
      txn = %{amount: Decimal.new("-35.00"), description: "NSF RETURNED", merchant_name: nil}
      assert BankAccounts.detect_default_type(txn) == "bank_fee"
    end

    test "transfer_in for positive amount with transfer keyword" do
      txn = %{
        amount: Decimal.new("500.00"),
        description: "ACH CREDIT Transfer",
        merchant_name: nil
      }

      assert BankAccounts.detect_default_type(txn) == "transfer_in"
    end

    test "transfer_in for wire keyword" do
      txn = %{amount: Decimal.new("5000.00"), description: "WIRE from client", merchant_name: nil}
      assert BankAccounts.detect_default_type(txn) == "transfer_in"
    end

    # Credit card scenarios
    test "credit_card_charge for negative amount on credit card" do
      txn = %{amount: Decimal.new("-75.00"), description: "Restaurant", merchant_name: nil}
      cc = %{account_type: "credit_card"}
      assert BankAccounts.detect_default_type(txn, cc) == "credit_card_charge"
    end

    test "credit_card_payment for positive amount with payment keyword on credit card" do
      txn = %{amount: Decimal.new("500.00"), description: "AUTOPAY payment", merchant_name: nil}
      cc = %{account_type: "credit_card"}
      assert BankAccounts.detect_default_type(txn, cc) == "credit_card_payment"
    end

    test "refund for positive amount without payment keyword on credit card" do
      txn = %{amount: Decimal.new("25.00"), description: "Return merchandise", merchant_name: nil}
      cc = %{account_type: "credit_card"}
      assert BankAccounts.detect_default_type(txn, cc) == "refund"
    end

    test "returns other when amount is nil" do
      txn = %{amount: nil, description: "Something", merchant_name: nil}
      assert BankAccounts.detect_default_type(txn) == "other"
    end

    test "handles nil bank_account gracefully" do
      txn = %{amount: Decimal.new("-10.00"), description: "Test", merchant_name: nil}
      assert BankAccounts.detect_default_type(txn, nil) == "expense"
    end

    test "combines description and merchant_name for keyword detection" do
      txn = %{amount: Decimal.new("-5.00"), description: "OVERDRAFT", merchant_name: "Bank"}
      assert BankAccounts.detect_default_type(txn) == "bank_fee"
    end
  end
end

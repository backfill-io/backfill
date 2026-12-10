# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.BankAccounts do
  @moduledoc """
  Display helpers specific to bank accounts and transactions.

  Provides icon names, background colors, and status formatting
  for bank account types and transaction statuses.
  """

  # Account Type Display

  @doc """
  Returns the Heroicon name for a bank account type.

  ## Examples

      iex> account_type_icon("checking")
      "hero-banknotes"

      iex> account_type_icon("credit_card")
      "hero-credit-card"
  """
  def account_type_icon("checking"), do: "hero-banknotes"
  def account_type_icon("savings"), do: "hero-banknotes"
  def account_type_icon("credit_card"), do: "hero-credit-card"
  def account_type_icon("line_of_credit"), do: "hero-credit-card"
  def account_type_icon("loan"), do: "hero-document-text"
  def account_type_icon("investment"), do: "hero-chart-bar"
  def account_type_icon("other"), do: "hero-building-library"
  def account_type_icon(_), do: "hero-building-library"

  @doc """
  Returns Tailwind CSS classes for the background color of an account type icon.

  ## Examples

      iex> account_type_bg("checking")
      "bg-success/10 text-success"
  """
  def account_type_bg("checking"), do: "bg-success/10 text-success"
  def account_type_bg("savings"), do: "bg-info/10 text-info"
  def account_type_bg("credit_card"), do: "bg-warning/10 text-warning"
  def account_type_bg("line_of_credit"), do: "bg-warning/10 text-warning"
  def account_type_bg("loan"), do: "bg-error/10 text-error"
  def account_type_bg("investment"), do: "bg-primary/10 text-primary"
  def account_type_bg(_), do: "bg-base-200 text-base-content/60"

  # Transaction Status Display

  @doc """
  Returns Tailwind CSS classes for a transaction status badge.

  ## Examples

      iex> transaction_status_classes("posted")
      "bg-success/20 text-success"
  """
  def transaction_status_classes("posted"), do: "bg-success/20 text-success"
  def transaction_status_classes("pending"), do: "bg-warning/20 text-warning"
  def transaction_status_classes("reconciled"), do: "bg-info/20 text-info"
  def transaction_status_classes("excluded"), do: "bg-base-300 text-base-content/50"
  def transaction_status_classes(_), do: "bg-base-200 text-base-content/60"

  @doc """
  Returns the display label for a transaction status.
  """
  def transaction_status_label("posted"), do: "Posted"
  def transaction_status_label("pending"), do: "Pending"
  def transaction_status_label("reconciled"), do: "Reconciled"
  def transaction_status_label("excluded"), do: "Excluded"
  def transaction_status_label(status), do: String.capitalize(status || "Unknown")

  # Transaction Display Name

  @doc """
  Returns the display name for a bank transaction.

  Prefers `description` over `merchant_name` since description is typically
  more specific/meaningful. Falls back to the provided default if both are nil/empty.

  ## Examples

      iex> transaction_display_name(%{description: "Office Supplies", merchant_name: "Amazon"})
      "Office Supplies"

      iex> transaction_display_name(%{description: nil, merchant_name: "Starbucks"})
      "Starbucks"

      iex> transaction_display_name(%{description: "", merchant_name: ""}, "Unknown")
      "Unknown"
  """
  def transaction_display_name(txn, fallback \\ "—")

  def transaction_display_name(%{description: desc}, _fallback)
      when is_binary(desc) and desc != "" do
    String.capitalize(desc)
  end

  def transaction_display_name(%{merchant_name: merchant}, _fallback)
      when is_binary(merchant) and merchant != "" do
    String.capitalize(merchant)
  end

  def transaction_display_name(_, fallback), do: fallback

  # Transaction Type Display

  @doc """
  Returns a human-readable label for a transaction type.
  """
  def transaction_type_label("expense"), do: "Expense"
  def transaction_type_label("deposit"), do: "Deposit"
  def transaction_type_label("transfer_in"), do: "Transfer In"
  def transaction_type_label("transfer_out"), do: "Transfer Out"
  def transaction_type_label("credit_card_payment"), do: "CC Payment"
  def transaction_type_label("bank_fee"), do: "Bank Fee"
  def transaction_type_label("refund"), do: "Refund"
  def transaction_type_label("invoice_payment"), do: "Invoice Payment"
  def transaction_type_label("bill_payment"), do: "Bill Payment"
  def transaction_type_label("other"), do: "Other"
  def transaction_type_label(nil), do: "Uncategorized"
  def transaction_type_label(type), do: String.capitalize(type)

  @doc "Uses the feed direction to suggest a type when the transaction is uncategorized."
  def categorization_type(%{transaction_type: type} = transaction, bank_account)
      when type in [nil, "", "other"],
      do: detect_default_type(transaction, bank_account)

  def categorization_type(%{transaction_type: type}, _bank_account), do: type

  @doc """
  Detects the default transaction type based on amount, account type, and description.

  For bank accounts (checking/savings):
  - Negative amounts → "expense"
  - Positive amounts → "deposit"

  For credit cards:
  - Negative amounts → "credit_card_charge" (purchases)
  - Positive amounts with payment keywords → "credit_card_payment"
  - Positive amounts without payment keywords → "refund"

  Optionally accepts a bank_account as second parameter for account-type-aware detection.
  """
  def detect_default_type(transaction, bank_account \\ nil)

  def detect_default_type(%{amount: amount} = txn, bank_account) when not is_nil(amount) do
    is_credit_card = is_credit_card_account?(bank_account)
    is_positive = not Decimal.negative?(amount)
    description = get_transaction_description(txn)

    cond do
      # Credit card with negative amount = charge/purchase
      is_credit_card and not is_positive ->
        "credit_card_charge"

      # Credit card with positive amount - check for payment keywords
      is_credit_card and is_positive and is_payment_description?(description) ->
        "credit_card_payment"

      # Credit card with positive amount without payment keywords = refund
      is_credit_card and is_positive ->
        "refund"

      # Bank account with positive amount - check for transfer keywords
      is_positive and is_transfer_description?(description) ->
        "transfer_in"

      # Bank account defaults
      is_positive ->
        "deposit"

      # Negative amount on bank account - check for fee keywords
      is_fee_description?(description) ->
        "bank_fee"

      true ->
        "expense"
    end
  end

  def detect_default_type(_, _), do: "other"

  defp is_credit_card_account?(nil), do: false
  defp is_credit_card_account?(%{account_type: "credit_card"}), do: true
  defp is_credit_card_account?(_), do: false

  defp get_transaction_description(%{description: desc, merchant_name: merchant}) do
    "#{desc || ""} #{merchant || ""}" |> String.upcase()
  end

  defp get_transaction_description(_), do: ""

  @payment_keywords ~w(PAYMENT AUTOPAY AUTO-PAY AUTOMATIC\ PAYMENT BILL\ PAY BILLPAY ACH\ PAYMENT ONLINE\ PAYMENT)

  defp is_payment_description?(description) do
    Enum.any?(@payment_keywords, &String.contains?(description, &1))
  end

  @transfer_keywords ~w(TRANSFER XFER ACH\ CREDIT WIRE)

  defp is_transfer_description?(description) do
    Enum.any?(@transfer_keywords, &String.contains?(description, &1))
  end

  @fee_keywords ~w(FEE CHARGE SERVICE\ CHARGE OVERDRAFT NSF MONTHLY\ FEE MAINTENANCE)

  defp is_fee_description?(description) do
    Enum.any?(@fee_keywords, &String.contains?(description, &1))
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Matching.InvoiceMatcher do
  @moduledoc """
  Matches bank transactions to invoices/payments using amount and date heuristics.

  This module provides suggestions for matching incoming deposits to outstanding
  invoices based on:
  1. Amount matching (with configurable tolerance)
  2. Date proximity (payment within a window of invoice document date)
  3. Customer/description hints

  ## Usage

      InvoiceMatcher.find_matching_invoices(bank_transaction, tenant, actor: actor)
      InvoiceMatcher.suggest_matches(bank_transaction, tenant, actor: actor)

  Matches are returned as suggestions - the user must confirm the link.
  """

  import Ash.Expr, only: [expr: 1]

  alias Backfill.Finance.BankTransactionMutationService
  alias Backfill.Resources.Finance.BankTransaction

  require Ash.Query

  @default_amount_tolerance_percent 0.02
  @default_date_window_days 30

  @doc """
  Finds invoices that might match a bank deposit.

  Returns a list of potential matches with confidence scores.

  Options:
  - `:actor` - Current actor for invoice and customer reads
  - `:amount_tolerance` - Percentage tolerance for amount matching (default: 2%)
  - `:date_window_days` - Days to look back for invoices (default: 30)
  - `:limit` - Maximum number of suggestions to return (default: 5)
  """
  def suggest_matches(%BankTransaction{} = txn, tenant, opts \\ []) do
    # Only look for invoice matches on deposits (positive amounts)
    if match_candidate?(txn) do
      find_matching_invoices(txn, tenant, opts)
    else
      {:ok, []}
    end
  end

  @doc """
  Finds invoices with matching amounts within the date window.

  Returns:
  {:ok, [%{invoice: invoice, confidence: float, match_reasons: [atom]}]}
  """
  def find_matching_invoices(%BankTransaction{} = txn, tenant, opts \\ []) do
    tolerance = Keyword.get(opts, :amount_tolerance, @default_amount_tolerance_percent)
    date_window = Keyword.get(opts, :date_window_days, @default_date_window_days)
    limit = Keyword.get(opts, :limit, 5)

    txn_amount = Decimal.abs(txn.amount)
    txn_date = DateTime.to_date(txn.posted_at)
    start_date = Date.add(txn_date, -date_window)

    # Calculate amount bounds for tolerance matching
    lower_bound = Decimal.mult(txn_amount, Decimal.sub(1, Decimal.from_float(tolerance)))
    upper_bound = Decimal.mult(txn_amount, Decimal.add(1, Decimal.from_float(tolerance)))

    read_opts = [actor: opts[:actor], tenant: tenant.id, authorize?: true]

    case get_unpaid_invoices_in_range(read_opts, start_date, txn_date, lower_bound, upper_bound) do
      {:ok, invoices} ->
        matches =
          invoices
          |> Enum.map(fn invoice -> score_match(txn, invoice, tolerance) end)
          |> Enum.sort_by(& &1.confidence, :desc)
          |> Enum.take(limit)

        {:ok, matches}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Links a bank transaction to explicitly selected invoices through the atomic
  bank mutation service.

  Creates a Payment record, allocates to the given invoices, creates `:settles`
  edges (payment → invoice), and returns the payment so the caller can link the
  bank transaction to the payment's version.

  ## Parameters

  - `txn` - The bank transaction (deposit)
  - `tenant` - The tenant struct
  - `allocations` - Map of exact tenant-owned Invoice UUID => allocated Decimal amount

  ## Returns

  - `{:ok, payment}` on success
  - `{:error, reason}` on failure
  """
  def link_to_invoice(%BankTransaction{} = txn, tenant, allocations, opts \\ [])
      when is_map(allocations) and is_list(opts) do
    opts =
      opts
      |> Keyword.put_new(:surface, :ui)
      |> Keyword.put_new(:executor_id, "Backfill.Matching.InvoiceMatcher/link_to_invoice")

    BankTransactionMutationService.apply_to_invoices(txn, allocations, tenant, opts)
  end

  # Check if transaction is a candidate for invoice matching
  defp match_candidate?(txn) do
    # Must be a deposit (positive amount)
    # Must not be excluded
    # Must not already be categorized as something specific
    # Should not look like a transfer
    Decimal.positive?(txn.amount) and
      txn.status != :excluded and
      txn.transaction_type in [nil, "other", "deposit"] and
      not looks_like_transfer?(txn)
  end

  defp looks_like_transfer?(txn) do
    desc = String.downcase(txn.description || "")
    merchant = String.downcase(txn.merchant_name || "")

    String.contains?(desc, ["transfer", "xfer"]) or
      String.contains?(merchant, ["transfer", "xfer"])
  end

  defp get_unpaid_invoices_in_range(read_opts, start_date, end_date, lower_bound, upper_bound) do
    due = expr(balance_due || total_amount - (amount_paid || 0))

    query =
      Backfill.Resources.Finance.Invoice
      |> Ash.Query.filter(approval_status in [:draft, :approved])
      |> Ash.Query.filter(is_nil(payment_status) or payment_status in [:unpaid, :partially_paid])
      |> Ash.Query.filter(document_date >= ^start_date and document_date <= ^end_date)
      |> Ash.Query.filter(^due > 0 and ^due >= ^lower_bound and ^due <= ^upper_bound)
      |> Ash.Query.load([:customer])
      |> Ash.Query.sort(document_date: :desc)

    Ash.read(query, read_opts)
  end

  defp amount_due(invoice),
    do: invoice.balance_due || Decimal.sub(invoice.total_amount, invoice.amount_paid || 0)

  defp score_match(txn, invoice, tolerance) do
    txn_amount = Decimal.abs(txn.amount)
    invoice_amount = amount_due(invoice)

    # Exact amount match gets highest score
    amount_diff = Decimal.abs(Decimal.sub(txn_amount, invoice_amount))
    amount_diff_pct = Decimal.div(amount_diff, invoice_amount) |> Decimal.to_float()

    {confidence, reasons} =
      cond do
        Decimal.equal?(amount_diff, Decimal.new(0)) ->
          # Exact match
          {0.5, [:exact_amount]}

        amount_diff_pct <= tolerance / 2 ->
          # Very close match
          {0.4, [:close_amount]}

        true ->
          # Within tolerance but not close
          {0.2, [:amount_in_range]}
      end

    # Date proximity scoring
    txn_date = DateTime.to_date(txn.posted_at)
    days_apart = Date.diff(txn_date, invoice.document_date)

    {confidence, reasons} =
      cond do
        days_apart in 0..7 ->
          # Very recent invoice
          {confidence + 0.3, [:recent_invoice | reasons]}

        days_apart in 0..14 ->
          # Moderately recent
          {confidence + 0.2, [:within_two_weeks | reasons]}

        true ->
          {confidence + 0.1, reasons}
      end

    # Customer name matching (if available)
    {confidence, reasons} =
      if customer_matches?(txn, invoice) do
        {confidence + 0.2, [:customer_match | reasons]}
      else
        {confidence, reasons}
      end

    %{
      invoice: invoice,
      amount_due: invoice_amount,
      confidence: min(confidence, 1.0),
      match_reasons: reasons,
      amount_difference: amount_diff,
      days_apart: days_apart
    }
  end

  defp customer_matches?(txn, invoice) do
    # Try to match customer name in transaction description
    case invoice.customer do
      nil ->
        false

      customer ->
        customer_name = String.downcase(customer.name || "")
        txn_desc = String.downcase(txn.description || "")
        txn_merchant = String.downcase(txn.merchant_name || "")

        customer_name != "" and
          (String.contains?(txn_desc, customer_name) or
             String.contains?(txn_merchant, customer_name))
    end
  end
end

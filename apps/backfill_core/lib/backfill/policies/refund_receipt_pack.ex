# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.RefundReceiptPack do
  @moduledoc """
  Policy Pack to transform refund receipt canonical documents into journal entries.

  Creates balanced journal entries for cash refunds to customers:
  - Refund Expense debit (or Revenue contra) for refund amount
  - Cash/Bank credit for refund amount

  Refund receipts represent actual cash disbursements to customers,
  distinct from credit memos which only adjust receivables.
  """

  @behaviour Backfill.Policies.Registry

  alias Backfill.Policies.CreditApplicationGuard
  alias Backfill.Policies.DimensionExtractor
  alias Backfill.Policies.JournalParty

  import Backfill.Policies.PackHelpers

  @impl true
  def execute(canonical_version, config) do
    with :ok <- validate_canonical(canonical_version),
         :ok <-
           CreditApplicationGuard.validate(
             canonical_version,
             "payment_id",
             "original_payment_currency"
           ),
         {:ok, account_map} <- resolve_account_codes(config, canonical_version),
         {:ok, entry_attrs} <- build_journal_entry(canonical_version, config),
         {:ok, lines} <- build_journal_lines(canonical_version, account_map),
         :ok <- validate_balance(lines) do
      {:ok,
       %{
         entry: entry_attrs,
         lines: declare_valuation_with_residual(lines, canonical_version, config)
       }}
    end
  end

  # Validate that required slots have accounts assigned.
  # Uses account_map which has both id and code for each slot.
  defp resolve_account_codes(config, canonical_version) do
    map = validate_account_map(config)

    required_slots =
      if cash_account_id(canonical_version) do
        ["refund_expense"]
      else
        ["refund_expense", "cash"]
      end

    validate_required_slots(map, required_slots)
  end

  defp build_journal_entry(canonical_version, config) do
    entry_date = entry_date(canonical_version)

    customer_name = JournalParty.customer_name(canonical_version.payload, config)

    reason =
      get_in(canonical_version.payload, ["reason"]) ||
        "Refund"

    {:ok,
     %{
       entry_date: entry_date,
       memo: "#{reason} to #{customer_name}",
       status: :draft
     }}
  end

  defp build_journal_lines(canonical_version, account_map) do
    total = get_total_amount_with_fallback(canonical_version)

    # Refund Expense debit line
    expense_line = %{
      account_id: get_in(account_map, ["refund_expense", :id]),
      debit_amount: total,
      credit_amount: nil,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Refund Expense",
      line_number: 1
    }

    # Cash/Bank credit line
    cash_line = %{
      account_id: cash_account_id(canonical_version) || get_in(account_map, ["cash", :id]),
      debit_amount: nil,
      credit_amount: total,
      source_version_id: canonical_version.id,
      source_line_id: nil,
      dimensions: build_dimensions(canonical_version),
      memo: "Cash Refund",
      line_number: 2
    }

    {:ok, [expense_line, cash_line]}
  end

  defp cash_account_id(canonical_version) do
    payload = canonical_version.payload || %{}
    non_empty(payload["deposit_to_account_id"]) || non_empty(payload["deposit_account_id"])
  end

  defp non_empty(value) when is_binary(value) and value != "", do: value
  defp non_empty(_), do: nil

  defp build_dimensions(canonical_version) do
    # Build context for additional dimensions from refund-specific fields
    context = %{}
    invoice_id = get_in(canonical_version.payload, ["invoice_id"])
    payment_id = get_in(canonical_version.payload, ["payment_id"])

    context = if invoice_id, do: Map.put(context, "invoice_id", invoice_id), else: context
    context = if payment_id, do: Map.put(context, "payment_id", payment_id), else: context

    DimensionExtractor.build_header_line_dimensions(canonical_version, context)
  end
end

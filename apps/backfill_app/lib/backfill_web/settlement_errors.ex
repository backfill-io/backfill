# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettlementErrors do
  @moduledoc "Stable API and browser messages for settlement invariant failures."

  alias Backfill.Ledger.PeriodLock.PeriodClosedError

  @errors %{
    invoice_busy: {:conflict, "Invoice is being updated. Please retry."},
    invoice_separate_approval_required:
      {:conflict, "This company requires separate submission and approval"},
    duplicate_payment:
      {:conflict,
       "A payment matches this deposit. Review the existing receipt before recording another."},
    vendor_credit_bill_changed:
      {:conflict, "This bill has changed. Reopen it and review the current balance."},
    vendor_credit_approval_required:
      {:conflict, "The vendor credit must be approved before you can apply it."},
    vendor_credit_allocation_exceeds_vendor_bill_balance:
      {:conflict, "The credit exceeds the balance due. Review the bill and try again."},
    vendor_bill_busy: {:conflict, "Bill is being updated. Please retry."},
    invoice_has_settlements:
      {:conflict,
       "Remove payments or credits before voiding this invoice or changing its currency."},
    vendor_bill_has_settlements:
      {:conflict, "Remove payments or credits before voiding this bill or changing its currency."},
    invoice_voided_payment_forbidden:
      {:conflict, "Payments cannot be applied to a voided invoice."},
    vendor_bill_voided_payment_forbidden:
      {:conflict, "Payments cannot be applied to a voided bill."},
    invoice_total_below_live_payment:
      {:conflict, "Invoice total cannot be less than its paid amount."},
    vendor_bill_total_below_live_payment:
      {:conflict, "Bill total cannot be less than its paid amount."},
    payment_invoice_settlement_projection_unreconciled:
      {:conflict, "Reconcile the invoice's existing payments before changing its allocations."},
    bill_payment_vendor_bill_settlement_projection_unreconciled:
      {:conflict, "Reconcile the bill's existing payments before changing its allocations."},
    payment_allocation_currency_mismatch:
      {:invalid_payload,
       %{allocations: "Payment and invoice currencies must match the company currency."}},
    invalid_dimensions:
      {:invalid_payload, %{dimensions: "Enter valid values for all required payment dimensions."}},
    bill_payment_allocation_currency_mismatch:
      {:invalid_payload,
       %{allocations: "Payment and bill currencies must match the company currency."}},
    payment_allocation_amount_mismatch:
      {:invalid_payload, %{allocations: "Allocation amounts must use the same currency units."}},
    bill_payment_allocation_amount_mismatch:
      {:invalid_payload, %{allocations: "Allocation amounts must use the same currency units."}},
    payment_allocation_valuation_unsupported:
      {:invalid_payload,
       %{
         allocations:
           "Automatic allocations support only the company currency without valuation snapshots."
       }},
    bill_payment_allocation_valuation_unsupported:
      {:invalid_payload,
       %{
         allocations:
           "Automatic allocations support only the company currency without valuation snapshots."
       }}
  }

  @messages Map.new(@errors, fn {code, error} -> {Atom.to_string(code), error} end)

  @doc "Extracts a known invariant error without exposing arbitrary workflow details."
  def fetch({:processing_failed, reason}), do: fetch(reason)
  def fetch(%{detail: reason}), do: fetch(reason)
  def fetch(%{reason: reason}), do: fetch(reason)
  def fetch(%{message: reason}), do: fetch(reason)
  def fetch(reason) when is_atom(reason), do: Map.fetch(@errors, reason)
  def fetch(":" <> reason), do: Map.fetch(@messages, reason)
  def fetch(reason) when is_binary(reason), do: Map.fetch(@messages, reason)
  def fetch(_reason), do: :error

  @doc "Returns a safe browser message, falling back for unrelated failures."
  def message(%PeriodClosedError{reason: reason}, _fallback), do: reason

  def message(reason, fallback) do
    case fetch(reason) do
      {:ok, {:conflict, message}} -> message
      {:ok, {:invalid_payload, %{allocations: message}}} -> message
      {:ok, {:invalid_payload, %{dimensions: message}}} -> message
      :error -> fallback
    end
  end
end

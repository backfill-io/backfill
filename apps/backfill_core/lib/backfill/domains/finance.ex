# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Domains.Finance do
  @moduledoc """
  Domain for core financial document resources.

  Includes invoices, payments, customers, items, expenses, and sales receipts.
  """
  use Ash.Domain, otp_app: :backfill_core

  authorization do
    authorize(:when_requested)
  end

  resources do
    resource Backfill.Resources.Finance.ExchangeRate do
      define(:create_exchange_rate, action: :create)
      define(:list_exchange_rates, action: :read)
      define(:deactivate_exchange_rate, action: :deactivate)
    end

    # ── Core Document Types ──────────────────────────────────────────────

    resource Backfill.Resources.Finance.Invoice do
      define(:get_canonical_invoice, action: :read, get_by: [:id])
      define(:list_canonical_invoices, action: :read)
      define(:list_payment_invoices, action: :eligible_for_payment)
      define(:update_invoice, action: :update)
      define(:mark_invoice_paid, action: :mark_paid)
      define(:attach_invoice_file, action: :attach_file)
      define(:set_invoice_pdf, action: :set_generated_pdf)
      define(:update_invoice_balance, action: :update_balance)
      define(:void_invoice, action: :void)
      define(:submit_invoice, action: :submit_for_approval)
      define(:approve_invoice, action: :approve)
      define(:reject_invoice, action: :reject)
    end

    resource Backfill.Resources.Finance.Customer do
      define(:create_canonical_customer, action: :ingest)
      define(:get_canonical_customer, action: :read, get_by: [:id])
      define(:list_canonical_customers, action: :read)
      define(:list_customers_by_source, action: :by_source, args: [:source_system])
      define(:find_customer_by_email, action: :by_email, args: [:email])
      define(:search_customers, action: :search, args: [:query])
    end

    resource Backfill.Resources.Finance.Item do
      define(:create_canonical_item, action: :ingest)
      define(:get_canonical_item, action: :read, get_by: [:id])
      define(:list_canonical_items, action: :read)
      define(:list_items_by_source, action: :by_source, args: [:source_system])
      define(:list_items_by_type, action: :by_item_type, args: [:item_type])
      define(:list_active_items_by_source, action: :active_by_source, args: [:source_system])
      define(:search_items, action: :search, args: [:query])
    end

    resource Backfill.Resources.Finance.Payment do
      define(:get_canonical_payment, action: :read, get_by: [:id])
      define(:list_canonical_payments, action: :read)
      define(:void_payment, action: :void)
    end

    resource Backfill.Resources.Finance.Proposal do
      define(:submit_external_proposal,
        action: :submit_external,
        default_options: [authorize?: true]
      )

      define(:create_proposal, action: :create, default_options: [authorize?: true])
      define(:update_proposal, action: :update, default_options: [authorize?: true])
      define(:get_proposal, action: :read, get_by: [:id], default_options: [authorize?: true])
      define(:list_proposals, action: :read, default_options: [authorize?: true])
    end

    resource Backfill.Resources.Finance.RecurringTemplate do
      define(:create_recurring_template, action: :create)
      define(:get_recurring_template, action: :read, get_by: [:id])
      define(:list_recurring_templates, action: :read)
      define(:list_due_recurring_templates, action: :due, args: [:as_of])
      define(:update_recurring_template, action: :update)
      define(:record_recurring_run, action: :record_run)
      define(:pause_recurring_template, action: :pause)
      define(:resume_recurring_template, action: :resume)
      define(:destroy_recurring_template, action: :destroy)
    end

    # ── Addresses ─────────────────────────────────────────────────────────

    resource Backfill.Resources.Finance.Address do
      define(:create_address, action: :create)
      define(:upsert_address, action: :upsert)
      define(:update_address, action: :update)
      define(:destroy_address, action: :destroy)
      define(:get_address, action: :read, get_by: [:id])
      define(:list_addresses, action: :read)

      define(:list_addresses_for_entity,
        action: :for_entity,
        args: [:addressable_type, :addressable_id]
      )

      define(:get_default_billing_address,
        action: :default_billing,
        args: [:addressable_type, :addressable_id]
      )

      define(:get_default_shipping_address,
        action: :default_shipping,
        args: [:addressable_type, :addressable_id]
      )
    end

    # ── Expenses & Sales Receipts ────────────────────────────────────────

    resource Backfill.Resources.Finance.Expense do
      define(:update_expense, action: :update)
      define(:get_expense, action: :read, get_by: [:id])
      define(:list_expenses, action: :read)
      define(:list_expenses_by_status, action: :by_status, args: [:status])
      define(:list_expenses_by_category, action: :by_category, args: [:category])
      define(:list_expenses_in_date_range, action: :in_date_range, args: [:start_date, :end_date])
      define(:list_pending_ocr_expenses, action: :pending_ocr)

      define(:find_expense_for_bank_transaction,
        action: :for_bank_transaction,
        args: [:bank_transaction_id]
      )

      define(:list_expenses_for_bank_transactions,
        action: :for_bank_transactions,
        args: [:bank_transaction_ids]
      )

      define(:submit_expense, action: :submit)
      define(:approve_expense, action: :approve)
      define(:reject_expense, action: :reject)
      define(:void_expense, action: :void)
      define(:categorize_expense, action: :categorize)
      define(:attach_expense_receipt, action: :attach_receipt)
      define(:link_expense_to_bank_transaction, action: :link_bank_transaction)
      define(:destroy_expense, action: :destroy)
    end

    resource Backfill.Resources.Finance.SalesReceipt do
      define(:update_sales_receipt, action: :update)
      define(:get_sales_receipt, action: :read, get_by: [:id])
      define(:list_sales_receipts, action: :read)
      define(:list_sales_receipts_by_status, action: :by_status, args: [:status])

      define(:list_sales_receipts_in_date_range,
        action: :in_date_range,
        args: [:start_date, :end_date]
      )

      define(:find_sales_receipt_by_source, action: :by_source, args: [:source_id])

      define(:list_sales_receipts_for_bank_transactions,
        action: :for_bank_transactions,
        args: [:bank_transaction_ids]
      )

      define(:submit_sales_receipt, action: :submit_for_approval)
      define(:approve_sales_receipt, action: :approve)
      define(:reject_sales_receipt, action: :reject)
      define(:void_sales_receipt, action: :void)
      define(:destroy_sales_receipt, action: :destroy)
    end
  end
end

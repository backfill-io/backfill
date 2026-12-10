# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Domains.Banking do
  @moduledoc """
  Domain for banking and bank feed resources.

  Includes bank accounts, bank transactions, transaction rules,
  bank reconciliations, and bank transfers.
  """
  use Ash.Domain, otp_app: :backfill_core

  authorization do
    authorize(:when_requested)
  end

  resources do
    # ── Bank Feed ──────────────────────────────────────────────────────

    resource Backfill.Resources.Finance.BankAccount do
      define(:financial_connections_link_candidates,
        action: :financial_connections_link_candidates,
        args: [:provider_id, :institution, :mask, :type]
      )

      define(:create_bank_account, action: :create)
      define(:ingest_bank_account, action: :ingest)
      define(:update_bank_account, action: :update)
      define(:delete_bank_account, action: :destroy)
      define(:get_bank_account, action: :read, get_by: [:id])
      define(:list_bank_accounts, action: :read)
      define(:list_active_bank_accounts, action: :active)
      define(:record_bank_import, action: :record_import)
      define(:update_bank_balance, action: :update_balance)
      define(:observe_bank_balance, action: :observe_balance)
      define(:unlink_bank_account, action: :unlink)
    end

    resource Backfill.Resources.Finance.BankTransaction do
      define(:create_bank_transaction, action: :create)
      define(:ingest_bank_transaction, action: :ingest)
      define(:update_bank_transaction, action: :update)
      define(:get_bank_transaction, action: :read, get_by: [:id])
      define(:list_bank_transactions, action: :read)
      define(:list_pending_bank_transactions, action: :pending)
      define(:list_bank_transactions_needing_attention, action: :needs_attention)
      define(:list_posted_bank_transactions, action: :posted)

      define(:list_posted_expenses_needing_linked_document,
        action: :posted_expenses_without_linked_document
      )

      define(:list_unmatched_bank_transactions, action: :unmatched)

      define(:list_bank_transactions_for_account,
        action: :for_bank_account,
        args: [:bank_account_id]
      )

      define(:list_bank_transactions_in_date_range,
        action: :in_date_range,
        args: [:bank_account_id, :start_date, :end_date]
      )

      define(:categorize_bank_transaction, action: :categorize)
      define(:link_bank_transaction_version, action: :link_version)
      define(:reconcile_bank_transaction, action: :reconcile)
      define(:unreconcile_bank_transaction, action: :unreconcile)
      define(:exclude_bank_transaction, action: :exclude)
      define(:unpost_bank_transaction, action: :unpost)
    end

    resource Backfill.Resources.Finance.BankTransactionRule do
      define(:create_bank_transaction_rule, action: :create)
      define(:update_bank_transaction_rule, action: :update)
      define(:get_bank_transaction_rule, action: :read, get_by: [:id])
      define(:list_bank_transaction_rules, action: :read)
      define(:list_enabled_bank_transaction_rules, action: :enabled_rules)

      define(:list_bank_transaction_rules_for_account,
        action: :for_bank_account,
        args: [:bank_account_id]
      )

      define(:record_bank_transaction_rule_match, action: :record_match)
      define(:destroy_bank_transaction_rule, action: :destroy)
    end

    # ── Bank Reconciliations ─────────────────────────────────────────

    resource Backfill.Resources.Finance.BankReconciliation do
      define(:create_bank_reconciliation, action: :create)
      define(:update_bank_reconciliation, action: :update)
      define(:get_bank_reconciliation, action: :read, get_by: [:id])
      define(:list_bank_reconciliations, action: :read)

      define(:list_bank_reconciliations_for_account,
        action: :for_bank_account,
        args: [:bank_account_id]
      )

      define(:create_gl_reconciliation, action: :create_for_gl_account)

      define(:open_feed_reconciliation,
        action: :open_for_bank_account,
        args: [:bank_account_id],
        get?: true,
        not_found_error?: false
      )

      define(:open_gl_reconciliation,
        action: :open_for_gl_account,
        args: [:gl_account_id],
        get?: true,
        not_found_error?: false
      )

      define(:last_completed_gl_reconciliation,
        action: :last_completed_for_gl_account,
        args: [:gl_account_id],
        get?: true,
        not_found_error?: false
      )

      define(:discard_gl_reconciliation, action: :discard_gl_draft)

      define(:list_gl_reconciliations_for_account,
        action: :for_gl_account,
        args: [:gl_account_id]
      )

      define(:list_in_progress_reconciliations, action: :in_progress)

      define(:add_reconciled_transaction,
        action: :add_reconciled_transaction,
        args: [:transaction_id]
      )

      define(:remove_reconciled_transaction,
        action: :remove_reconciled_transaction,
        args: [:transaction_id]
      )

      define(:complete_bank_reconciliation, action: :complete)
      define(:destroy_bank_reconciliation, action: :destroy)
    end

    resource Backfill.Resources.Finance.BankTransfer do
      define(:create_bank_transfer, action: :create)
      define(:update_bank_transfer, action: :update)
      define(:get_bank_transfer, action: :read, get_by: [:id])
      define(:list_bank_transfers, action: :read)
      define(:list_bank_transfers_by_status, action: :by_status, args: [:status])

      define(:list_bank_transfers_in_date_range,
        action: :in_date_range,
        args: [:start_date, :end_date]
      )

      define(:list_bank_transfers_for_account, action: :for_account, args: [:account_id])
      define(:find_bank_transfer_by_source, action: :by_source, args: [:source_id])

      define(:list_bank_transfers_for_bank_transactions,
        action: :for_bank_transactions,
        args: [:bank_transaction_ids]
      )

      define(:approve_bank_transfer, action: :approve)
      define(:void_bank_transfer, action: :void)
      define(:destroy_bank_transfer, action: :destroy)
    end

    resource Backfill.Resources.Finance.Deposit do
      define(:create_canonical_deposit, action: :ingest)
      define(:get_canonical_deposit, action: :read, get_by: [:id])
      define(:list_canonical_deposits, action: :read)
    end
  end
end

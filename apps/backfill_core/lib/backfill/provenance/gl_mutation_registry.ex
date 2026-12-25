# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.GlMutationRegistry do
  @moduledoc """
  Code-owned authority for GL mutation resources, actions, and ingress.

  The canonical resource set is intentionally limited to resources with a
  workflow/reactor boundary that creates a canonical version and dispatches a
  journal-producing policy. Other policy-backed document types remain explicit
  posting sources, and manual journal commands remain an explicit command set;
  neither category is allowed to silently change the canonical resource count.

  The registry tracks whether each source is enabled and whether it uses the
  atomic provenance writer. Disabled sources keep an explicit entry so their
  deployment status can be checked independently of source removal.
  """

  alias Ash.Resource.Info, as: ResourceInfo
  alias Backfill.Policies.Registry, as: PolicyRegistry
  alias Backfill.Provenance.GlMutationRegistry.WebMutators
  alias Backfill.Provenance.ResourceContract

  @canonical_ids [
    :invoice,
    :expense,
    :payment,
    :bill_payment,
    :sales_receipt,
    :vendor_bill,
    :bank_transfer,
    :credit_memo,
    :deposit,
    :refund_receipt,
    :vendor_credit
  ]

  @resources [
    %{
      id: :invoice,
      name: "Invoice",
      path_key: "invoice",
      resource: Backfill.Resources.Finance.Invoice,
      workflow: Backfill.Inbound.Finance.InvoiceWorkflow,
      reactor: Backfill.Inbound.Finance.InvoiceReactor,
      # Reads actor-scoped accepted command input; does not execute a mutation.
      workflow_read_only_helpers: [:retry_update_payload],
      workflow_actions: [
        :process,
        :process_recurring_occurrence,
        :update,
        :perform_action,
        :post,
        :perform_bulk_action,
        :submit,
        :approve,
        :reject,
        :void,
        :mark_paid,
        :delete
      ],
      legacy_action_mappings: [update_balance: :update_balance],
      ash_posting_actions: [
        destroy: :destroy,
        update: :update,
        void: :update,
        update_balance: :update,
        mark_paid: :update,
        mark_partially_paid: :update,
        submit_for_approval: :update,
        approve: :update,
        reject: :update,
        create: :create,
        ingest_invoice: :create,
        ingest_invoice_update: :update
      ],
      ash_non_posting_actions: [
        backfill_rollups: :update,
        attach_file: :update,
        set_generated_pdf: :update
      ],
      direct_domain_calls: [
        :update_invoice,
        :update_invoice_balance,
        :mark_invoice_paid,
        :void_invoice,
        :submit_invoice,
        :approve_invoice,
        :reject_invoice
      ],
      document_types: ["invoice", "finance.invoice"],
      provenance_spec: Backfill.Provenance.Specs.Invoice,
      provenance_canonical_document_type: "finance.invoice",
      provenance_legacy_document_types: ["invoice"],
      posting_policy: Backfill.Policies.InvoicePack,
      ingress_families: [
        :operator_demo,
        :assistant,
        :financial_proposals,
        :live_view,
        :document_review_approval,
        :rest_api,
        :connector_sync_job_backed,
        :connector_webhook,
        :recurring_template_invoice,
        :opening_balance,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :expense,
      name: "Expense",
      path_key: "expense",
      resource: Backfill.Resources.Finance.Expense,
      workflow: Backfill.Inbound.Finance.ExpenseWorkflow,
      reactor: Backfill.Inbound.Finance.ExpenseReactor,
      workflow_actions: [
        :process,
        :update,
        :perform_action,
        :post,
        :submit,
        :approve,
        :reject,
        :void,
        :delete
      ],
      legacy_action_mappings: [
        categorize: :categorize,
        link_bank_transaction: :link_bank_transaction
      ],
      ash_posting_actions: [
        destroy: :destroy,
        create: :create,
        ingest: :create,
        ingest_occurrence: :create,
        update: :update,
        submit: :update,
        approve: :update,
        reject: :update,
        void: :update,
        categorize: :update,
        link_bank_transaction: :update
      ],
      ash_non_posting_actions: [backfill_rollups: :update, attach_receipt: :update],
      direct_domain_calls: [
        :create_expense,
        :update_expense,
        :submit_expense,
        :approve_expense,
        :reject_expense,
        :void_expense,
        :categorize_expense,
        :link_expense_to_bank_transaction,
        :destroy_expense
      ],
      document_types: ["expense", "finance.expense"],
      provenance_spec: Backfill.Provenance.Specs.Expense,
      provenance_canonical_document_type: "finance.expense",
      provenance_legacy_document_types: [],
      posting_policy: Backfill.Policies.ExpensePack,
      ingress_families: [
        :operator_demo,
        :live_view,
        :document_review_approval,
        :rest_api,
        :connector_sync_expense,
        :connector_sync,
        :connector_webhook,
        :extension_sdk,
        :quarantine,
        :bank_linked_document,
        :payment_matching,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :payment,
      name: "Payment",
      path_key: "payment",
      resource: Backfill.Resources.Finance.Payment,
      workflow: Backfill.Inbound.Finance.PaymentWorkflow,
      reactor: Backfill.Inbound.Finance.PaymentReactor,
      workflow_actions: [:process, :confirm, :perform_action, :perform_bulk_action],
      legacy_action_mappings: [void: :void],
      ash_posting_actions: [
        destroy: :destroy,
        update: :update,
        complete: :update,
        void: :update,
        link_to_payout: :update,
        ingest: :create
      ],
      ash_non_posting_actions: [],
      direct_domain_calls: [:void_payment],
      document_types: ["payment", "finance.payment"],
      provenance_spec: Backfill.Provenance.Specs.Payment,
      provenance_canonical_document_type: "finance.payment",
      provenance_legacy_document_types: ["payment"],
      posting_policy: Backfill.Policies.PaymentPack,
      ingress_families: [
        :financial_proposals,
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :payment_link_webhook,
        :bank_linked_document,
        :payment_matching
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :bill_payment,
      name: "BillPayment",
      path_key: "bill_payment",
      resource: Backfill.Resources.Finance.BillPayment,
      workflow: Backfill.Inbound.Finance.BillPaymentWorkflow,
      reactor: Backfill.Inbound.Finance.BillPaymentReactor,
      workflow_actions: [:process, :update, :delete],
      legacy_action_mappings: [],
      ash_posting_actions: [destroy: :destroy, update: :update, void: :update, ingest: :create],
      ash_non_posting_actions: [],
      direct_domain_calls: [:create_canonical_bill_payment, :update_bill_payment],
      document_types: ["bill_payment", "finance.bill_payment"],
      provenance_spec: Backfill.Provenance.Specs.BillPayment,
      provenance_canonical_document_type: "finance.bill_payment",
      provenance_legacy_document_types: ["bill_payment"],
      posting_policy: Backfill.Policies.BillPaymentPack,
      ingress_families: [
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :bank_linked_document,
        :payment_matching,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :sales_receipt,
      name: "SalesReceipt",
      path_key: "sales_receipt",
      resource: Backfill.Resources.Finance.SalesReceipt,
      workflow: Backfill.Inbound.Finance.SalesReceiptWorkflow,
      reactor: Backfill.Inbound.Finance.SalesReceiptReactor,
      workflow_actions: [
        :process,
        :perform_action,
        :post,
        :update,
        :submit,
        :approve,
        :reject,
        :void,
        :delete
      ],
      legacy_action_mappings: [],
      ash_posting_actions: [
        destroy: :destroy,
        create: :create,
        update: :update,
        ingest: :create,
        submit_for_approval: :update,
        approve: :update,
        reject: :update,
        void: :update
      ],
      ash_non_posting_actions: [backfill_rollups: :update],
      direct_domain_calls: [
        :create_sales_receipt,
        :update_sales_receipt,
        :submit_sales_receipt,
        :approve_sales_receipt,
        :reject_sales_receipt,
        :void_sales_receipt,
        :destroy_sales_receipt
      ],
      document_types: ["sales_receipt", "finance.sales_receipt"],
      provenance_spec: Backfill.Provenance.Specs.SalesReceipt,
      provenance_canonical_document_type: "finance.sales_receipt",
      provenance_legacy_document_types: ["sales_receipt"],
      posting_policy: Backfill.Policies.SalesReceiptPack,
      ingress_families: [
        :operator_demo,
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :bank_linked_document,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :vendor_bill,
      name: "VendorBill",
      path_key: "vendor_bill",
      resource: Backfill.Resources.Finance.VendorBill,
      workflow: Backfill.Inbound.Finance.VendorBillWorkflow,
      reactor: Backfill.Inbound.Finance.VendorBillReactor,
      # Reads actor-scoped accepted command input; does not execute a mutation.
      workflow_read_only_helpers: [:retry_update_payload],
      workflow_actions: [
        :process_recurring_occurrence,
        :process,
        :update,
        :submit,
        :approve,
        :reject,
        :void,
        :delete
      ],
      legacy_action_mappings: [update_payment_balance: :update_payment_balance],
      ash_posting_actions: [
        destroy: :destroy,
        ingest: :create,
        update: :update,
        submit_for_approval: :update,
        approve: :update,
        reject: :update,
        void: :update,
        update_payment_balance: :update
      ],
      ash_non_posting_actions: [backfill_rollups: :update],
      direct_domain_calls: [
        :create_canonical_vendor_bill,
        :update_canonical_vendor_bill,
        :submit_vendor_bill,
        :approve_vendor_bill,
        :reject_vendor_bill,
        :void_vendor_bill
      ],
      document_types: ["vendor_bill", "finance.vendor_bill"],
      provenance_spec: Backfill.Provenance.Specs.VendorBill,
      provenance_canonical_document_type: "finance.vendor_bill",
      provenance_legacy_document_types: ["vendor_bill"],
      posting_policy: Backfill.Policies.VendorBillPack,
      ingress_families: [
        :operator_demo,
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :recurring_template,
        :opening_balance,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :bank_transfer,
      name: "BankTransfer",
      path_key: "bank_transfer",
      resource: Backfill.Resources.Finance.BankTransfer,
      workflow: Backfill.Inbound.Finance.BankTransferWorkflow,
      reactor: Backfill.Inbound.Finance.BankTransferReactor,
      workflow_actions: [
        :process,
        :update,
        :approve,
        :void,
        :delete,
        :perform_action,
        :perform_bulk_action
      ],
      legacy_action_mappings: [approve: :approve, void: :void],
      ash_posting_actions: [
        destroy: :destroy,
        ingest: :create,
        create: :create,
        update: :update,
        approve: :update,
        void: :update
      ],
      ash_non_posting_actions: [],
      direct_domain_calls: [
        :create_bank_transfer,
        :update_bank_transfer,
        :approve_bank_transfer,
        :void_bank_transfer,
        :destroy_bank_transfer
      ],
      document_types: ["bank_transfer", "finance.bank_transfer"],
      provenance_spec: Backfill.Provenance.Specs.BankTransfer,
      provenance_canonical_document_type: "finance.bank_transfer",
      provenance_legacy_document_types: ["bank_transfer"],
      posting_policy: Backfill.Policies.BankTransferPack,
      ingress_families: [
        :live_view,
        :rest_api,
        :connector_sync_job_backed,
        :connector_sync,
        :connector_webhook,
        :extension_sdk,
        :quarantine,
        :bank_linked_document,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :credit_memo,
      name: "CreditMemo",
      path_key: "credit_memo",
      resource: Backfill.Resources.Finance.CreditMemo,
      workflow: Backfill.Inbound.Finance.CreditMemoWorkflow,
      reactor: Backfill.Inbound.Finance.CreditMemoReactor,
      workflow_actions: [
        :process,
        :update,
        :perform_action,
        :post,
        :perform_bulk_action,
        :apply_credit,
        :unapply_credit,
        :submit,
        :approve,
        :reject,
        :void,
        :delete
      ],
      legacy_action_mappings: [
        update_application_balance: :update_application_balance,
        refresh_ingest_application_balance: :refresh_ingest_application_balance
      ],
      ash_posting_actions: [
        destroy: :destroy,
        update: :update,
        void: :update,
        submit_for_approval: :update,
        approve: :update,
        reject: :update,
        update_application_balance: :update,
        refresh_ingest_application_balance: :update,
        ingest: :create
      ],
      ash_non_posting_actions: [backfill_rollups: :update],
      direct_domain_calls: [
        :create_canonical_credit_memo,
        :update_canonical_credit_memo,
        :submit_credit_memo,
        :approve_credit_memo,
        :reject_credit_memo,
        :void_credit_memo
      ],
      document_types: ["credit_memo", "finance.credit_memo"],
      provenance_spec: Backfill.Provenance.Specs.CreditMemo,
      provenance_canonical_document_type: "finance.credit_memo",
      provenance_legacy_document_types: ["credit_memo"],
      posting_policy: Backfill.Policies.CreditMemoPack,
      ingress_families: [
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :opening_balance,
        :payment_matching,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :deposit,
      name: "Deposit",
      path_key: "deposit",
      resource: Backfill.Resources.Finance.Deposit,
      workflow: Backfill.Inbound.Finance.DepositWorkflow,
      reactor: Backfill.Inbound.Finance.DepositReactor,
      workflow_actions: [:process, :update, :void, :delete, :perform_action],
      legacy_action_mappings: [],
      ash_posting_actions: [destroy: :destroy, update: :update, void: :update, ingest: :create],
      ash_non_posting_actions: [],
      direct_domain_calls: [:create_canonical_deposit, :update_canonical_deposit],
      document_types: ["deposit", "finance.deposit"],
      provenance_spec: Backfill.Provenance.Specs.Deposit,
      provenance_canonical_document_type: "finance.deposit",
      provenance_legacy_document_types: ["deposit"],
      posting_policy: Backfill.Policies.DepositPack,
      ingress_families: [
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :bank_linked_document,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :refund_receipt,
      name: "RefundReceipt",
      path_key: "refund_receipt",
      resource: Backfill.Resources.Finance.RefundReceipt,
      workflow: Backfill.Inbound.Finance.RefundReceiptWorkflow,
      reactor: Backfill.Inbound.Finance.RefundReceiptReactor,
      workflow_actions: [:process, :update, :delete, :perform_action],
      legacy_action_mappings: [transition_status: :transition_status, void: :void],
      ash_posting_actions: [
        destroy: :destroy,
        update: :update,
        transition_status: :update,
        void: :update,
        ingest: :create
      ],
      ash_non_posting_actions: [backfill_rollups: :update],
      direct_domain_calls: [:create_canonical_refund_receipt],
      document_types: ["refund_receipt", "finance.refund_receipt"],
      provenance_spec: Backfill.Provenance.Specs.RefundReceipt,
      provenance_canonical_document_type: "finance.refund_receipt",
      provenance_legacy_document_types: ["refund_receipt"],
      posting_policy: Backfill.Policies.RefundReceiptPack,
      ingress_families: [
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    },
    %{
      id: :vendor_credit,
      name: "VendorCredit",
      path_key: "vendor_credit",
      resource: Backfill.Resources.Finance.VendorCredit,
      workflow: Backfill.Inbound.Finance.VendorCreditWorkflow,
      reactor: Backfill.Inbound.Finance.VendorCreditReactor,
      workflow_actions: [
        :process,
        :update,
        :submit,
        :approve,
        :reject,
        :void,
        :delete,
        :perform_action,
        :post,
        :perform_bulk_action,
        :apply_credit,
        :unapply_credit
      ],
      legacy_action_mappings: [
        submit: :submit_for_approval,
        approve: :approve,
        reject: :reject,
        void: :void,
        update_application_balance: :update_application_balance,
        refresh_ingest_application_balance: :refresh_ingest_application_balance
      ],
      ash_posting_actions: [
        destroy: :destroy,
        create: :create,
        update: :update,
        ingest: :create,
        submit_for_approval: :update,
        approve: :update,
        reject: :update,
        void: :update,
        update_application_balance: :update,
        refresh_ingest_application_balance: :update
      ],
      ash_non_posting_actions: [backfill_rollups: :update],
      direct_domain_calls: [
        :create_canonical_vendor_credit,
        :create_vendor_credit,
        :update_vendor_credit,
        :submit_vendor_credit,
        :approve_vendor_credit,
        :reject_vendor_credit,
        :void_vendor_credit
      ],
      document_types: ["vendor_credit", "finance.vendor_credit"],
      provenance_spec: Backfill.Provenance.Specs.VendorCredit,
      provenance_canonical_document_type: "finance.vendor_credit",
      provenance_legacy_document_types: ["vendor_credit"],
      posting_policy: Backfill.Policies.VendorCreditPack,
      ingress_families: [
        :live_view,
        :rest_api,
        :connector_sync,
        :connector_webhook,
        :opening_balance,
        :payment_matching,
        :tombstone
      ],
      provenance_status: :implemented,
      production_disposition: :enabled
    }
  ]

  @manual_journal %{
    id: :journal_entry,
    name: "JournalEntry",
    resource: Backfill.Resources.Finance.JournalEntry,
    workflow: Backfill.Inbound.Finance.JournalEntryWorkflow,
    reactor: Backfill.Inbound.Finance.ManualJournalEntryReactor,
    actions: [
      :create,
      :create_system,
      :update_draft,
      :post,
      :update_memo,
      :delete_draft,
      :reverse
    ],
    public_helpers: [:validate, :to_resource_attrs],
    ingress_families: [
      :financial_proposals,
      :live_view,
      :rest_api,
      :manual_journal,
      :internal_automation
    ],
    document_types: ["finance.manual_journal_entry"],
    provenance_spec: Backfill.Provenance.Specs.ManualJournalEntry,
    provenance_canonical_document_type: "finance.manual_journal_entry",
    provenance_legacy_document_types: [],
    provenance_status: :implemented,
    production_disposition: :enabled
  }

  @posting_sources [
    %{
      id: :payout,
      resource: Backfill.Resources.Finance.Payout,
      document_types: ["payout", "finance.payout", "stripe.payout"],
      policy: Backfill.Policies.PayoutPack,
      ingress_family: :connector_sync,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled,
      reason: "Stripe connector ingestion is retired; existing financial records remain readable."
    },
    %{
      id: :stripe_fee,
      resource: Backfill.Resources.Finance.StripeFee,
      document_types: ["stripe_fee", "finance.stripe_fee", "stripe.fee"],
      policy: Backfill.Policies.StripeFeePack,
      ingress_family: :connector_sync,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled,
      reason: "Stripe connector ingestion is retired; existing financial records remain readable."
    },
    %{
      id: :dispute,
      resource: Backfill.Resources.Finance.Dispute,
      document_types: ["dispute", "finance.dispute", "stripe.dispute"],
      policy: Backfill.Policies.DisputePack,
      ingress_family: :connector_sync,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled,
      reason: "Stripe connector ingestion is retired; existing financial records remain readable."
    },
    %{
      id: :transfer,
      document_types: ["transfer", "finance.transfer", "stripe.transfer"],
      policy: Backfill.Policies.TransferPack,
      ingress_family: :connector_sync,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled
    },
    %{
      id: :adjustment,
      resource: Backfill.Resources.Finance.Adjustment,
      document_types: ["adjustment", "finance.adjustment"],
      policy: Backfill.Policies.AdjustmentPack,
      ingress_family: :connector_sync,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled,
      reason: "Stripe connector ingestion is retired; existing financial records remain readable."
    },
    %{
      id: :payout_reversal,
      resource: Backfill.Resources.Finance.PayoutReversal,
      document_types: ["payout_reversal", "finance.payout_reversal", "stripe.payout_reversal"],
      policy: Backfill.Policies.PayoutReversalPack,
      ingress_family: :connector_sync,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled,
      reason: "Stripe connector ingestion is retired; existing financial records remain readable."
    },
    %{
      id: :bank_transaction,
      document_types: ["bank_transaction", "finance.bank_transaction"],
      policy: Backfill.Policies.BankTransactionPack,
      ingress_family: :bank_linked_document,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled,
      reason:
        "the authenticated bank boundary always selects a registered target workflow; the legacy raw BankTransaction policy-input fallback has no enabled caller"
    },
    %{
      id: :income,
      document_types: ["income", "finance.income", "finance.sales_receipt.manual"],
      policy: Backfill.Policies.IncomePack,
      ingress_family: :bank_linked_document,
      provenance_status: :mapped_legacy,
      production_disposition: :disabled,
      reason:
        "bank deposits now use the registered Deposit workflow; the legacy Income policy-input fallback has no enabled caller"
    },
    %{
      id: :fx_revaluation,
      document_types: ["fx_revaluation"],
      policy: Backfill.Policies.FxRevaluationPack,
      ingress_family: :internal_automation,
      ingress_families: [:manual_fx, :internal_automation],
      provenance_contract: %{
        host: Mix.Tasks.Backfill.Fx.Revaluation,
        occurrence: Backfill.Provenance.FxRevaluationOccurrence,
        request_resource: Backfill.Resources.Finance.FxRevaluationRequest,
        reversal_worker: Backfill.Workers.FxRevaluationReversalWorker,
        run_resource: Backfill.Resources.Finance.FxRevaluationRun,
        writer: Backfill.Finance.FxRevaluationWriter
      },
      provenance_status: :implemented,
      production_disposition: :enabled
    }
  ]

  # Exact row authority for the coverage matrix. This is intentionally a
  # literal inventory rather than a projection derived from the workflows.
  # New public/workflow/Ash actions therefore fail registry validation until
  # their covered or disabled ingress disposition is reviewed explicitly.
  @registered_action_inventory %{
    adjustment: [:post],
    bank_transaction: [:post],
    bank_transfer: [
      :approve,
      :bulk_approve,
      :bulk_void,
      :create,
      :delete,
      :destroy,
      :ingest,
      :perform_action,
      :perform_bulk_action,
      :process,
      :update,
      :void
    ],
    bill_payment: [:apply, :create, :delete, :destroy, :ingest, :process, :update, :void],
    credit_memo: [
      :apply,
      :apply_credit,
      :approve,
      :bulk_void,
      :create,
      :delete,
      :destroy,
      :ingest,
      :perform_action,
      :perform_bulk_action,
      :post,
      :process,
      :refresh_ingest_application_balance,
      :reject,
      :submit,
      :submit_for_approval,
      :unapply,
      :unapply_credit,
      :update,
      :update_application_balance,
      :void
    ],
    deposit: [:create, :delete, :destroy, :ingest, :perform_action, :process, :update, :void],
    dispute: [:post],
    expense: [
      :approve,
      :categorize,
      :create,
      :delete,
      :destroy,
      :ingest,
      :ingest_occurrence,
      :link_bank_transaction,
      :perform_action,
      :post,
      :process,
      :reject,
      :submit,
      :update,
      :void
    ],
    fx_revaluation: [:post],
    income: [:post],
    invoice: [
      :approve,
      :confirm,
      :create,
      :delete,
      :destroy,
      :ingest_invoice,
      :ingest_invoice_update,
      :mark_paid,
      :mark_partially_paid,
      :perform_action,
      :perform_bulk_action,
      :post,
      :process,
      :process_recurring_occurrence,
      :reject,
      :submit,
      :submit_for_approval,
      :update,
      :update_balance,
      :void
    ],
    journal_entry: [
      :create,
      :create_system,
      :delete_draft,
      :post,
      :reverse,
      :update_draft,
      :update_memo
    ],
    payment: [
      :apply,
      :bulk_assign_deposit_account,
      :complete,
      :confirm,
      :create,
      :delete,
      :destroy,
      :ingest,
      :link_to_payout,
      :perform_action,
      :perform_bulk_action,
      :process,
      :update,
      :void
    ],
    payout: [:post],
    payout_reversal: [:post],
    refund_receipt: [
      :complete,
      :create,
      :delete,
      :destroy,
      :ingest,
      :perform_action,
      :process,
      :transition_status,
      :update,
      :void
    ],
    sales_receipt: [
      :approve,
      :create,
      :delete,
      :destroy,
      :ingest,
      :perform_action,
      :post,
      :process,
      :reject,
      :submit,
      :submit_for_approval,
      :update,
      :void
    ],
    stripe_fee: [:post],
    transfer: [:post],
    vendor_bill: [
      :approve,
      :create,
      :delete,
      :destroy,
      :ingest,
      :post,
      :process,
      :process_recurring_occurrence,
      :reject,
      :submit,
      :submit_for_approval,
      :update,
      :update_payment_balance,
      :void
    ],
    vendor_credit: [
      :apply,
      :apply_credit,
      :approve,
      :bulk_void,
      :create,
      :delete,
      :destroy,
      :ingest,
      :perform_action,
      :perform_bulk_action,
      :post,
      :process,
      :refresh_ingest_application_balance,
      :reject,
      :submit,
      :submit_for_approval,
      :unapply,
      :unapply_credit,
      :update,
      :update_application_balance,
      :void
    ]
  }

  @ingress_families [
    %{
      id: :operator_demo,
      surface: :operator,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        invoice: [:create],
        expense: [:create],
        sales_receipt: [:create],
        vendor_bill: [:create]
      },
      identity_source: "demo company, versioned operator fixture and document number",
      reason: nil,
      path_prefixes: ["ops/demo.exs"]
    },
    %{
      id: :assistant,
      surface: :ui,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{invoice: [:create]},
      identity_source: "authenticated actor and persisted assistant turn command key",
      reason: nil,
      path_prefixes: ["apps/backfill_core/lib/backfill/assistant/commands.ex"]
    },
    %{
      id: :financial_proposals,
      surface: :ui,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        invoice: [:create],
        journal_entry: [:create, :update_draft, :post],
        payment: [:apply]
      },
      identity_source:
        "authenticated actor, persisted proposal command key, reviewed payload digest, and locked target revision",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/financial_proposals/invoice_import.ex",
        "apps/backfill_core/lib/backfill/financial_proposals/journal.ex",
        "apps/backfill_core/lib/backfill/financial_proposals/payment.ex"
      ]
    },
    %{
      id: :synthetic_scenario,
      surface: :testing,
      status: :covered,
      production_disposition: :non_production,
      identity_source: "scenario run id, frozen clock, and deterministic step index",
      reason: nil,
      path_prefixes: ["apps/backfill_core/lib/backfill/testing/step_adapter.ex"]
    },
    %{
      id: :live_view,
      surface: :ui,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        credit_memo: [
          :create,
          :update,
          :submit,
          :post,
          :approve,
          :reject,
          :void,
          :delete,
          :bulk_void,
          :apply,
          :unapply
        ],
        invoice: [:create, :update, :submit, :approve, :reject, :void, :mark_paid, :delete],
        expense: [:create, :update, :submit, :approve, :reject, :void, :categorize],
        payment: [:create, :update, :void, :delete, :bulk_assign_deposit_account],
        bank_transfer: [:create, :update, :approve, :void, :bulk_approve, :bulk_void],
        bill_payment: [:create],
        deposit: [:create, :update, :void],
        journal_entry: [:create, :update_draft, :post, :update_memo, :delete_draft, :reverse],
        refund_receipt: [:create, :update, :complete, :void],
        sales_receipt: [:create, :update, :post, :submit, :approve, :reject],
        vendor_bill: [:create, :update, :submit, :post, :approve, :reject, :void],
        vendor_credit: [
          :create,
          :update,
          :submit,
          :post,
          :approve,
          :reject,
          :void,
          :delete,
          :bulk_void,
          :apply,
          :unapply
        ]
      },
      identity_source:
        "authenticated actor plus server-owned Invoice, Expense, Payment, BankTransfer, CreditMemo, Deposit, Manual JournalEntry, RefundReceipt, SalesReceipt, VendorBill, VendorCredit, and BillPayment form/lifecycle/application commands; resource-specific bulk groups use deterministic per-target occurrences and signed recovery identity",
      reason:
        "enabled ordinary Invoice, Expense, Payment, BankTransfer, CreditMemo, Deposit, Manual JournalEntry, RefundReceipt, SalesReceipt, VendorBill, VendorCredit, and BillPayment user mutations are covered; every other generated action row is explicitly disabled",
      path_prefixes: ["apps/backfill_app/lib/backfill_web/live/"]
    },
    %{
      id: :document_review_approval,
      surface: :ui,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{invoice: [:create], expense: [:create]},
      identity_source:
        "authenticated actor and request/session plus exact inbox task, upload/file digest, extraction evidence, authoritative account/customer/vendor UUID reads, and empty target head",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/inbox/document_approval.ex",
        "apps/backfill_app/lib/backfill_web/live/inbox/document_review_handlers.ex"
      ]
    },
    %{
      id: :rest_api,
      surface: :api,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        invoice: [
          :create,
          :update,
          :submit,
          :approve,
          :reject,
          :void,
          :mark_paid,
          :confirm,
          :delete
        ],
        expense: [:create, :update, :submit, :approve, :reject, :void, :delete],
        payment: [:create, :complete],
        bank_transfer: [:create, :update, :delete],
        bill_payment: [:create, :update, :delete],
        deposit: [:create, :update, :void, :delete],
        journal_entry: [:create, :update_draft, :post, :update_memo, :delete_draft],
        credit_memo: [:create, :update, :submit, :approve, :reject, :void, :delete],
        refund_receipt: [:create, :update, :delete],
        sales_receipt: [:create, :update, :submit, :approve, :reject, :void, :delete],
        vendor_bill: [:create, :update, :delete, :submit, :approve, :reject, :void],
        vendor_credit: [:create, :update, :delete]
      },
      identity_source:
        "authenticated API actor plus strict Idempotency-Key or Plug.RequestId command identity for covered Invoice, Expense, Payment, BankTransfer, CreditMemo, Deposit, Manual JournalEntry, RefundReceipt, SalesReceipt, VendorBill, VendorCredit, and BillPayment commands",
      reason:
        "ordinary Invoice, Expense, Payment, BankTransfer, CreditMemo, Deposit, Manual JournalEntry, RefundReceipt, SalesReceipt, VendorBill, VendorCredit, and BillPayment REST mutations are covered; every other generated action row is explicitly disabled",
      path_prefixes: [
        "apps/backfill_app/lib/backfill_web/controllers/api/",
        "apps/backfill_core/lib/backfill/inbound/finance/invoice_approval.ex"
      ]
    },
    %{
      id: :connector_sync_expense,
      surface: :connector,
      status: :disabled,
      production_disposition: :disabled,
      identity_source: "immutable historical connector and extension evidence",
      reason:
        "Executable extension ingress was removed; native imports currently accept bank records only",
      path_prefixes: []
    },
    %{
      id: :connector_sync_job_backed,
      surface: :connector,
      status: :disabled,
      production_disposition: :disabled,
      identity_source: "immutable historical connector and extension evidence",
      reason:
        "Executable extension ingress was removed; native imports currently accept bank records only",
      path_prefixes: []
    },
    %{
      id: :connector_sync,
      surface: :connector,
      status: :disabled,
      production_disposition: :disabled,
      identity_source: "immutable historical connector and extension evidence",
      reason:
        "Executable extension ingress was removed; native imports currently accept bank records only",
      path_prefixes: []
    },
    %{
      id: :connector_webhook,
      surface: :connector,
      status: :disabled,
      production_disposition: :disabled,
      identity_source: "immutable historical connector and extension evidence",
      reason:
        "Executable extension ingress was removed; native imports currently accept bank records only",
      path_prefixes: []
    },
    %{
      id: :payment_link_webhook,
      surface: :webhook,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{payment: [:update]},
      identity_source:
        "verified platform Stripe delivery, persisted checkout-session/payment-link sidecar, exact Payment and Invoice heads, and deterministic provider event identity",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/extensions/payment_links/webhook.ex"
      ]
    },
    %{
      id: :extension_sdk,
      surface: :extension,
      status: :disabled,
      production_disposition: :disabled,
      identity_source: "immutable historical connector and extension evidence",
      reason:
        "Executable extension ingress was removed; native imports currently accept bank records only",
      path_prefixes: []
    },
    %{
      id: :quarantine,
      surface: :repair,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      identity_source: "quarantine record and optional actor",
      reason:
        "generic GL retry and resubmit fail closed without canonical, mutation, journal, quarantine, or inbox state changes; review and history remain available",
      path_prefixes: ["apps/backfill_core/lib/backfill/quarantine.ex"]
    },
    %{
      id: :bank_linked_document,
      surface: :system,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        expense: [:create, :update, :void],
        payment: [:create, :update, :apply, :void],
        bill_payment: [:create, :update, :apply, :void],
        deposit: [:create, :update, :void],
        bank_transfer: [:create, :update, :void]
      },
      identity_source:
        "authenticated actor request, server-owned request/batch item identity and order, exact BankTransaction head, BankAccount and Account UUID reads, explicit selected resource heads and allocations, immutable posting attempt, and exact reversal edge authority",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/inbound/finance/bank_transaction_",
        "apps/backfill_core/lib/backfill/inbound/finance/linked_document_factory.ex",
        "apps/backfill_core/lib/backfill/documents/bank_transaction_",
        "apps/backfill_core/lib/backfill/finance/bank_transaction_",
        "apps/backfill_core/lib/backfill/matching/bill_matcher.ex",
        "apps/backfill_core/lib/backfill/matching/invoice_matcher.ex",
        "apps/backfill_core/lib/backfill/workers/bank_transaction_",
        "apps/backfill_app/lib/backfill_web/live/bank_accounts_",
        "apps/backfill_app/lib/backfill_web/live/dashboard_live.ex"
      ]
    },
    %{
      id: :recurring_template_invoice,
      surface: :system,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{invoice: [:create]},
      identity_source:
        "scheduler-owned tenant/template UUID, exact persisted scheduled occurrence, versioned template-state digest, and stable system executor contract",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/workers/recurring_template_scheduler.ex",
        "apps/backfill_core/lib/backfill/workers/recurring_template_instantiate_worker.ex",
        "apps/backfill_core/lib/backfill/provenance/recurring_invoice_occurrence.ex"
      ]
    },
    %{
      id: :recurring_template,
      surface: :system,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{vendor_bill: [:create]},
      identity_source:
        "scheduler-owned tenant/template UUID, exact persisted scheduled occurrence, versioned template-state digest, and stable system executor contract",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/workers/recurring_template_scheduler.ex",
        "apps/backfill_core/lib/backfill/workers/recurring_template_instantiate_worker.ex",
        "apps/backfill_core/lib/backfill/inbound/finance/vendor_bill_workflow.ex",
        "apps/backfill_core/lib/backfill/provenance/recurring_vendor_bill_occurrence.ex"
      ]
    },
    %{
      id: :payment_matching,
      surface: :system,
      status: :legacy_unsupported,
      production_disposition: :disabled,
      identity_source:
        "retained context-free compatibility entry points with no production caller",
      reason:
        "explicit bank InvoiceMatcher and BillMatcher commands are covered by bank_linked_document; source inventory proves no enabled production caller remains on the context-free PaymentService compatibility path",
      path_prefixes: [
        "apps/backfill_core/lib/backfill/finance/payment_service.ex",
        "apps/backfill_core/lib/backfill/matching/"
      ]
    },
    %{
      id: :opening_balance,
      surface: :system,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        invoice: [:create],
        credit_memo: [:create],
        vendor_bill: [:create],
        vendor_credit: [:create]
      },
      identity_source:
        "tenant, customer or vendor UUID, as-of date, currency, equity account UUID, and stable opening-balance command identity",
      reason: nil,
      path_prefixes: ["apps/backfill_core/lib/backfill/finance/opening_balance_service.ex"]
    },
    %{
      id: :tombstone,
      surface: :system,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      identity_source: "voiding document and source operation",
      reason:
        "all GL tombstone semantics are owned by authenticated resource roots; the generic GL fallback fails closed while its non-GL and explicit non-production scenario behavior remains available",
      path_prefixes: [
        "apps/backfill_core/lib/backfill/documents/tombstone.ex",
        "apps/backfill_core/lib/backfill/changes/tombstone_after_void.ex",
        "apps/backfill_core/lib/backfill/resources/finance/"
      ]
    },
    %{
      id: :manual_journal,
      surface: :ui,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        journal_entry: [:create, :update_draft, :post, :update_memo, :delete_draft, :reverse]
      },
      identity_source:
        "authenticated actor, tenant, exact target/head, stable caller or signed-form command key, stable line identity, and exact source evidence when applicable",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/inbound/finance/journal_entry_workflow.ex",
        "apps/backfill_app/lib/backfill_web/controllers/api/journal_entries/",
        "apps/backfill_app/lib/backfill_web/live/inbox/document_review_handlers.ex",
        "apps/backfill_app/lib/backfill_web/live/ledger_explorer_live/"
      ]
    },
    %{
      id: :manual_fx,
      surface: :cli,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{fx_revaluation: [:post]},
      identity_source:
        "tenant-bound API client, opaque command-key digest, exact period and close state, UUID accounts, source journals, exchange-rate rows, policy configuration, release, generated entries, and request/run/reversal evidence",
      reason: nil,
      path_prefixes: [
        "apps/backfill_core/lib/backfill/finance/fx_revaluation.ex",
        "apps/backfill_core/lib/backfill/workers/fx_revaluation_reversal_worker.ex",
        "apps/backfill_core/lib/mix/tasks/backfill.fx.revaluation.ex"
      ]
    },
    %{
      id: :internal_automation,
      surface: :system,
      status: :covered,
      production_disposition: :enabled,
      residual_action_disposition: :disabled,
      covered_resource_actions: %{
        fx_revaluation: [:post],
        journal_entry: [:create_system]
      },
      identity_source:
        "authenticated tenant-bound API client plus persisted operator request, exact command/config/release/source/generated-entry digests, deterministic run occurrence, request-bound reversal evidence, or an exact LedgerCI scenario-run step context",
      reason:
        "manual FX post, scheduled reversal, and LedgerCI journal probes are covered; every other generated automation action is explicitly disabled, while payment-link completion remains in its signed webhook family",
      path_prefixes: [
        "apps/backfill_core/lib/backfill/inbound/finance/journal_entry_workflow.ex",
        "apps/backfill_core/lib/backfill/extensions/payment_links.ex",
        "apps/backfill_core/lib/backfill/finance/fx_revaluation.ex",
        "apps/backfill_core/lib/backfill/finance/fx_revaluation_operator.ex",
        "apps/backfill_core/lib/backfill/finance/fx_revaluation_transaction.ex",
        "apps/backfill_core/lib/backfill/finance/fx_revaluation_writer.ex",
        "apps/backfill_core/lib/backfill/provenance/fx_revaluation_occurrence.ex",
        "apps/backfill_core/lib/backfill/workers/fx_revaluation_reversal_worker.ex",
        "apps/backfill_core/lib/backfill/testing/step_adapter.ex",
        "apps/backfill_core/lib/mix/tasks/backfill.fx.revaluation.ex"
      ]
    },
    %{
      id: :company_import,
      surface: :retired_import,
      status: :disabled,
      production_disposition: :disabled,
      identity_source: "none",
      reason: "Company archive import has no executable writer.",
      path_prefixes: []
    },
    %{
      id: :incident_repair,
      surface: :repair,
      status: :not_implemented,
      production_disposition: :disabled,
      identity_source: "authenticated approver, incident, and immutable correction plan",
      reason: "same-database forward-correction execution is not yet exposed as an ingress",
      path_prefixes: []
    }
  ]

  @invoice_connector_hosts []

  @invoice_recurring_hosts [
    %{
      id: :scheduler,
      module: Backfill.Workers.RecurringTemplateScheduler,
      path: "apps/backfill_core/lib/backfill/workers/recurring_template_scheduler.ex",
      entrypoints: [:perform],
      actions: [:create],
      ingress_family: :recurring_template_invoice,
      production_disposition: :enabled,
      provenance_status: :covered,
      identity_schema: "v1",
      resources: [:invoice]
    },
    %{
      id: :workflow_authenticated,
      module: Backfill.Inbound.Finance.InvoiceWorkflow,
      path: "apps/backfill_core/lib/backfill/inbound/finance/invoice_workflow.ex",
      entrypoints: [:process_recurring_occurrence],
      actions: [:create],
      ingress_family: :recurring_template_invoice,
      production_disposition: :enabled,
      provenance_status: :covered,
      identity_schema: "v1",
      resources: [:invoice]
    },
    %{
      id: :instantiate_worker_authenticated,
      module: Backfill.Workers.RecurringTemplateInstantiateWorker,
      path: "apps/backfill_core/lib/backfill/workers/recurring_template_instantiate_worker.ex",
      entrypoints: [:perform],
      actions: [:create],
      ingress_family: :recurring_template_invoice,
      production_disposition: :enabled,
      provenance_status: :covered,
      identity_schema: "v1",
      resources: [:invoice]
    }
  ]

  @vendor_bill_recurring_hosts [
    %{
      id: :scheduler,
      module: Backfill.Workers.RecurringTemplateScheduler,
      path: "apps/backfill_core/lib/backfill/workers/recurring_template_scheduler.ex",
      entrypoints: [:perform],
      actions: [:create],
      ingress_family: :recurring_template,
      production_disposition: :enabled,
      provenance_status: :covered,
      identity_schema: "v1",
      resources: [:vendor_bill]
    },
    %{
      id: :workflow_authenticated,
      module: Backfill.Inbound.Finance.VendorBillWorkflow,
      path: "apps/backfill_core/lib/backfill/inbound/finance/vendor_bill_workflow.ex",
      entrypoints: [:process_recurring_occurrence],
      actions: [:create],
      ingress_family: :recurring_template,
      production_disposition: :enabled,
      provenance_status: :covered,
      identity_schema: "v1",
      resources: [:vendor_bill]
    },
    %{
      id: :instantiate_worker_authenticated,
      module: Backfill.Workers.RecurringTemplateInstantiateWorker,
      path: "apps/backfill_core/lib/backfill/workers/recurring_template_instantiate_worker.ex",
      entrypoints: [:perform],
      actions: [:create],
      ingress_family: :recurring_template,
      production_disposition: :enabled,
      provenance_status: :covered,
      identity_schema: "v1",
      resources: [:vendor_bill]
    }
  ]

  @pipeline_dispositions [
    %{
      id: :quote,
      classification: :non_gl,
      document_types: ["quote", "finance.quote"],
      reason: "versioned workflow has no journal-producing policy"
    },
    %{
      id: :purchase_order,
      classification: :non_gl,
      document_types: ["purchase_order", "finance.purchase_order"],
      reason: "versioned workflow has no journal-producing policy"
    },
    %{
      id: :sales_order,
      classification: :non_gl,
      document_types: ["sales_order", "finance.sales_order"],
      reason: "versioned order has no journal-producing policy"
    },
    %{
      id: :bank_transaction,
      classification: :ingress,
      ingress_family: :bank_linked_document,
      reason:
        "authenticated bank commands enter one selected registered resource root with an atomic bank projection companion"
    }
  ]

  @allowed_direct_writers []

  @pipeline_internal_paths [
    "apps/backfill_core/lib/backfill/inbound/finance/reactor_helpers.ex",
    "apps/backfill_core/lib/backfill/changes/version_after_mutation.ex",
    "apps/backfill_core/lib/backfill/documents/versioned_line_items.ex",
    "apps/backfill_core/lib/backfill/documents/versioning.ex",
    "apps/backfill_core/lib/backfill/provenance/credit_memo_application.ex",
    "apps/backfill_core/lib/backfill/provenance/gl_mutation_registry.ex",
    "apps/backfill_core/lib/backfill/provenance/payment_application.ex"
  ]

  @pipeline_internal_path_patterns [~r{^apps/backfill_core/lib/backfill/policies/}]

  @retired_generic_invoice_source_paths [
    "apps/backfill_core/lib/backfill/connectors/generic/connector.ex",
    "apps/backfill_core/lib/backfill/connectors/generic/workflows/invoice.ex"
  ]

  @retired_source_paths [
    "apps/backfill_core/lib/backfill/export/company_importer.ex",
    "apps/backfill_core/lib/backfill/export/company_exporter.ex",
    "apps/backfill_core/lib/backfill/workers/company_import_worker.ex",
    "apps/backfill_core/lib/backfill/workers/company_export_worker.ex",
    "apps/backfill_core/lib/mix/tasks/backfill.test_company.round_trip.ex"
  ]

  @test_provenance_resources (if Application.compile_env(:backfill_core, :environment) == :test do
                                [
                                  %{
                                    id: :provenance_contract_fixture,
                                    resource: Backfill.Resources.Finance.Expense,
                                    reactor: Backfill.Testing.Provenance.ContractReactor,
                                    document_types: ["test.provenance_resource"],
                                    provenance_legacy_document_types: [],
                                    provenance_spec: Backfill.Testing.Provenance.ContractSpec,
                                    provenance_status: :implemented
                                  }
                                ]
                              else
                                []
                              end)

  @read_only_codecs [
    Backfill.Provenance.Codecs.Stripe.Payout,
    Backfill.Provenance.Codecs.Stripe.StripeFee,
    Backfill.Provenance.Codecs.Stripe.Dispute,
    Backfill.Provenance.Codecs.Stripe.Adjustment,
    Backfill.Provenance.Codecs.Stripe.PayoutReversal
  ]

  @provenance_cache_name :validated_provenance_registry

  @doc "Returns the authoritative canonical GL mutation resource inventory."
  @spec resources() :: [map()]
  def resources, do: @resources

  @doc "Returns the canonical resource IDs in stable accounting order."
  @spec canonical_ids() :: [atom()]
  def canonical_ids, do: @canonical_ids

  @doc "Returns every registry-activated provenance resource spec."
  @spec provenance_specs() :: [module()]
  def provenance_specs, do: provenance_cache().specs

  @doc "Returns whether a spec is activated by the code-owned resource registry."
  @spec registered_spec?(module()) :: boolean()
  def registered_spec?(spec), do: MapSet.member?(provenance_cache().spec_set, spec)

  @doc "Resolves one reviewed legacy document type to its canonical provenance identity."
  @spec fetch_document_type_transition(String.t()) ::
          {:ok, map()}
          | {:error, :document_type_alias_unknown | :document_type_alias_ambiguous}
  def fetch_document_type_transition(alias_type) when is_binary(alias_type) do
    matches =
      Enum.filter(document_type_transitions(), &(&1.from_document_type == alias_type))

    case matches do
      [transition] -> {:ok, transition}
      [] -> {:error, :document_type_alias_unknown}
      _ambiguous -> {:error, :document_type_alias_ambiguous}
    end
  end

  def fetch_document_type_transition(_alias_type),
    do: {:error, :document_type_alias_unknown}

  @doc "Returns the complete code-owned legacy document-type transition authority."
  @spec document_type_transitions() :: [map()]
  def document_type_transitions do
    Enum.flat_map(@resources, fn resource ->
      Enum.map(Map.get(resource, :provenance_legacy_document_types, []), fn legacy ->
        %{
          resource_id: resource.id,
          resource: resource.resource,
          from_document_type: legacy,
          to_document_type: resource.provenance_canonical_document_type
        }
      end)
    end)
  end

  @doc "Returns structural issues in code-owned legacy document-type transition authority."
  @spec document_type_transition_issues([map()]) :: [map()]
  def document_type_transition_issues(resources) when is_list(resources) do
    transitions =
      Enum.flat_map(resources, fn resource ->
        canonical = Map.get(resource, :provenance_canonical_document_type)

        Enum.map(Map.get(resource, :provenance_legacy_document_types, []), fn legacy ->
          %{resource: resource.id, legacy: legacy, canonical: canonical}
        end)
      end)

    malformed =
      Enum.flat_map(transitions, fn transition ->
        cond do
          not is_binary(transition.legacy) or String.trim(transition.legacy) == "" ->
            [%{kind: :invalid_provenance_legacy_document_type, resource: transition.resource}]

          not is_binary(transition.canonical) or String.trim(transition.canonical) == "" ->
            [%{kind: :missing_provenance_canonical_document_type, resource: transition.resource}]

          transition.legacy == transition.canonical ->
            [
              %{
                kind: :provenance_document_type_self_alias,
                resource: transition.resource,
                document_type: transition.legacy
              }
            ]

          true ->
            []
        end
      end)

    ambiguous =
      transitions
      |> Enum.group_by(& &1.legacy)
      |> Enum.flat_map(fn
        {_legacy, [_transition]} ->
          []

        {legacy, duplicates} ->
          [
            %{
              kind: :ambiguous_provenance_document_type_alias,
              document_type: legacy,
              resources: Enum.map(duplicates, & &1.resource)
            }
          ]
      end)

    malformed ++ ambiguous
  end

  @doc "Validates and caches the activated provenance registry for runtime dispatch."
  @spec initialize_provenance_cache!() :: :ok
  def initialize_provenance_cache! do
    case :persistent_term.get(provenance_cache_key(), :missing) do
      :missing ->
        cache = build_provenance_cache()

        if cache.issues == [] do
          :persistent_term.put(provenance_cache_key(), Map.delete(cache, :issues))
          :ok
        else
          raise ArgumentError,
                "invalid provenance resource registry: #{inspect(cache.issues)}"
        end

      _cache ->
        :ok
    end
  end

  @doc "Resolves an activated spec by resource id/module/reactor/document type/spec."
  @spec fetch_provenance_spec(term()) ::
          {:ok, module()} | {:error, :provenance_resource_not_registered}
  def fetch_provenance_spec(reference) do
    matches =
      Enum.filter(provenance_cache().resources, fn resource ->
        reference in [
          resource.id,
          resource.resource,
          resource.reactor,
          Map.get(resource, :provenance_spec)
        ] or reference in resource.document_types
      end)

    case matches do
      [%{provenance_spec: spec}] ->
        {:ok, spec}

      _missing_or_ambiguous ->
        {:error, :provenance_resource_not_registered}
    end
  end

  @doc "Validates one registry resource row through the production activation path."
  @spec validate_resource_spec_row(map()) :: :ok | {:error, [map()]}
  def validate_resource_spec_row(resource) when is_map(resource) do
    case resource_spec_issues(resource) do
      [] -> :ok
      issues -> {:error, issues}
    end
  end

  @doc "Resolves a stored-command codec without granting resource write admission."
  @spec fetch_provenance_codec(String.t()) ::
          {:ok, module()} | {:error, :command_codec_not_registered}
  def fetch_provenance_codec(codec_id) when is_binary(codec_id) do
    case Map.get(provenance_cache().codecs_by_id, codec_id, []) do
      [codec] -> {:ok, codec}
      _missing_or_ambiguous -> {:error, :command_codec_not_registered}
    end
  end

  def fetch_provenance_codec(_codec_id),
    do: {:error, :command_codec_not_registered}

  @doc "Returns whether a reactor is backed by an activated, valid resource spec."
  @spec provenance_reactor?(module()) :: boolean()
  def provenance_reactor?(reactor) do
    case fetch_provenance_spec(reactor) do
      {:ok, spec} -> spec.reactor() == reactor
      {:error, _reason} -> false
    end
  end

  @doc "Returns the separately enforced manual journal command inventory."
  @spec manual_journal() :: map()
  def manual_journal, do: @manual_journal

  @doc "Returns policy-backed posting inputs that are not canonical workflow resources."
  @spec posting_sources() :: [map()]
  def posting_sources, do: @posting_sources

  @doc "Returns every reviewed ingress family, including disabled production surfaces."
  @spec ingress_families() :: [map()]
  def ingress_families do
    Enum.map(@ingress_families, &materialize_disabled_resource_actions/1)
  end

  @doc "Returns the exact reviewed action rows for a resource or posting source."
  @spec registered_actions(atom()) :: [atom()]
  def registered_actions(resource_id), do: Map.get(@registered_action_inventory, resource_id, [])

  @doc "Returns whether one exact enabled ingress row is covered by its authenticated host."
  @spec covered_ingress_action?(atom(), atom(), atom()) :: boolean()
  def covered_ingress_action?(ingress_id, resource_id, action) do
    case Enum.find(@ingress_families, &(&1.id == ingress_id)) do
      %{production_disposition: :enabled} = ingress ->
        action in (get_in(ingress, [:covered_resource_actions, resource_id]) || [])

      _missing_or_disabled ->
        false
    end
  end

  @doc "Returns the exact production-enabled REST SalesReceipt mutators."
  @spec sales_receipt_rest_mutators() :: [map()]
  defdelegate sales_receipt_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated SalesReceipt LiveView mutators."
  @spec sales_receipt_live_view_mutators() :: [map()]
  defdelegate sales_receipt_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST CreditMemo mutators."
  @spec credit_memo_rest_mutators() :: [map()]
  defdelegate credit_memo_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated CreditMemo LiveView mutators."
  @spec credit_memo_live_view_mutators() :: [map()]
  defdelegate credit_memo_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST RefundReceipt mutators."
  @spec refund_receipt_rest_mutators() :: [map()]
  defdelegate refund_receipt_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated RefundReceipt LiveView mutators."
  @spec refund_receipt_live_view_mutators() :: [map()]
  defdelegate refund_receipt_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST Payment mutators."
  @spec payment_rest_mutators() :: [map()]
  defdelegate payment_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated Payment LiveView mutators."
  @spec payment_live_view_mutators() :: [map()]
  defdelegate payment_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST VendorBill mutators."
  @spec vendor_bill_rest_mutators() :: [map()]
  defdelegate vendor_bill_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated VendorBill LiveView mutators."
  @spec vendor_bill_live_view_mutators() :: [map()]
  defdelegate vendor_bill_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST VendorCredit mutators."
  @spec vendor_credit_rest_mutators() :: [map()]
  defdelegate vendor_credit_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated VendorCredit LiveView mutators."
  @spec vendor_credit_live_view_mutators() :: [map()]
  defdelegate vendor_credit_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST BillPayment mutators."
  @spec bill_payment_rest_mutators() :: [map()]
  defdelegate bill_payment_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated BillPayment LiveView mutators."
  @spec bill_payment_live_view_mutators() :: [map()]
  defdelegate bill_payment_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST Deposit mutators."
  @spec deposit_rest_mutators() :: [map()]
  defdelegate deposit_rest_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled authenticated Deposit LiveView mutators."
  @spec deposit_live_view_mutators() :: [map()]
  defdelegate deposit_live_view_mutators(), to: WebMutators

  @doc "Returns the exact production-enabled REST BankTransfer mutators."
  @spec bank_transfer_rest_mutators() :: [map()]
  defdelegate bank_transfer_rest_mutators(), to: WebMutators

  @doc "Returns the exact authenticated BankTransfer LiveView mutators."
  @spec bank_transfer_live_view_mutators() :: [map()]
  defdelegate bank_transfer_live_view_mutators(), to: WebMutators

  @doc "Fails when Payment UI/API callers drift from their reviewed mutation hosts."
  @spec audit_payment_user_mutators(Path.t()) :: :ok | {:error, [map()]}
  def audit_payment_user_mutators(repo_root) do
    case payment_user_mutator_issues(repo_root) do
      [] -> :ok
      issues -> {:error, issues}
    end
  end

  @doc "Fails when RefundReceipt REST or LiveView mutation callers drift."
  @spec audit_refund_receipt_user_mutators(Path.t()) :: :ok | {:error, [map()]}
  def audit_refund_receipt_user_mutators(repo_root) do
    case refund_receipt_user_mutator_issues(repo_root) do
      [] -> :ok
      issues -> {:error, issues}
    end
  end

  @doc "Returns the exact classified production Invoice connector hosts."
  @spec invoice_connector_hosts() :: [map()]
  def invoice_connector_hosts, do: @invoice_connector_hosts

  @doc "Fails when a production connector source gains an unclassified Invoice caller."
  @spec audit_invoice_connector_hosts(Path.t()) :: :ok | {:error, [map()]}
  def audit_invoice_connector_hosts(repo_root) do
    case invoice_connector_host_issues(repo_root) do
      [] -> :ok
      issues -> {:error, issues}
    end
  end

  @doc "Returns the exact authenticated recurring Invoice host subset."
  @spec invoice_recurring_hosts() :: [map()]
  def invoice_recurring_hosts, do: @invoice_recurring_hosts

  @doc "Fails when recurring production code gains an unclassified Invoice caller."
  @spec audit_invoice_recurring_hosts(Path.t()) :: :ok | {:error, [map()]}
  def audit_invoice_recurring_hosts(repo_root) do
    case invoice_recurring_host_issues(repo_root) do
      [] -> :ok
      issues -> {:error, issues}
    end
  end

  @doc "Returns the exact authenticated recurring VendorBill host subset."
  @spec vendor_bill_recurring_hosts() :: [map()]
  def vendor_bill_recurring_hosts, do: @vendor_bill_recurring_hosts

  @doc "Checks the registered callers that schedule or create recurring vendor bills."
  @spec audit_vendor_bill_recurring_hosts(Path.t()) :: :ok | {:error, [map()]}
  def audit_vendor_bill_recurring_hosts(repo_root) do
    case vendor_bill_recurring_host_issues(repo_root) do
      [] -> :ok
      issues -> {:error, issues}
    end
  end

  @doc "Returns one ingress family or raises for an unreviewed identifier."
  @spec fetch_ingress!(atom()) :: map()
  def fetch_ingress!(id) do
    Enum.find(ingress_families(), &(&1.id == id)) || raise(KeyError, key: id, term: __MODULE__)
  end

  @doc "Returns all names used to identify GL resource aliases in static checks."
  @spec resource_names() :: [String.t()]
  def resource_names, do: Enum.map(@resources, & &1.name)

  @doc "Returns qualified and short aliases used in direct Ash mutation checks."
  @spec resource_aliases() :: [String.t()]
  def resource_aliases do
    Enum.flat_map(@resources, &[&1.name, "Finance.#{&1.name}"])
  end

  @doc "Returns a resource-name regex derived only from the authoritative inventory."
  @spec resource_name_pattern() :: Regex.t()
  def resource_name_pattern do
    names = @resources |> Enum.map(&Regex.escape(&1.name)) |> Enum.sort_by(&byte_size/1, :desc)
    Regex.compile!("\\b(?:#{Enum.join(names, "|")})\\b")
  end

  @doc "Returns direct domain mutation call patterns derived from classified resource actions."
  @spec direct_domain_mutation_patterns() :: [Regex.t()]
  def direct_domain_mutation_patterns do
    direct_domain_calls()
    |> Enum.map(&domain_call_pattern/1)
  end

  @doc "Returns direct domain create/ingest call patterns."
  @spec direct_domain_create_patterns() :: [Regex.t()]
  def direct_domain_create_patterns do
    direct_domain_calls()
    |> Enum.filter(&String.starts_with?(to_string(&1), "create"))
    |> Enum.map(&domain_call_pattern/1)
  end

  @doc "Returns direct domain update/lifecycle/destroy call patterns."
  @spec direct_domain_update_patterns() :: [Regex.t()]
  def direct_domain_update_patterns do
    direct_domain_calls()
    |> Enum.reject(&String.starts_with?(to_string(&1), "create"))
    |> Enum.map(&domain_call_pattern/1)
  end

  defp direct_domain_calls do
    @resources
    |> Enum.flat_map(& &1.direct_domain_calls)
    |> Enum.uniq()
  end

  defp domain_call_pattern(name),
    do: Regex.compile!("\\.\\s*#{Regex.escape(to_string(name))}\\(")

  @doc "Returns web path fragments that identify registered GL resource surfaces."
  @spec surface_markers() :: [String.t()]
  def surface_markers do
    Enum.flat_map(@resources, fn resource ->
      plural = resource.path_key <> "s"

      [
        "/controllers/api/#{plural}/",
        "/live/canonical/#{resource.path_key}"
      ]
    end)
  end

  @doc "Returns exact implementation paths allowed to own the workflow/reactor boundary."
  @spec pipeline_implementation_paths() :: [String.t()]
  def pipeline_implementation_paths, do: provenance_cache().pipeline_implementation_paths

  @doc "Returns registered exceptions that permit direct writes outside a posting workflow."
  @spec allowed_direct_writers() :: [map()]
  def allowed_direct_writers, do: @allowed_direct_writers

  @doc "Returns exact reviewed direct-writer exception paths."
  @spec allowed_direct_writer_paths() :: [String.t()]
  def allowed_direct_writer_paths do
    @allowed_direct_writers
    |> Enum.filter(&(&1.mode == :file))
    |> Enum.map(& &1.path)
  end

  @doc "Returns whether an exact domain call is a reviewed legacy exception."
  @spec allowed_direct_call?(String.t(), String.t()) :: boolean()
  def allowed_direct_call?(file, line) do
    normalized = file |> String.replace("\\", "/") |> relative_apps_path()

    Enum.any?(@allowed_direct_writers, fn writer ->
      writer.mode == :domain_calls and writer.path == normalized and
        Enum.any?(writer.functions, &Regex.match?(domain_call_pattern(&1), line))
    end)
  end

  @doc "Returns implementation path patterns that do not represent ingress exceptions."
  @spec pipeline_internal_path_patterns() :: [Regex.t()]
  def pipeline_internal_path_patterns, do: @pipeline_internal_path_patterns

  @doc "Audits source callers and fails when an ingress host has no reviewed family."
  @spec audit_ingress(Path.t()) :: :ok | {:error, [map()]}
  def audit_ingress(repo_root) do
    pattern = discovery_patterns() |> Enum.map_join("|", &Regex.source/1) |> Regex.compile!()

    classified_prefixes = Enum.flat_map(@ingress_families, & &1.path_prefixes)

    unmatched =
      [
        Path.join(repo_root, "apps/backfill_core/lib/**/*.ex"),
        Path.join(repo_root, "apps/backfill_app/lib/**/*.ex")
      ]
      |> Enum.flat_map(&Path.wildcard/1)
      |> Enum.flat_map(fn file ->
        relative = Path.relative_to(file, repo_root)

        if String.starts_with?(relative, classified_prefixes) or implementation_file?(relative) do
          []
        else
          discover(file, relative, pattern)
        end
      end)

    if unmatched == [], do: :ok, else: {:error, unmatched}
  end

  @doc "Runs every static inventory closure check used by the dedicated CI gate."
  @spec validate(Path.t()) :: :ok | {:error, [map()]}
  def validate(repo_root) do
    issues =
      structural_issues() ++
        workflow_action_issues(repo_root) ++
        ash_action_issues() ++
        posting_policy_issues() ++
        pipeline_disposition_issues(repo_root) ++
        allowed_writer_issues(repo_root) ++
        retired_generic_invoice_source_issues(repo_root) ++
        retired_source_issues(repo_root) ++
        ingress_issues(repo_root) ++
        invoice_connector_host_issues(repo_root) ++
        invoice_recurring_host_issues(repo_root) ++
        vendor_bill_recurring_host_issues(repo_root) ++
        payment_user_mutator_issues(repo_root) ++
        refund_receipt_user_mutator_issues(repo_root)

    if issues == [], do: :ok, else: {:error, issues}
  end

  @doc "Returns duplicate activated provenance event-scope and codec identities."
  @spec provenance_identity_issues([map()]) :: [map()]
  def provenance_identity_issues(resources) when is_list(resources) do
    identities =
      Enum.flat_map(resources, fn resource ->
        with :implemented <- Map.get(resource, :provenance_status),
             {:ok, spec} <- Map.fetch(resource, :provenance_spec),
             :ok <- ResourceContract.validate_spec(spec) do
          [
            %{
              resource: resource.id,
              event_scope: spec.event_scope(),
              codec_id: spec.codec().id()
            }
          ]
        else
          _not_activated -> []
        end
      end)

    duplicate_provenance_identity_issues(identities, :event_scope) ++
      duplicate_provenance_identity_issues(identities, :codec_id)
  end

  defp structural_issues do
    ingress_families = ingress_families()
    ingress_ids = MapSet.new(ingress_families, & &1.id)
    resource_ids = Enum.map(@resources, & &1.id)

    canonical_inventory_issues(resource_ids) ++
      registered_action_inventory_issues() ++
      duplicate_entry_issues(@resources, :resource) ++
      provenance_identity_issues(
        @resources ++ Enum.filter(@posting_sources, &Map.has_key?(&1, :provenance_spec))
      ) ++
      document_type_transition_issues(@resources) ++
      Enum.flat_map(@resources, &resource_structural_issues(&1, ingress_ids)) ++
      duplicate_entry_issues(ingress_families, :ingress) ++
      Enum.flat_map(ingress_families, &ingress_structural_issues/1) ++
      duplicate_entry_issues(@posting_sources, :posting_source) ++
      Enum.flat_map(@posting_sources, &posting_source_structural_issues(&1, ingress_ids)) ++
      manual_journal_structural_issues()
  end

  defp canonical_inventory_issues(resource_ids) do
    if resource_ids == @canonical_ids do
      []
    else
      [%{kind: :canonical_inventory_mismatch, expected: @canonical_ids, actual: resource_ids}]
    end
  end

  defp registered_action_inventory_issues do
    resource_actions =
      Map.new(@resources, fn resource ->
        covered =
          @ingress_families
          |> Enum.flat_map(fn ingress ->
            ingress
            |> Map.get(:covered_resource_actions, %{})
            |> Map.get(resource.id, [])
          end)

        actions =
          resource.workflow_actions ++
            Keyword.keys(resource.legacy_action_mappings) ++
            Keyword.keys(resource.ash_posting_actions) ++ covered

        {resource.id, actions |> Enum.uniq() |> Enum.sort()}
      end)

    actual =
      resource_actions
      |> Map.put(@manual_journal.id, Enum.sort(@manual_journal.actions))
      |> Map.merge(Map.new(@posting_sources, &{&1.id, [:post]}))

    if actual == @registered_action_inventory do
      []
    else
      [
        %{
          kind: :registered_action_inventory_mismatch,
          expected: @registered_action_inventory,
          actual: actual
        }
      ]
    end
  end

  defp duplicate_provenance_identity_issues(identities, field) do
    identities
    |> Enum.group_by(&Map.fetch!(&1, field))
    |> Enum.flat_map(fn
      {_value, [_identity]} ->
        []

      {value, duplicates} ->
        [
          %{
            kind: :"duplicate_provenance_#{field}",
            value: value,
            resources: Enum.map(duplicates, & &1.resource)
          }
        ]
    end)
  end

  defp resource_structural_issues(resource, ingress_ids) do
    posting_actions = resource.ash_posting_actions |> Keyword.keys() |> MapSet.new()

    unknown_ingress = Enum.reject(resource.ingress_families, &MapSet.member?(ingress_ids, &1))

    action_overlap =
      posting_actions
      |> MapSet.intersection(MapSet.new(Keyword.keys(resource.ash_non_posting_actions)))
      |> MapSet.to_list()

    unknown_legacy_actions =
      Enum.reject(resource.legacy_action_mappings, fn {_public_action, ash_action} ->
        MapSet.member?(posting_actions, ash_action)
      end)

    Enum.map(unknown_ingress, fn ingress ->
      %{kind: :unknown_ingress, resource: resource.id, ingress: ingress}
    end) ++
      Enum.map(action_overlap, fn action ->
        %{kind: :conflicting_action_disposition, resource: resource.id, action: action}
      end) ++
      Enum.map(unknown_legacy_actions, fn {public_action, ash_action} ->
        %{
          kind: :unclassified_legacy_action,
          resource: resource.id,
          public_action: public_action,
          ash_action: ash_action
        }
      end) ++ resource_disposition_issues(resource) ++ resource_spec_issues(resource)
  end

  defp resource_spec_issues(%{provenance_status: :implemented} = resource) do
    case Map.fetch(resource, :provenance_spec) do
      :error ->
        [%{kind: :implemented_resource_without_spec, resource: resource.id}]

      {:ok, spec} ->
        case ResourceContract.validate_spec(spec) do
          :ok ->
            validated_resource_spec_issues(resource, spec)

          {:error, reason} ->
            [%{kind: :invalid_resource_spec, resource: resource.id, reason: reason}]
        end
    end
  end

  defp resource_spec_issues(resource) do
    if Map.has_key?(resource, :provenance_spec) do
      [%{kind: :legacy_resource_has_active_spec, resource: resource.id}]
    else
      []
    end
  end

  defp validated_resource_spec_issues(resource, spec) do
    identity_issues =
      [
        {:resource_id, spec.resource_id(), resource.id},
        {:resource, spec.resource(), resource.resource},
        {:reactor, spec.reactor(), resource.reactor}
      ]
      |> Enum.flat_map(fn
        {_field, value, value} ->
          []

        {field, actual, expected} ->
          [
            %{
              kind: :resource_spec_identity_mismatch,
              resource: resource.id,
              field: field,
              expected: expected,
              actual: actual
            }
          ]
      end)

    document_type_issues =
      if spec.document_type() in resource.document_types do
        []
      else
        [
          %{
            kind: :resource_spec_document_type_mismatch,
            resource: resource.id,
            document_type: spec.document_type()
          }
        ]
      end

    writer_issues =
      if spec.writer() == Backfill.Provenance.ResourceWriter do
        []
      else
        [%{kind: :resource_spec_writer_not_shared, resource: resource.id}]
      end

    spec_document_type = spec.document_type()

    legacy_type_issues =
      Enum.flat_map(Map.get(resource, :provenance_legacy_document_types, []), fn legacy ->
        case fetch_document_type_transition(legacy) do
          {:ok,
           %{
             resource_id: resource_id,
             to_document_type: canonical
           }}
          when resource_id == resource.id and canonical == spec_document_type ->
            []

          _unknown_or_mismatched ->
            [
              %{
                kind: :resource_spec_legacy_document_type_transition_invalid,
                resource: resource.id,
                document_type: legacy
              }
            ]
        end
      end)

    identity_issues ++ document_type_issues ++ writer_issues ++ legacy_type_issues
  end

  defp ingress_structural_issues(ingress) do
    base_issues =
      cond do
        ingress.production_disposition not in [:enabled, :disabled, :non_production] ->
          [%{kind: :invalid_production_disposition, ingress: ingress.id}]

        ingress.status not in [:covered, :legacy_unsupported, :not_implemented, :disabled] ->
          [%{kind: :invalid_provenance_status, ingress: ingress.id}]

        ingress.status != :covered and (not is_binary(ingress.reason) or ingress.reason == "") ->
          [%{kind: :missing_ingress_reason, ingress: ingress.id}]

        ingress.production_disposition == :enabled and ingress.path_prefixes == [] ->
          [%{kind: :enabled_ingress_without_paths, ingress: ingress.id}]

        true ->
          []
      end

    base_issues ++ ingress_action_disposition_issues(ingress)
  end

  defp ingress_action_disposition_issues(%{production_disposition: :enabled} = ingress) do
    covered = Map.get(ingress, :covered_resource_actions, %{})
    disabled = Map.get(ingress, :disabled_resource_actions, %{})
    applicable = applicable_action_inventory(ingress.id)

    policy_issues =
      if Map.get(ingress, :residual_action_disposition) == :disabled do
        []
      else
        [%{kind: :missing_residual_action_disposition, ingress: ingress.id}]
      end

    row_issues =
      Enum.flat_map(applicable, fn {resource_id, actions} ->
        covered_actions = Map.get(covered, resource_id, [])
        disabled_actions = Map.get(disabled, resource_id, [])

        overlap = covered_actions -- (covered_actions -- disabled_actions)
        missing = actions -- Enum.uniq(covered_actions ++ disabled_actions)

        Enum.map(overlap, fn action ->
          %{
            kind: :conflicting_ingress_action_disposition,
            ingress: ingress.id,
            resource: resource_id,
            action: action
          }
        end) ++
          Enum.map(missing, fn action ->
            %{
              kind: :missing_ingress_action_disposition,
              ingress: ingress.id,
              resource: resource_id,
              action: action
            }
          end)
      end)

    unknown_rows =
      (Map.to_list(covered) ++ Map.to_list(disabled))
      |> Enum.flat_map(fn {resource_id, actions} ->
        allowed = Map.get(applicable, resource_id, [])

        Enum.map(actions -- allowed, fn action ->
          %{
            kind: :unknown_ingress_action_disposition,
            ingress: ingress.id,
            resource: resource_id,
            action: action
          }
        end)
      end)

    policy_issues ++ row_issues ++ unknown_rows
  end

  defp ingress_action_disposition_issues(_disabled_or_non_production), do: []

  defp posting_source_structural_issues(source, ingress_ids) do
    source_ingress_ids = Map.get(source, :ingress_families, [source.ingress_family])

    disposition_issues(source, :posting_source) ++
      if(source.provenance_status in [:implemented, :mapped_legacy],
        do: [],
        else: [%{kind: :invalid_posting_source_status, posting_source: source.id}]
      ) ++
      if(Map.has_key?(source, :provenance_spec), do: resource_spec_issues(source), else: []) ++
      if Enum.all?(source_ingress_ids, &MapSet.member?(ingress_ids, &1)) do
        []
      else
        [
          %{
            kind: :unknown_posting_source_ingress,
            posting_source: source.id,
            ingress_families: source_ingress_ids
          }
        ]
      end ++ posting_source_contract_issues(source)
  end

  defp posting_source_contract_issues(%{
         id: id,
         provenance_status: :implemented,
         provenance_spec: _spec,
         provenance_contract: _contract
       }),
       do: [%{kind: :invalid_posting_source_contract, posting_source: id}]

  defp posting_source_contract_issues(%{
         id: id,
         provenance_status: :implemented,
         provenance_contract: contract
       })
       when is_map(contract) do
    required = [:host, :occurrence, :request_resource, :reversal_worker, :run_resource, :writer]

    if Enum.sort(Map.keys(contract)) == required and
         Enum.all?(required, &is_atom(Map.get(contract, &1))),
       do: [],
       else: [%{kind: :invalid_posting_source_contract, posting_source: id}]
  end

  defp posting_source_contract_issues(%{
         provenance_status: :implemented,
         provenance_spec: _spec
       }),
       do: []

  defp posting_source_contract_issues(%{id: id, provenance_status: :implemented}),
    do: [%{kind: :implemented_posting_source_without_contract, posting_source: id}]

  defp posting_source_contract_issues(%{
         id: id,
         provenance_status: :mapped_legacy,
         provenance_contract: _contract
       }),
       do: [%{kind: :legacy_posting_source_has_active_contract, posting_source: id}]

  defp posting_source_contract_issues(_source), do: []

  defp manual_journal_structural_issues do
    disposition_issues(@manual_journal, :manual_journal) ++
      resource_spec_issues(@manual_journal)
  end

  defp resource_disposition_issues(resource) do
    disposition_issues(resource, :resource) ++
      if resource.provenance_status in [:implemented, :mapped_legacy] do
        []
      else
        [%{kind: :invalid_resource_provenance_status, resource: resource.id}]
      end
  end

  defp disposition_issues(entry, kind) do
    if entry.production_disposition in [:enabled, :disabled, :non_production] do
      []
    else
      [%{kind: :invalid_production_disposition, entry_kind: kind, entry: entry.id}]
    end
  end

  defp duplicate_entry_issues(entries, kind) do
    ids = Enum.map(entries, & &1.id)

    ids
    |> Kernel.--(Enum.uniq(ids))
    |> Enum.map(&%{kind: :duplicate_registry_entry, entry_kind: kind, entry: &1})
  end

  defp workflow_action_issues(repo_root) do
    resource_issues =
      Enum.flat_map(@resources, fn resource ->
        compare_public_functions(
          repo_root,
          workflow_path(resource),
          resource.workflow_actions ++ Map.get(resource, :workflow_read_only_helpers, []),
          resource.id
        )
      end)

    journal = @manual_journal

    resource_issues ++
      compare_public_functions(
        repo_root,
        manual_journal_path(),
        journal.actions ++ journal.public_helpers,
        journal.id
      )
  end

  defp compare_public_functions(repo_root, relative, expected, owner) do
    path = Path.join(repo_root, relative)

    if File.exists?(path) do
      discovered =
        path
        |> File.read!()
        |> then(&Regex.scan(~r/^\s*def\s+([a-z_][a-z0-9_]*)\s*\(/m, &1, capture: :all_but_first))
        |> List.flatten()
        |> Enum.uniq()

      expected = Enum.map(expected, &to_string/1)
      unclassified = discovered -- expected
      missing = expected -- discovered

      Enum.map(
        unclassified,
        &%{kind: :unclassified_action, owner: owner, action: &1, path: relative}
      ) ++
        Enum.map(missing, &%{kind: :missing_action, owner: owner, action: &1, path: relative})
    else
      [%{kind: :missing_workflow, owner: owner, path: relative}]
    end
  end

  defp invoice_connector_host_issues(repo_root) do
    discovered =
      [
        "apps/backfill_core/lib/backfill/connectors/**/*.ex",
        "apps/backfill_core/lib/backfill/platform/connector*.ex",
        "apps/backfill_core/lib/backfill/workers/import*.ex"
      ]
      |> Enum.flat_map(&Path.wildcard(Path.join(repo_root, &1)))
      |> Enum.filter(fn path ->
        path
        |> File.read!()
        |> invoice_connector_host_source?()
      end)
      |> Enum.map(&Path.relative_to(&1, repo_root))
      |> Enum.sort()

    classified = @invoice_connector_hosts |> Enum.map(& &1.path) |> Enum.sort()

    Enum.map(discovered -- classified, fn path ->
      %{kind: :unclassified_invoice_connector_host, path: path}
    end) ++
      Enum.map(classified -- discovered, fn path ->
        %{kind: :missing_invoice_connector_host, path: path}
      end)
  end

  defp payment_user_mutator_issues(repo_root) do
    api_root = "apps/backfill_app/lib/backfill_web/controllers/api"
    live_root = "apps/backfill_app/lib/backfill_web/live"
    canonical_live_root = "#{live_root}/canonical"

    expected_live =
      [
        "#{canonical_live_root}/payment_live.ex",
        "#{canonical_live_root}/payment_live/data.ex",
        "#{canonical_live_root}/payment_live/form.ex"
      ]
      |> Enum.sort()

    expected_api = ["#{api_root}/payments/controller.ex"]

    discovered_live =
      Path.wildcard(Path.join(repo_root, "#{live_root}/**/*.ex"))
      |> Enum.filter(&payment_mutator_source?/1)
      |> Enum.map(&Path.relative_to(&1, repo_root))
      |> Enum.sort()

    discovered_api =
      Path.wildcard(Path.join(repo_root, "#{api_root}/**/*.ex"))
      |> Enum.filter(&payment_mutator_source?/1)
      |> Enum.map(&Path.relative_to(&1, repo_root))
      |> Enum.sort()

    legacy_issues =
      (expected_api ++ expected_live)
      |> Enum.flat_map(&legacy_payment_user_mutator_issue(repo_root, &1))

    Enum.map(discovered_api -- expected_api, fn path ->
      %{kind: :unclassified_payment_rest_mutator, path: path}
    end) ++
      Enum.map(expected_api -- discovered_api, fn path ->
        %{kind: :missing_payment_rest_mutator, path: path}
      end) ++
      Enum.map(discovered_live -- expected_live, fn path ->
        %{kind: :unclassified_payment_live_view_mutator, path: path}
      end) ++
      Enum.map(expected_live -- discovered_live, fn path ->
        %{kind: :missing_payment_live_view_mutator, path: path}
      end) ++
      legacy_issues
  end

  defp legacy_payment_user_mutator_issue(repo_root, relative) do
    path = Path.join(repo_root, relative)

    cond do
      not File.exists?(path) ->
        [%{kind: :missing_payment_user_mutator, path: relative}]

      Regex.match?(
        ~r/PaymentService\.(?:record_payment|apply_allocation)|Finance\.void_payment/,
        File.read!(path)
      ) ->
        [%{kind: :legacy_payment_user_mutator, path: relative}]

      true ->
        []
    end
  end

  defp payment_mutator_source?(path) do
    source = File.read!(path)

    Regex.match?(
      ~r/(?<![A-Za-z0-9_])PaymentWorkflow\.(?:process|perform_action|perform_bulk_action)|PaymentService\.(?:record_payment|apply_allocation)|Finance\.void_payment/,
      source
    )
  end

  defp refund_receipt_user_mutator_issues(repo_root) do
    expected =
      [
        "apps/backfill_app/lib/backfill_web/controllers/api/refund_receipts/controller.ex",
        "apps/backfill_app/lib/backfill_web/live/canonical/refund_receipt_live.ex"
      ]
      |> Enum.sort()

    discovered =
      [
        "apps/backfill_app/lib/backfill_web/controllers/api/**/*.ex",
        "apps/backfill_app/lib/backfill_web/live/**/*.ex"
      ]
      |> Enum.flat_map(&Path.wildcard(Path.join(repo_root, &1)))
      |> Enum.filter(&refund_receipt_mutator_source?/1)
      |> Enum.map(&Path.relative_to(&1, repo_root))
      |> Enum.sort()

    legacy_issues =
      expected
      |> Enum.flat_map(&legacy_refund_receipt_user_mutator_issue(repo_root, &1))

    Enum.map(discovered -- expected, fn path ->
      %{kind: :unclassified_refund_receipt_user_mutator, path: path}
    end) ++
      Enum.map(expected -- discovered, fn path ->
        %{kind: :missing_refund_receipt_user_mutator, path: path}
      end) ++ legacy_issues
  end

  defp legacy_refund_receipt_user_mutator_issue(repo_root, relative) do
    path = Path.join(repo_root, relative)

    cond do
      not File.exists?(path) ->
        [%{kind: :missing_refund_receipt_user_mutator, path: relative}]

      Regex.match?(
        ~r/RefundReceiptWorkflow\.(?:update|delete)|Procurement\.create_canonical_refund_receipt/,
        File.read!(path)
      ) ->
        [%{kind: :legacy_refund_receipt_user_mutator, path: relative}]

      true ->
        []
    end
  end

  defp refund_receipt_mutator_source?(path) do
    Regex.match?(
      ~r/(?<![A-Za-z0-9_])RefundReceiptWorkflow\.(?:process|perform_action|update|delete)|Procurement\.create_canonical_refund_receipt/,
      File.read!(path)
    )
  end

  defp invoice_connector_host_source?(source) do
    source
    |> Code.string_to_quoted!()
    |> Macro.prewalk(false, fn
      {:__aliases__, _meta, segments} = node, found? ->
        invoice_reference? =
          List.last(segments) in [:InvoiceWorkflow, :InvoiceReactor] or
            segments == [:Backfill, :Connectors, :Generic, :Workflows, :Invoice]

        {node, found? or invoice_reference?}

      node, found? ->
        {node, found?}
    end)
    |> elem(1)
  end

  defp invoice_recurring_host_issues(repo_root) do
    discovered =
      [
        "apps/backfill_core/lib/**/*.ex",
        "apps/backfill_app/lib/**/*.ex"
      ]
      |> Enum.flat_map(&Path.wildcard(Path.join(repo_root, &1)))
      |> Enum.filter(fn path ->
        path
        |> File.read!()
        |> invoice_recurring_host_source?()
      end)
      |> Enum.map(&Path.relative_to(&1, repo_root))
      |> Enum.sort()

    classified =
      @invoice_recurring_hosts
      |> Enum.map(& &1.path)
      |> Enum.uniq()
      |> Enum.sort()

    Enum.map(discovered -- classified, fn path ->
      %{kind: :unclassified_invoice_recurring_host, path: path}
    end) ++
      Enum.map(classified -- discovered, fn path ->
        %{kind: :missing_invoice_recurring_host, path: path}
      end)
  end

  defp invoice_recurring_host_source?(source) do
    source
    |> Code.string_to_quoted!()
    |> Macro.prewalk(false, fn
      {{:., _dot_meta, [{:__aliases__, _alias_meta, segments}, function]}, _call_meta, _arguments} =
          node,
      found? ->
        target = {List.last(segments), function}

        recurring_call? =
          target in [
            {:InvoiceWorkflow, :process_recurring_occurrence},
            {:RecurringInvoiceOccurrence, :job_args},
            {:RecurringInvoiceOccurrence, :prepare}
          ]

        {node, found? or recurring_call?}

      node, found? ->
        {node, found?}
    end)
    |> elem(1)
  end

  defp vendor_bill_recurring_host_issues(repo_root) do
    discovered =
      [
        "apps/backfill_core/lib/**/*.ex",
        "apps/backfill_app/lib/**/*.ex"
      ]
      |> Enum.flat_map(&Path.wildcard(Path.join(repo_root, &1)))
      |> Enum.filter(fn path ->
        path
        |> File.read!()
        |> vendor_bill_recurring_host_source?()
      end)
      |> Enum.map(&Path.relative_to(&1, repo_root))
      |> Enum.sort()

    classified =
      @vendor_bill_recurring_hosts
      |> Enum.map(& &1.path)
      |> Enum.uniq()
      |> Enum.sort()

    Enum.map(discovered -- classified, fn path ->
      %{kind: :unclassified_vendor_bill_recurring_host, path: path}
    end) ++
      Enum.map(classified -- discovered, fn path ->
        %{kind: :missing_vendor_bill_recurring_host, path: path}
      end)
  end

  defp vendor_bill_recurring_host_source?(source) do
    quoted = Code.string_to_quoted!(source)

    vendor_bill_workflow? =
      String.contains?(source, "defmodule Backfill.Inbound.Finance.VendorBillWorkflow")

    quoted
    |> Macro.prewalk(false, fn
      {{:., _dot_meta, [{:__aliases__, _alias_meta, segments}, function]}, _call_meta, _arguments} =
          node,
      found? ->
        target = {List.last(segments), function}

        recurring_call? =
          target == {:RecurringTemplateInstantiateWorker, :vendor_bill_job_args} or
            target == {:RecurringVendorBillOccurrence, :job_args} or
            target == {:VendorBillWorkflow, :process_recurring_occurrence}

        {node, found? or recurring_call?}

      {:def, _meta, [{:process_recurring_occurrence, _call_meta, _arguments}, _body]} = node,
      found? ->
        {node, found? or vendor_bill_workflow?}

      node, found? ->
        {node, found?}
    end)
    |> elem(1)
  end

  defp ash_action_issues do
    Enum.flat_map(@resources, fn resource ->
      expected = resource.ash_posting_actions ++ resource.ash_non_posting_actions

      discovered =
        resource.resource
        |> ResourceInfo.actions()
        |> Enum.reject(&(&1.type == :read))
        |> Enum.map(&{&1.name, &1.type})

      unclassified = discovered -- expected
      missing = expected -- discovered

      Enum.map(unclassified, fn {action, type} ->
        %{kind: :unclassified_ash_action, resource: resource.id, action: action, type: type}
      end) ++
        Enum.map(missing, fn {action, type} ->
          %{kind: :missing_ash_action, resource: resource.id, action: action, type: type}
        end)
    end)
  end

  defp posting_policy_issues do
    canonical =
      Enum.flat_map(@resources, fn resource ->
        policy_issues(resource.id, resource.document_types, resource.posting_policy)
      end)

    sources =
      Enum.flat_map(@posting_sources, fn source ->
        policy_issues(source.id, source.document_types, source.policy)
      end)

    canonical ++ sources ++ non_gl_policy_issues()
  end

  defp non_gl_policy_issues do
    @pipeline_dispositions
    |> Enum.filter(&(&1.classification == :non_gl))
    |> Enum.flat_map(fn disposition ->
      Enum.flat_map(disposition.document_types, &non_gl_document_type_issues(disposition.id, &1))
    end)
  end

  defp non_gl_document_type_issues(pipeline, document_type) do
    policies = PolicyRegistry.list_applicable_to_document(%{document_type: document_type})

    if policies == [] do
      []
    else
      [%{kind: :non_gl_pipeline_has_policy, pipeline: pipeline, document_type: document_type}]
    end
  end

  defp policy_issues(owner, document_types, expected_policy) do
    Enum.flat_map(document_types, fn document_type ->
      modules =
        PolicyRegistry.list_applicable_to_document(%{document_type: document_type})
        |> Enum.map(& &1.module)

      if expected_policy in modules do
        []
      else
        [%{kind: :posting_policy_mismatch, owner: owner, document_type: document_type}]
      end
    end)
  end

  defp pipeline_disposition_issues(repo_root) do
    reactor_glob =
      Path.join(repo_root, "apps/backfill_core/lib/backfill/inbound/finance/*_reactor.ex")

    discovered =
      reactor_glob
      |> Path.wildcard()
      |> Enum.filter(fn path -> String.contains?(File.read!(path), "enqueue_policies") end)
      |> Enum.map(fn path ->
        Path.basename(path, "_reactor.ex")
      end)

    classified =
      Enum.map(@resources, &to_string(&1.id)) ++
        Enum.map(@pipeline_dispositions, &to_string(&1.id))

    resource_ids = Enum.map(@resources, &to_string(&1.id))

    Enum.map(discovered -- classified, &%{kind: :unclassified_posting_pipeline, pipeline: &1}) ++
      Enum.map(
        resource_ids -- discovered,
        &%{kind: :missing_posting_pipeline, resource: &1}
      )
  end

  defp allowed_writer_issues(repo_root) do
    ingress_ids = MapSet.new(@ingress_families, & &1.id)

    Enum.flat_map(@allowed_direct_writers, fn writer ->
      cond do
        not File.exists?(Path.join(repo_root, writer.path)) ->
          [%{kind: :stale_allowed_direct_writer, writer: writer.id, path: writer.path}]

        writer.mode not in [:file, :domain_calls] ->
          [%{kind: :invalid_direct_writer_mode, writer: writer.id}]

        writer.mode == :domain_calls and Map.get(writer, :functions, []) == [] ->
          [%{kind: :missing_direct_writer_functions, writer: writer.id}]

        not MapSet.member?(ingress_ids, writer.ingress_family) ->
          [%{kind: :unknown_direct_writer_ingress, writer: writer.id}]

        not is_binary(writer.reason) or writer.reason == "" ->
          [%{kind: :missing_direct_writer_reason, writer: writer.id}]

        true ->
          []
      end
    end)
  end

  defp ingress_issues(repo_root) do
    case audit_ingress(repo_root) do
      :ok -> []
      {:error, discoveries} -> Enum.map(discoveries, &Map.put(&1, :kind, :unclassified_ingress))
    end
  end

  defp retired_source_issues(repo_root) do
    @retired_source_paths
    |> Enum.filter(fn path -> File.exists?(Path.join(repo_root, path)) end)
    |> Enum.map(&%{kind: :retired_company_archive_source_reintroduced, path: &1})
  end

  defp retired_generic_invoice_source_issues(repo_root) do
    @retired_generic_invoice_source_paths
    |> Enum.filter(fn path -> File.exists?(Path.join(repo_root, path)) end)
    |> Enum.map(&%{kind: :retired_generic_invoice_source_reintroduced, path: &1})
  end

  defp discover(file, relative, pattern) do
    file
    |> File.stream!()
    |> Stream.with_index(1)
    |> Enum.filter(fn {line, _line_number} -> Regex.match?(pattern, line) end)
    |> Enum.map(fn {line, line_number} ->
      %{path: relative, line: line_number, source: String.trim(line)}
    end)
  end

  defp discovery_patterns do
    workflow_patterns =
      Enum.flat_map(@resources, fn resource ->
        [module_pattern(resource.workflow), module_pattern(resource.reactor)]
      end)

    workflow_patterns ++
      direct_domain_mutation_patterns() ++
      [
        module_pattern(@manual_journal.workflow),
        ~r/(?:route\.)?workflow\.process\(/,
        ~r/LinkedDocumentFactory\.(?:create_for_transaction|delete_for_transaction)\(/,
        ~r/BankTransactionReactor\.(?:post|post_batch)\(/,
        ~r/Tombstone\.create_and_reverse\(/,
        ~r/Versioning\.create_version_and_enqueue\(/,
        ~r/StripeCanonicalIngest/,
        ~r/FxRevaluation(?:Fanout|Reversal|Tenant)?Worker/
      ]
  end

  defp module_pattern(module) do
    module
    |> Module.split()
    |> List.last()
    |> Regex.escape()
    |> then(&Regex.compile!("\\b#{&1}(?:\\s*\\.\\s*\\w+\\s*\\(|\\s*[,}])"))
  end

  defp implementation_file?(path) do
    path in pipeline_implementation_paths() or
      Enum.any?(@pipeline_internal_path_patterns, &Regex.match?(&1, path))
  end

  defp workflow_path(resource), do: inbound_path(resource.path_key, "workflow")
  defp reactor_path(resource), do: inbound_path(resource.path_key, "reactor")
  defp manual_journal_path, do: inbound_path("journal_entry", "workflow")

  defp inbound_path(path_key, kind) do
    "apps/backfill_core/lib/backfill/inbound/finance/#{path_key}_#{kind}.ex"
  end

  defp module_source_path(module) do
    relative =
      module
      |> Module.split()
      |> Enum.map_join("/", &Macro.underscore/1)

    "apps/backfill_core/lib/#{relative}.ex"
  end

  defp provenance_cache do
    case :persistent_term.get(provenance_cache_key(), :missing) do
      :missing ->
        :ok = initialize_provenance_cache!()
        :persistent_term.get(provenance_cache_key())

      cache ->
        cache
    end
  end

  defp build_provenance_cache do
    posting_resources =
      Enum.filter(
        @posting_sources,
        &(&1.provenance_status == :implemented and Map.has_key?(&1, :provenance_spec))
      )

    {resources, issues} =
      Enum.reduce(
        @resources ++ [@manual_journal] ++ posting_resources ++ @test_provenance_resources,
        {[], []},
        fn resource, {valid, issues} ->
          case {resource_spec_issues(resource), Map.has_key?(resource, :provenance_spec)} do
            {[], true} ->
              {[resource | valid], issues}

            {[], false} ->
              {valid, issues}

            {resource_issues, _has_spec?} ->
              {valid, resource_issues ++ issues}
          end
        end
      )

    resources = Enum.reverse(resources)
    specs = Enum.map(resources, & &1.provenance_spec)

    provenance_paths =
      specs
      |> Enum.flat_map(fn spec -> [spec, spec.codec(), spec.adapter(), spec.writer()] end)
      |> Enum.uniq()
      |> Enum.map(&module_source_path/1)

    resource_paths =
      Enum.flat_map(@resources, fn resource ->
        [workflow_path(resource), reactor_path(resource)]
      end) ++
        Enum.flat_map(posting_resources, fn source ->
          [module_source_path(source.workflow), module_source_path(source.reactor)]
        end)

    %{
      issues: Enum.reverse(issues),
      resources: resources,
      specs: specs,
      spec_set: MapSet.new(specs),
      codecs_by_id:
        (Enum.map(specs, & &1.codec()) ++ @read_only_codecs)
        |> Enum.group_by(& &1.id()),
      pipeline_implementation_paths:
        Enum.uniq(
          resource_paths ++
            [manual_journal_path()] ++ @pipeline_internal_paths ++ provenance_paths
        )
    }
  end

  defp provenance_cache_key do
    {__MODULE__, @provenance_cache_name, __MODULE__.module_info(:md5)}
  end

  defp relative_apps_path(path) do
    case :binary.match(path, "apps/") do
      {index, _length} -> binary_part(path, index, byte_size(path) - index)
      :nomatch -> path
    end
  end

  defp materialize_disabled_resource_actions(
         %{production_disposition: :enabled, residual_action_disposition: :disabled} = ingress
       ) do
    covered = Map.get(ingress, :covered_resource_actions, %{})

    disabled =
      ingress.id
      |> applicable_action_inventory()
      |> Enum.flat_map(fn {resource_id, actions} ->
        case actions -- Map.get(covered, resource_id, []) do
          [] -> []
          disabled_actions -> [{resource_id, disabled_actions}]
        end
      end)
      |> Map.new()

    Map.put(ingress, :disabled_resource_actions, disabled)
  end

  defp materialize_disabled_resource_actions(ingress), do: ingress

  defp applicable_action_inventory(ingress_id) do
    resource_ids =
      @resources
      |> Enum.filter(&(ingress_id in &1.ingress_families))
      |> Enum.map(& &1.id)

    resource_ids =
      if ingress_id in @manual_journal.ingress_families,
        do: [@manual_journal.id | resource_ids],
        else: resource_ids

    source_ids =
      @posting_sources
      |> Enum.filter(&(ingress_id in Map.get(&1, :ingress_families, [&1.ingress_family])))
      |> Enum.map(& &1.id)

    (resource_ids ++ source_ids)
    |> Enum.uniq()
    |> Map.new(&{&1, Map.get(@registered_action_inventory, &1, [])})
  end
end

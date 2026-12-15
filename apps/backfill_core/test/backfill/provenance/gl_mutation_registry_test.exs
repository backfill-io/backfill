# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.GlMutationRegistryTest do
  use ExUnit.Case, async: true

  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Provenance.Specs.BankTransfer, as: BankTransferSpec
  alias Backfill.Provenance.Specs.BillPayment, as: BillPaymentSpec
  alias Backfill.Provenance.Specs.CreditMemo, as: CreditMemoSpec
  alias Backfill.Provenance.Specs.Deposit, as: DepositSpec
  alias Backfill.Provenance.Specs.Invoice, as: InvoiceSpec
  alias Backfill.Provenance.Specs.Payment, as: PaymentSpec
  alias Backfill.Provenance.Specs.RefundReceipt, as: RefundReceiptSpec
  alias Backfill.Provenance.Specs.SalesReceipt, as: SalesReceiptSpec
  alias Backfill.Provenance.Specs.VendorBill, as: VendorBillSpec
  alias Backfill.Provenance.Specs.VendorCredit, as: VendorCreditSpec

  test "the canonical inventory is eleven policy-posting workflow resources" do
    assert GlMutationRegistry.canonical_ids() == [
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

    resources = GlMutationRegistry.resources()
    assert length(resources) == 11

    for id <- [:refund_receipt, :vendor_credit] do
      resource = Enum.find(resources, &(&1.id == id))
      assert resource.production_disposition == :enabled
      assert resource.posting_policy
      assert :process in resource.workflow_actions
    end
  end

  test "stored Stripe codecs remain readable without registering a writer" do
    codecs = [
      {:payout, Backfill.Provenance.Codecs.Stripe.Payout},
      {:stripe_fee, Backfill.Provenance.Codecs.Stripe.StripeFee},
      {:dispute, Backfill.Provenance.Codecs.Stripe.Dispute},
      {:adjustment, Backfill.Provenance.Codecs.Stripe.Adjustment},
      {:payout_reversal, Backfill.Provenance.Codecs.Stripe.PayoutReversal}
    ]

    for {resource_id, codec} <- codecs do
      assert {:ok, ^codec} = GlMutationRegistry.fetch_provenance_codec(codec.id())

      assert {:error, :provenance_resource_not_registered} =
               GlMutationRegistry.fetch_provenance_spec(resource_id)

      assert {:error, :provenance_resource_not_registered} =
               GlMutationRegistry.fetch_provenance_spec(codec.id())

      refute Enum.any?(GlMutationRegistry.provenance_specs(), &(&1.resource_id() == resource_id))
    end

    for spec <- GlMutationRegistry.provenance_specs() do
      codec = spec.codec()
      assert {:ok, ^codec} = GlMutationRegistry.fetch_provenance_codec(codec.id())
    end

    assert {:error, :command_codec_not_registered} =
             GlMutationRegistry.fetch_provenance_codec("unregistered.codec")
  end

  test "manual journals and non-resource posting sources cannot alter the canonical count" do
    assert GlMutationRegistry.manual_journal().actions == [
             :create,
             :create_system,
             :update_draft,
             :post,
             :update_memo,
             :delete_draft,
             :reverse
           ]

    posting_sources = GlMutationRegistry.posting_sources()

    assert Enum.map(posting_sources, & &1.id) == [
             :payout,
             :stripe_fee,
             :dispute,
             :transfer,
             :adjustment,
             :payout_reversal,
             :bank_transaction,
             :income,
             :fx_revaluation
           ]

    assert posting_sources
           |> Enum.filter(
             &(&1.id in [:payout, :stripe_fee, :dispute, :adjustment, :payout_reversal])
           )
           |> Enum.all?(
             &(&1.provenance_status == :mapped_legacy and &1.production_disposition == :disabled)
           )

    assert %{provenance_status: :mapped_legacy, production_disposition: :disabled} =
             Enum.find(posting_sources, &(&1.id == :transfer))

    assert posting_sources
           |> Enum.filter(&(&1.id in [:bank_transaction, :income]))
           |> Enum.all?(
             &(&1.provenance_status == :mapped_legacy and &1.production_disposition == :disabled)
           )

    fx_revaluation = Enum.find(posting_sources, &(&1.id == :fx_revaluation))
    assert fx_revaluation.provenance_status == :implemented
    assert fx_revaluation.production_disposition == :enabled

    assert fx_revaluation.provenance_contract == %{
             host: Mix.Tasks.Backfill.Fx.Revaluation,
             occurrence: Backfill.Provenance.FxRevaluationOccurrence,
             request_resource: Backfill.Resources.Finance.FxRevaluationRequest,
             reversal_worker: Backfill.Workers.FxRevaluationReversalWorker,
             run_resource: Backfill.Resources.Finance.FxRevaluationRun,
             writer: Backfill.Finance.FxRevaluationWriter
           }
  end

  test "the registry allows no direct writers" do
    assert GlMutationRegistry.allowed_direct_writers() == []
  end

  test "ingest lookup and inventory validation use raw fail-closed registry data" do
    source =
      "../../../lib/backfill/provenance/gl_mutation_registry.ex"
      |> Path.expand(__DIR__)
      |> File.read!()

    assert source =~ "case Enum.find(@ingress_families, &(&1.id == ingress_id))"
    refute source =~ "case Enum.find(ingress_families(), &(&1.id == ingress_id))"
    assert source =~ "Map.get(@registered_action_inventory, &1, [])"
    refute source =~ "Map.fetch!(@registered_action_inventory, &1)"
  end

  test "bank-linked documents require authenticated actions and legacy payment matching is disabled" do
    ingress = Map.new(GlMutationRegistry.ingress_families(), &{&1.id, &1})

    assert ingress.bank_linked_document.status == :covered
    assert ingress.bank_linked_document.reason == nil

    assert ingress.bank_linked_document.covered_resource_actions == %{
             expense: [:create, :update, :void],
             payment: [:create, :update, :apply, :void],
             bill_payment: [:create, :update, :apply, :void],
             deposit: [:create, :update, :void],
             bank_transfer: [:create, :update, :void]
           }

    assert ingress.bank_linked_document.identity_source =~ "exact BankTransaction head"
    assert ingress.bank_linked_document.identity_source =~ "Account UUID reads"
    assert ingress.bank_linked_document.identity_source =~ "immutable posting attempt"
    assert ingress.bank_linked_document.identity_source =~ "exact reversal edge authority"

    assert ingress.payment_matching.reason =~ "context-free PaymentService compatibility"
    assert ingress.payment_matching.status == :legacy_unsupported
    assert ingress.payment_matching.production_disposition == :disabled
    refute Map.has_key?(ingress.payment_matching, :covered_resource_actions)

    refute Enum.any?(GlMutationRegistry.allowed_direct_writers(), fn writer ->
             writer.id in [
               :bank_transaction_reactor,
               :linked_document_factory,
               :bill_matcher_expense_link
             ]
           end)
  end

  test "authenticated ingress declares its supported actions for each resource" do
    ingress = Map.new(GlMutationRegistry.ingress_families(), &{&1.id, &1})

    assert ingress.live_view.covered_resource_actions == %{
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
             invoice: [
               :create,
               :update,
               :submit,
               :approve,
               :reject,
               :void,
               :mark_paid,
               :delete
             ],
             expense: [:create, :update, :submit, :approve, :reject, :void, :categorize],
             journal_entry: [:create, :update_draft, :post, :update_memo, :delete_draft, :reverse],
             payment: [:create, :update, :void, :delete, :bulk_assign_deposit_account],
             bank_transfer: [:create, :update, :approve, :void, :bulk_approve, :bulk_void],
             bill_payment: [:create],
             deposit: [:create, :update, :void],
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
           }

    assert ingress.live_view.status == :covered
    assert ingress.live_view.reason =~ "CreditMemo"
    assert ingress.live_view.reason =~ "RefundReceipt"
    assert ingress.live_view.reason =~ "SalesReceipt"
    assert ingress.live_view.reason =~ "VendorBill"
    assert ingress.live_view.reason =~ "VendorCredit"
    assert ingress.live_view.reason =~ "BillPayment"
    assert ingress.live_view.reason =~ "BankTransfer"
    assert ingress.live_view.reason =~ "Deposit"
    assert ingress.live_view.reason =~ "Manual JournalEntry"

    assert ingress.document_review_approval.covered_resource_actions == %{
             invoice: [:create],
             expense: [:create]
           }

    assert ingress.document_review_approval.status == :covered

    assert ingress.document_review_approval.path_prefixes == [
             "apps/backfill_core/lib/backfill/inbox/document_approval.ex",
             "apps/backfill_app/lib/backfill_web/live/inbox/document_review_handlers.ex"
           ]

    assert ingress.rest_api.status == :covered

    assert ingress.rest_api.covered_resource_actions == %{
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
             journal_entry: [:create, :update_draft, :post, :update_memo, :delete_draft],
             payment: [:create, :complete],
             bank_transfer: [:create, :update, :delete],
             bill_payment: [:create, :update, :delete],
             deposit: [:create, :update, :void, :delete],
             credit_memo: [:create, :update, :submit, :approve, :reject, :void, :delete],
             refund_receipt: [:create, :update, :delete],
             sales_receipt: [:create, :update, :submit, :approve, :reject, :void, :delete],
             vendor_bill: [:create, :update, :delete, :submit, :approve, :reject, :void],
             vendor_credit: [:create, :update, :delete]
           }

    assert ingress.rest_api.reason =~ "CreditMemo"
    assert ingress.rest_api.reason =~ "RefundReceipt"
    assert ingress.rest_api.reason =~ "SalesReceipt"
    assert ingress.rest_api.reason =~ "VendorBill"
    assert ingress.rest_api.reason =~ "VendorCredit"
    assert ingress.rest_api.reason =~ "BillPayment"
    assert ingress.rest_api.reason =~ "BankTransfer"
    assert ingress.rest_api.reason =~ "Deposit"
    assert ingress.rest_api.reason =~ "Manual JournalEntry"

    assert ingress.manual_journal.status == :covered
    assert ingress.manual_journal.reason == nil

    assert ingress.manual_journal.covered_resource_actions == %{
             journal_entry: [
               :create,
               :update_draft,
               :post,
               :update_memo,
               :delete_draft,
               :reverse
             ]
           }

    assert ingress.manual_journal.path_prefixes == [
             "apps/backfill_core/lib/backfill/inbound/finance/journal_entry_workflow.ex",
             "apps/backfill_app/lib/backfill_web/controllers/api/journal_entries/",
             "apps/backfill_app/lib/backfill_web/live/inbox/document_review_handlers.ex",
             "apps/backfill_app/lib/backfill_web/live/ledger_explorer_live/"
           ]

    for family <- [
          :connector_sync_expense,
          :connector_sync_job_backed,
          :connector_sync,
          :connector_webhook,
          :extension_sdk
        ] do
      assert ingress[family].status == :disabled
      assert ingress[family].production_disposition == :disabled
      assert ingress[family].path_prefixes == []
      refute Map.has_key?(ingress[family], :covered_resource_actions)
    end

    assert ingress.recurring_template_invoice.covered_resource_actions == %{
             invoice: [:create]
           }

    assert ingress.recurring_template_invoice.status == :covered
    assert ingress.recurring_template.covered_resource_actions == %{vendor_bill: [:create]}
    assert ingress.recurring_template.status == :covered
    assert ingress.recurring_template.reason == nil

    assert ingress.opening_balance.covered_resource_actions == %{
             invoice: [:create],
             credit_memo: [:create],
             vendor_bill: [:create],
             vendor_credit: [:create]
           }

    assert ingress.opening_balance.status == :covered
    assert ingress.opening_balance.reason == nil

    assert ingress.internal_automation.status == :covered

    assert ingress.internal_automation.covered_resource_actions == %{
             fx_revaluation: [:post],
             journal_entry: [:create_system]
           }

    assert ingress.internal_automation.reason =~
             "manual FX post, scheduled reversal, and LedgerCI journal probes are covered"

    for path <- [
          "apps/backfill_core/lib/backfill/finance/fx_revaluation_writer.ex",
          "apps/backfill_core/lib/backfill/inbound/finance/journal_entry_workflow.ex",
          "apps/backfill_core/lib/backfill/testing/step_adapter.ex",
          "apps/backfill_core/lib/backfill/workers/fx_revaluation_reversal_worker.ex",
          "apps/backfill_core/lib/mix/tasks/backfill.fx.revaluation.ex"
        ] do
      assert path in ingress.internal_automation.path_prefixes
    end
  end

  test "Invoice registers its shared writer and bounded authenticated surfaces" do
    invoice = Enum.find(GlMutationRegistry.resources(), &(&1.id == :invoice))

    assert invoice.provenance_spec == Backfill.Provenance.Specs.Invoice
    assert invoice.provenance_status == :implemented
    assert invoice.provenance_legacy_document_types == ["invoice"]
    assert :post in invoice.workflow_actions
    assert :perform_bulk_action in invoice.workflow_actions
    assert :process_recurring_occurrence in invoice.workflow_actions
    refute :connector_sync in invoice.ingress_families
    refute :recurring_template in invoice.ingress_families

    assert Enum.all?([:post, :bulk_mark_paid, :bulk_void], fn action ->
             action in InvoiceSpec.actor_actions()
           end)

    ingress = GlMutationRegistry.ingress_families()

    assert Enum.find(ingress, &(&1.id == :rest_api)).covered_resource_actions.invoice == [
             :create,
             :update,
             :submit,
             :approve,
             :reject,
             :void,
             :mark_paid,
             :confirm,
             :delete
           ]

    assert Enum.find(ingress, &(&1.id == :live_view)).covered_resource_actions.invoice == [
             :create,
             :update,
             :submit,
             :approve,
             :reject,
             :void,
             :mark_paid,
             :delete
           ]

    assert Enum.find(ingress, &(&1.id == :connector_sync_job_backed)).production_disposition ==
             :disabled

    assert Enum.find(ingress, &(&1.id == :assistant)).covered_resource_actions.invoice == [
             :create
           ]

    assert :financial_proposals in invoice.ingress_families
    proposals = Enum.find(ingress, &(&1.id == :financial_proposals))
    assert proposals.covered_resource_actions.invoice == [:create]

    assert "apps/backfill_core/lib/backfill/financial_proposals/invoice_import.ex" in proposals.path_prefixes

    assert Enum.find(ingress, &(&1.id == :operator_demo)).covered_resource_actions ==
             %{
               invoice: [:create],
               expense: [:create],
               sales_receipt: [:create],
               vendor_bill: [:create]
             }

    refute Enum.any?(ingress, fn family ->
             family.id not in [
               :operator_demo,
               :assistant,
               :financial_proposals,
               :rest_api,
               :live_view,
               :document_review_approval,
               :connector_sync_job_backed,
               :connector_webhook,
               :recurring_template_invoice,
               :opening_balance
             ] and
               Map.has_key?(Map.get(family, :covered_resource_actions, %{}), :invoice)
           end)
  end

  test "payables register shared writers and exact ordinary mutation catalogs" do
    resources = Map.new(GlMutationRegistry.resources(), &{&1.id, &1})

    for {resource_id, spec, canonical, legacy} <- [
          {:vendor_bill, VendorBillSpec, "finance.vendor_bill", ["vendor_bill"]},
          {:vendor_credit, VendorCreditSpec, "finance.vendor_credit", ["vendor_credit"]},
          {:bill_payment, BillPaymentSpec, "finance.bill_payment", ["bill_payment"]}
        ] do
      resource = resources[resource_id]
      assert resource.provenance_spec == spec
      assert resource.provenance_status == :implemented
      assert resource.provenance_canonical_document_type == canonical
      assert resource.provenance_legacy_document_types == legacy
      assert GlMutationRegistry.registered_spec?(spec)
      assert spec.writer() == Backfill.Provenance.ResourceWriter
    end

    assert Enum.map(
             GlMutationRegistry.vendor_bill_rest_mutators(),
             &{&1.method, &1.path, &1.controller_action, &1.provenance_action}
           ) == [
             {"POST", "/v1/vendor_bills", :create, :create},
             {"PUT", "/v1/vendor_bills/:id", :update, :update},
             {"DELETE", "/v1/vendor_bills/:id", :delete, :delete},
             {"POST", "/v1/vendor_bills/:id/submit", :submit, :submit},
             {"POST", "/v1/vendor_bills/:id/approve", :approve, :approve},
             {"POST", "/v1/vendor_bills/:id/reject", :reject, :reject},
             {"POST", "/v1/vendor_bills/:id/void", :void, :void}
           ]

    assert Enum.map(GlMutationRegistry.vendor_bill_live_view_mutators(), & &1.action) == [
             :create,
             :update,
             :submit,
             :post,
             :approve,
             :reject,
             :void
           ]

    assert Enum.map(
             GlMutationRegistry.vendor_credit_rest_mutators(),
             &{&1.method, &1.path, &1.controller_action, &1.provenance_action}
           ) == [
             {"POST", "/v1/vendor_credits", :create, :create},
             {"PUT", "/v1/vendor_credits/:id", :update, :update},
             {"DELETE", "/v1/vendor_credits/:id", :delete, :delete}
           ]

    assert Enum.map(GlMutationRegistry.vendor_credit_live_view_mutators(), & &1.action) == [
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

    assert Enum.map(
             GlMutationRegistry.bill_payment_rest_mutators(),
             &{&1.method, &1.path, &1.controller_action, &1.provenance_action}
           ) == [
             {"POST", "/v1/bill_payments", :create, :create},
             {"PUT", "/v1/bill_payments/:id", :update, :update},
             {"DELETE", "/v1/bill_payments/:id", :delete, :delete}
           ]

    assert Enum.map(GlMutationRegistry.bill_payment_live_view_mutators(), & &1.action) == [
             :create
           ]
  end

  test "BankTransfer provisionally activates exact ordinary and job-backed connector surfaces" do
    bank_transfer = Enum.find(GlMutationRegistry.resources(), &(&1.id == :bank_transfer))

    assert bank_transfer.provenance_spec == BankTransferSpec
    assert bank_transfer.provenance_status == :implemented
    assert bank_transfer.provenance_canonical_document_type == "finance.bank_transfer"
    assert bank_transfer.provenance_legacy_document_types == ["bank_transfer"]
    assert GlMutationRegistry.registered_spec?(BankTransferSpec)
    assert BankTransferSpec.writer() == Backfill.Provenance.ResourceWriter

    assert Enum.map(
             GlMutationRegistry.bank_transfer_rest_mutators(),
             &{&1.method, &1.path, &1.controller_action, &1.provenance_action}
           ) == [
             {"POST", "/v1/bank_transfers", :create, :create},
             {"PUT", "/v1/bank_transfers/:id", :update, :update},
             {"DELETE", "/v1/bank_transfers/:id", :delete, :delete}
           ]

    assert Enum.map(GlMutationRegistry.bank_transfer_live_view_mutators(), & &1.action) == [
             :create,
             :update,
             :approve,
             :void,
             :bulk_approve,
             :bulk_void
           ]

    ingress = Map.new(GlMutationRegistry.ingress_families(), &{&1.id, &1})

    assert ingress.connector_sync_job_backed.production_disposition == :disabled
    assert ingress.connector_sync.production_disposition == :disabled

    for family <- [:connector_webhook, :extension_sdk, :quarantine, :tombstone] do
      refute Map.has_key?(
               Map.get(ingress[family], :covered_resource_actions, %{}),
               :bank_transfer
             )
    end

    refute Enum.any?(GlMutationRegistry.allowed_direct_writers(), fn writer ->
             writer.id == :bank_transfer_live_lifecycle
           end)
  end

  test "Payment activates the exact REST, LiveView, and assistant user surfaces" do
    payment = Enum.find(GlMutationRegistry.resources(), &(&1.id == :payment))

    assert payment.provenance_spec == PaymentSpec
    assert payment.provenance_status == :implemented
    assert payment.provenance_canonical_document_type == "finance.payment"
    assert payment.provenance_legacy_document_types == ["payment"]
    assert GlMutationRegistry.registered_spec?(PaymentSpec)
    assert PaymentSpec in GlMutationRegistry.provenance_specs()

    assert PaymentSpec.codec() == Backfill.Provenance.Codecs.Payment
    assert PaymentSpec.adapter() == Backfill.Provenance.Adapters.Payment
    assert PaymentSpec.writer() == Backfill.Provenance.ResourceWriter
    assert PaymentSpec.reactor() == Backfill.Inbound.Finance.PaymentReactor

    ingress = Map.new(GlMutationRegistry.ingress_families(), &{&1.id, &1})

    for family <- payment.ingress_families do
      expected_status =
        cond do
          family == :payment_matching -> :legacy_unsupported
          family in [:connector_sync, :connector_webhook, :extension_sdk] -> :disabled
          true -> :covered
        end

      assert ingress[family].status == expected_status

      case family do
        :rest_api ->
          assert ingress[family].covered_resource_actions.payment == [:create, :complete]

        :live_view ->
          assert ingress[family].covered_resource_actions.payment == [
                   :create,
                   :update,
                   :void,
                   :delete,
                   :bulk_assign_deposit_account
                 ]

        :financial_proposals ->
          assert ingress[family].covered_resource_actions.payment == [:apply]

        :payment_link_webhook ->
          assert ingress[family].covered_resource_actions.payment == [:update]

        family when family in [:connector_sync, :connector_webhook] ->
          assert ingress[family].production_disposition == :disabled

        :bank_linked_document ->
          assert ingress[family].covered_resource_actions.payment == [
                   :create,
                   :update,
                   :apply,
                   :void
                 ]

        _legacy ->
          refute Map.has_key?(
                   Map.get(ingress[family], :covered_resource_actions, %{}),
                   :payment
                 )
      end
    end

    assert GlMutationRegistry.payment_rest_mutators() == [
             %{
               method: "POST",
               path: "/v1/payments",
               controller_action: :create,
               provenance_action: :create
             },
             %{
               method: "POST",
               path: "/v1/payments/:id/confirm",
               controller_action: :confirm,
               provenance_action: :complete
             }
           ]

    assert Enum.map(GlMutationRegistry.payment_live_view_mutators(), & &1.action) == [
             :create,
             :update,
             :void,
             :delete,
             :bulk_assign_deposit_account
           ]

    repo_root = Path.expand("../../../../..", __DIR__)
    assert :ok = GlMutationRegistry.audit_payment_user_mutators(repo_root)

    refute Enum.any?(GlMutationRegistry.ingress_families(), fn family ->
             family.id not in [
               :financial_proposals,
               :rest_api,
               :live_view,
               :opening_balance,
               :connector_sync,
               :connector_webhook,
               :payment_link_webhook,
               :bank_linked_document
             ] and
               Map.has_key?(Map.get(family, :covered_resource_actions, %{}), :payment)
           end)
  end

  test "Deposit activation projects exact ordinary mutation catalogs" do
    deposit = Enum.find(GlMutationRegistry.resources(), &(&1.id == :deposit))

    assert deposit.provenance_spec == DepositSpec
    assert deposit.provenance_status == :implemented
    assert deposit.provenance_canonical_document_type == "finance.deposit"
    assert deposit.provenance_legacy_document_types == ["deposit"]
    assert GlMutationRegistry.registered_spec?(DepositSpec)

    assert Enum.map(
             GlMutationRegistry.deposit_rest_mutators(),
             &{&1.method, &1.path, &1.controller_action, &1.provenance_action}
           ) == [
             {"POST", "/v1/deposits", :create, :create},
             {"PUT", "/v1/deposits/:id", :update, :update},
             {"PUT", "/v1/deposits/:id", :update, :void},
             {"DELETE", "/v1/deposits/:id", :delete, :delete}
           ]

    assert Enum.map(GlMutationRegistry.deposit_live_view_mutators(), & &1.action) == [
             :create,
             :update,
             :void
           ]

    assert :ok = GlMutationRegistry.validate_resource_spec_row(deposit)
  end

  test "CreditMemo activates the exact REST, LiveView, and MCP ordinary mutation surfaces" do
    credit_memo = Enum.find(GlMutationRegistry.resources(), &(&1.id == :credit_memo))

    assert credit_memo.provenance_spec == CreditMemoSpec
    assert credit_memo.provenance_status == :implemented
    assert credit_memo.provenance_canonical_document_type == "finance.credit_memo"
    assert credit_memo.provenance_legacy_document_types == ["credit_memo"]
    assert GlMutationRegistry.registered_spec?(CreditMemoSpec)
    assert CreditMemoSpec in GlMutationRegistry.provenance_specs()

    assert CreditMemoSpec.codec() == Backfill.Provenance.Codecs.CreditMemo
    assert CreditMemoSpec.adapter() == Backfill.Provenance.Adapters.CreditMemo
    assert CreditMemoSpec.writer() == Backfill.Provenance.ResourceWriter
    assert CreditMemoSpec.reactor() == Backfill.Inbound.Finance.CreditMemoReactor

    ingress = Map.new(GlMutationRegistry.ingress_families(), &{&1.id, &1})

    assert ingress.rest_api.covered_resource_actions.credit_memo == [
             :create,
             :update,
             :submit,
             :approve,
             :reject,
             :void,
             :delete
           ]

    assert GlMutationRegistry.credit_memo_rest_mutators() == [
             %{
               method: "POST",
               path: "/v1/credit_memos",
               controller_action: :create,
               provenance_action: :create
             },
             %{
               method: "PUT",
               path: "/v1/credit_memos/:id",
               controller_action: :update,
               provenance_action: :update
             },
             %{
               method: "DELETE",
               path: "/v1/credit_memos/:id",
               controller_action: :delete,
               provenance_action: :delete
             },
             %{
               method: "POST",
               path: "/v1/credit_memos/:id/submit",
               controller_action: :submit,
               provenance_action: :submit
             },
             %{
               method: "POST",
               path: "/v1/credit_memos/:id/approve",
               controller_action: :approve,
               provenance_action: :approve
             },
             %{
               method: "POST",
               path: "/v1/credit_memos/:id/reject",
               controller_action: :reject,
               provenance_action: :reject
             },
             %{
               method: "POST",
               path: "/v1/credit_memos/:id/void",
               controller_action: :void,
               provenance_action: :void
             }
           ]

    assert Enum.map(GlMutationRegistry.credit_memo_live_view_mutators(), & &1.action) == [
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

    refute Enum.any?(GlMutationRegistry.ingress_families(), fn family ->
             family.id not in [
               :rest_api,
               :live_view,
               :opening_balance,
               :connector_sync,
               :connector_webhook
             ] and
               family
               |> Map.get(:covered_resource_actions, %{})
               |> Map.get(:credit_memo, [])
               |> Enum.any?()
           end)
  end

  test "SalesReceipt activates its shared writer and exact ordinary mutation inventories" do
    sales_receipt = Enum.find(GlMutationRegistry.resources(), &(&1.id == :sales_receipt))

    assert sales_receipt.provenance_spec == SalesReceiptSpec
    assert sales_receipt.provenance_status == :implemented
    assert sales_receipt.provenance_canonical_document_type == "finance.sales_receipt"
    assert sales_receipt.provenance_legacy_document_types == ["sales_receipt"]
    assert GlMutationRegistry.registered_spec?(SalesReceiptSpec)
    assert SalesReceiptSpec.writer() == Backfill.Provenance.ResourceWriter
    assert SalesReceiptSpec.reactor() == Backfill.Inbound.Finance.SalesReceiptReactor

    assert sales_receipt.workflow_actions == [
             :process,
             :perform_action,
             :post,
             :update,
             :submit,
             :approve,
             :reject,
             :void,
             :delete
           ]

    assert Enum.map(
             GlMutationRegistry.sales_receipt_rest_mutators(),
             &{&1.method, &1.path, &1.controller_action, &1.provenance_action}
           ) == [
             {"POST", "/v1/sales_receipts", :create, :create},
             {"PUT", "/v1/sales_receipts/:id", :update, :update},
             {"DELETE", "/v1/sales_receipts/:id", :delete, :delete},
             {"POST", "/v1/sales_receipts/:id/submit", :submit, :submit},
             {"POST", "/v1/sales_receipts/:id/approve", :approve, :approve},
             {"POST", "/v1/sales_receipts/:id/reject", :reject, :reject},
             {"POST", "/v1/sales_receipts/:id/void", :void, :void}
           ]

    assert Enum.map(
             GlMutationRegistry.sales_receipt_live_view_mutators(),
             &{&1.event, &1.action, &1.workflow_function}
           ) == [
             {"save", :create, :process},
             {"save", :update, :process},
             {"submit_sales_receipt", :submit, :perform_action},
             {"submit_sales_receipt", :post, :post},
             {"approve_sales_receipt", :approve, :perform_action},
             {"reject_sales_receipt", :reject, :perform_action}
           ]
  end

  test "RefundReceipt activates its shared writer and exact ordinary mutation closure" do
    refund_receipt = Enum.find(GlMutationRegistry.resources(), &(&1.id == :refund_receipt))

    assert refund_receipt.provenance_spec == RefundReceiptSpec
    assert refund_receipt.provenance_status == :implemented
    assert refund_receipt.provenance_canonical_document_type == "finance.refund_receipt"
    assert refund_receipt.provenance_legacy_document_types == ["refund_receipt"]
    assert GlMutationRegistry.registered_spec?(RefundReceiptSpec)
    assert RefundReceiptSpec.writer() == Backfill.Provenance.ResourceWriter
    assert RefundReceiptSpec.reactor() == Backfill.Inbound.Finance.RefundReceiptReactor
    assert refund_receipt.workflow_actions == [:process, :update, :delete, :perform_action]

    assert Enum.map(
             GlMutationRegistry.refund_receipt_rest_mutators(),
             &{&1.method, &1.path, &1.controller_action, &1.provenance_action}
           ) == [
             {"POST", "/v1/refund_receipts", :create, :create},
             {"PUT", "/v1/refund_receipts/:id", :update, :update},
             {"DELETE", "/v1/refund_receipts/:id", :delete, :delete}
           ]

    assert Enum.map(
             GlMutationRegistry.refund_receipt_live_view_mutators(),
             &{&1.event, &1.action, &1.workflow_function}
           ) == [
             {"save", :create, :process},
             {"save", :update, :process},
             {"complete_refund", :complete, :perform_action},
             {"cancel_refund", :void, :perform_action}
           ]

    repo_root = Path.expand("../../../../..", __DIR__)
    assert :ok = GlMutationRegistry.audit_refund_receipt_user_mutators(repo_root)
  end

  @tag :tmp_dir
  test "Payment user-surface discovery rejects unclassified LiveView callers", %{
    tmp_dir: repo_root
  } do
    source_root = Path.expand("../../../../..", __DIR__)

    for path <- [
          "apps/backfill_app/lib/backfill_web/live/canonical/payment_live.ex",
          "apps/backfill_app/lib/backfill_web/live/canonical/payment_live/data.ex",
          "apps/backfill_app/lib/backfill_web/live/canonical/payment_live/form.ex"
        ] do
      target = Path.join(repo_root, path)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(source_root, path), target)
    end

    live_shadow = "apps/backfill_app/lib/backfill_web/live/reconciliation/payment_shadow.ex"

    target = Path.join(repo_root, live_shadow)
    File.mkdir_p!(Path.dirname(target))

    File.write!(target, """
    defmodule Backfill.PaymentShadowMutator do
      alias Backfill.Inbound.Finance.PaymentWorkflow

      def mutate(tenant, payload), do: PaymentWorkflow.process(tenant, payload)
    end
    """)

    assert {:error, issues} = GlMutationRegistry.audit_payment_user_mutators(repo_root)

    assert Enum.any?(
             issues,
             &match?(
               %{kind: :unclassified_payment_live_view_mutator, path: ^live_shadow},
               &1
             )
           )
  end

  test "recurring Invoice callers are exhaustively classified by occurrence identity" do
    assert Enum.map(GlMutationRegistry.invoice_recurring_hosts(), & &1.id) == [
             :scheduler,
             :workflow_authenticated,
             :instantiate_worker_authenticated
           ]

    [scheduler, workflow, authenticated] = GlMutationRegistry.invoice_recurring_hosts()

    assert scheduler.resources == [:invoice]
    assert scheduler.identity_schema == "v1"
    assert scheduler.ingress_family == :recurring_template_invoice
    assert scheduler.provenance_status == :covered

    assert workflow.resources == [:invoice]
    assert workflow.identity_schema == "v1"
    assert workflow.entrypoints == [:process_recurring_occurrence]
    assert workflow.ingress_family == :recurring_template_invoice
    assert workflow.provenance_status == :covered

    assert authenticated.resources == [:invoice]
    assert authenticated.identity_schema == "v1"
    assert authenticated.ingress_family == :recurring_template_invoice
    assert authenticated.provenance_status == :covered

    repo_root = Path.expand("../../../../..", __DIR__)
    assert :ok = GlMutationRegistry.audit_invoice_recurring_hosts(repo_root)
  end

  test "VendorBill recurring has exact authenticated schema-v1 hosts" do
    assert Enum.map(GlMutationRegistry.vendor_bill_recurring_hosts(), & &1.id) == [
             :scheduler,
             :workflow_authenticated,
             :instantiate_worker_authenticated
           ]

    for host <- GlMutationRegistry.vendor_bill_recurring_hosts() do
      assert host.resources == [:vendor_bill]
      assert host.identity_schema == "v1"
      assert host.ingress_family == :recurring_template
      assert host.provenance_status == :covered
      assert host.production_disposition == :enabled
    end

    repo_root = Path.expand("../../../../..", __DIR__)
    assert :ok = GlMutationRegistry.audit_vendor_bill_recurring_hosts(repo_root)
  end

  @tag :tmp_dir
  test "recurring Invoice discovery rejects a new unclassified caller", %{tmp_dir: repo_root} do
    source_root = Path.expand("../../../../..", __DIR__)

    GlMutationRegistry.invoice_recurring_hosts()
    |> Enum.map(& &1.path)
    |> Enum.uniq()
    |> Enum.each(fn path ->
      target = Path.join(repo_root, path)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(source_root, path), target)
    end)

    shadow_path =
      "apps/backfill_app/lib/backfill_web/live/recurring_template_shadow_live.ex"

    target = Path.join(repo_root, shadow_path)
    File.mkdir_p!(Path.dirname(target))

    File.write!(target, """
    defmodule BackfillWeb.RecurringTemplateShadowLive do
      alias Backfill.Inbound.Finance.InvoiceWorkflow

      def run(tenant, args), do: InvoiceWorkflow.process_recurring_occurrence(tenant, args)
    end
    """)

    assert {:error,
            [
              %{
                kind: :unclassified_invoice_recurring_host,
                path: ^shadow_path
              }
            ]} = GlMutationRegistry.audit_invoice_recurring_hosts(repo_root)
  end

  @tag :tmp_dir
  test "VendorBill recurring discovery rejects a new producer", %{tmp_dir: repo_root} do
    source_root = Path.expand("../../../../..", __DIR__)

    GlMutationRegistry.vendor_bill_recurring_hosts()
    |> Enum.map(& &1.path)
    |> Enum.uniq()
    |> Enum.each(fn path ->
      target = Path.join(repo_root, path)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(source_root, path), target)
    end)

    shadow_path = "apps/backfill_core/lib/backfill/workers/vendor_bill_shadow_scheduler.ex"
    target = Path.join(repo_root, shadow_path)
    File.mkdir_p!(Path.dirname(target))

    File.write!(target, """
    defmodule Backfill.Workers.VendorBillShadowScheduler do
      alias Backfill.Workers.RecurringTemplateInstantiateWorker

      def run(template), do: RecurringTemplateInstantiateWorker.vendor_bill_job_args(template)
    end
    """)

    assert {:error,
            [
              %{
                kind: :unclassified_vendor_bill_recurring_host,
                path: ^shadow_path
              }
            ]} = GlMutationRegistry.audit_vendor_bill_recurring_hosts(repo_root)
  end

  test "production Invoice connector callers are exhaustively classified by host authority" do
    assert GlMutationRegistry.invoice_connector_hosts() == []

    repo_root = Path.expand("../../../../..", __DIR__)
    assert :ok = GlMutationRegistry.audit_invoice_connector_hosts(repo_root)
  end

  @tag :tmp_dir
  test "ingress audit reports each matching source line once", %{tmp_dir: repo_root} do
    relative = "apps/backfill_core/lib/unknown_writer.ex"
    path = Path.join(repo_root, relative)
    File.mkdir_p!(Path.dirname(path))

    lines = [
      "OtherInvoiceWorkflow.process()",
      "InvoiceWorkflow.process(StripeCanonicalIngest)",
      "Finance. create_expense(params)"
    ]

    File.write!(path, Enum.join(lines, "\n"))
    on_exit(fn -> File.rm!(path) end)

    assert {:error, findings} = GlMutationRegistry.audit_ingress(repo_root)

    assert findings == [
             %{path: relative, line: 2, source: Enum.at(lines, 1)},
             %{path: relative, line: 3, source: Enum.at(lines, 2)}
           ]
  end

  @tag :tmp_dir
  test "retired generic Invoice source paths cannot be reintroduced", %{tmp_dir: repo_root} do
    generic_connector =
      "apps/backfill_core/lib/backfill/connectors/generic/connector.ex"

    generic_workflow =
      "apps/backfill_core/lib/backfill/connectors/generic/workflows/invoice.ex"

    for path <- [generic_connector, generic_workflow] do
      target = Path.join(repo_root, path)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, "defmodule RetiredGenericInvoicePath do\nend\n")
    end

    assert {:error, issues} = GlMutationRegistry.validate(repo_root)

    for path <- [generic_connector, generic_workflow] do
      assert %{kind: :retired_generic_invoice_source_reintroduced, path: path} in issues
    end
  end

  @tag :tmp_dir
  test "Invoice connector discovery matches exact AST module references", %{tmp_dir: repo_root} do
    source_root = Path.expand("../../../../..", __DIR__)

    Enum.each(GlMutationRegistry.invoice_connector_hosts(), fn host ->
      target = Path.join(repo_root, host.path)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(Path.join(source_root, host.path), target)
    end)

    sales_invoice_path =
      "apps/backfill_core/lib/backfill/platform/connector_sales_invoice_workflow.ex"

    target = Path.join(repo_root, sales_invoice_path)
    File.mkdir_p!(Path.dirname(target))

    File.write!(target, """
    defmodule Backfill.Platform.ConnectorSalesInvoiceWorkflow do
      alias Backfill.Inbound.Finance.SalesInvoiceWorkflow
    end
    """)

    assert :ok = GlMutationRegistry.audit_invoice_connector_hosts(repo_root)

    File.write!(target, """
    defmodule Backfill.Platform.ConnectorInvoiceWorkflow do
      alias Backfill.Inbound.Finance.InvoiceWorkflow
    end
    """)

    assert {:error,
            [
              %{
                kind: :unclassified_invoice_connector_host,
                path: ^sales_invoice_path
              }
            ]} = GlMutationRegistry.audit_invoice_connector_hosts(repo_root)
  end

  test "legacy document-type transition authority is exact and unambiguous" do
    assert GlMutationRegistry.document_type_transitions()
           |> MapSet.new(&{&1.resource_id, &1.from_document_type, &1.to_document_type}) ==
             MapSet.new([
               {:bank_transfer, "bank_transfer", "finance.bank_transfer"},
               {:bill_payment, "bill_payment", "finance.bill_payment"},
               {:credit_memo, "credit_memo", "finance.credit_memo"},
               {:deposit, "deposit", "finance.deposit"},
               {:invoice, "invoice", "finance.invoice"},
               {:payment, "payment", "finance.payment"},
               {:refund_receipt, "refund_receipt", "finance.refund_receipt"},
               {:sales_receipt, "sales_receipt", "finance.sales_receipt"},
               {:vendor_bill, "vendor_bill", "finance.vendor_bill"},
               {:vendor_credit, "vendor_credit", "finance.vendor_credit"}
             ])

    assert {:ok, vendor_bill} =
             GlMutationRegistry.fetch_document_type_transition("vendor_bill")

    assert vendor_bill.resource_id == :vendor_bill
    assert vendor_bill.to_document_type == "finance.vendor_bill"

    assert {:ok, invoice} = GlMutationRegistry.fetch_document_type_transition("invoice")
    assert invoice.resource_id == :invoice
    assert invoice.to_document_type == "finance.invoice"

    assert {:ok, payment} = GlMutationRegistry.fetch_document_type_transition("payment")
    assert payment.resource_id == :payment
    assert payment.to_document_type == "finance.payment"

    assert {:ok, credit_memo} =
             GlMutationRegistry.fetch_document_type_transition("credit_memo")

    assert credit_memo.resource_id == :credit_memo
    assert credit_memo.to_document_type == "finance.credit_memo"

    assert {:ok, bank_transfer} =
             GlMutationRegistry.fetch_document_type_transition("bank_transfer")

    assert bank_transfer.resource_id == :bank_transfer
    assert bank_transfer.to_document_type == "finance.bank_transfer"
    assert {:ok, deposit} = GlMutationRegistry.fetch_document_type_transition("deposit")
    assert deposit.resource_id == :deposit
    assert deposit.to_document_type == "finance.deposit"

    assert {:ok, refund_receipt} =
             GlMutationRegistry.fetch_document_type_transition("refund_receipt")

    assert refund_receipt.resource_id == :refund_receipt
    assert refund_receipt.to_document_type == "finance.refund_receipt"

    assert {:ok, sales_receipt} =
             GlMutationRegistry.fetch_document_type_transition("sales_receipt")

    assert sales_receipt.resource_id == :sales_receipt
    assert sales_receipt.to_document_type == "finance.sales_receipt"

    assert {:error, :document_type_alias_unknown} =
             GlMutationRegistry.fetch_document_type_transition("finance.sales_receipt.manual")

    assert [
             %{
               kind: :ambiguous_provenance_document_type_alias,
               document_type: "legacy"
             }
           ] =
             GlMutationRegistry.document_type_transition_issues([
               %{
                 id: :first,
                 provenance_canonical_document_type: "finance.first",
                 provenance_legacy_document_types: ["legacy"]
               },
               %{
                 id: :second,
                 provenance_canonical_document_type: "finance.second",
                 provenance_legacy_document_types: ["legacy"]
               }
             ])
             |> Enum.map(&Map.drop(&1, [:resources]))
  end
end

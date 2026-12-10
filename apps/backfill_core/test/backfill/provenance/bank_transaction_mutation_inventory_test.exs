# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.BankTransactionMutationInventoryTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../../..", __DIR__)

  @core_hosts ~w(
    apps/backfill_core/lib/backfill/documents/bank_transaction_unposting.ex
    apps/backfill_core/lib/backfill/finance/bank_transaction_mutation_service.ex
    apps/backfill_core/lib/backfill/finance/bank_transaction_posting_service.ex
    apps/backfill_core/lib/backfill/finance/payment_service.ex
    apps/backfill_core/lib/backfill/inbound/finance/bank_transaction_reactor.ex
    apps/backfill_core/lib/backfill/inbound/finance/bank_transaction_repost.ex
    apps/backfill_core/lib/backfill/inbound/finance/linked_document_factory.ex
    apps/backfill_core/lib/backfill/matching/bill_matcher.ex
    apps/backfill_core/lib/backfill/matching/credit_card_payment_detector.ex
    apps/backfill_core/lib/backfill/matching/invoice_matcher.ex
    apps/backfill_core/lib/backfill/matching/transfer_detector.ex
    apps/backfill_core/lib/backfill/resources/finance/bank_transaction.ex
    apps/backfill_core/lib/backfill/workers/bank_transaction_posting_worker.ex
    apps/backfill_core/lib/backfill/workers/fc_sync_worker.ex
  )

  @web_hosts ~w(
    apps/backfill_app/lib/backfill_web/live/bank_accounts_live/bulk_operations.ex
    apps/backfill_app/lib/backfill_web/live/bank_accounts_live/categorization.ex
    apps/backfill_app/lib/backfill_web/live/bank_accounts_live/data.ex
    apps/backfill_app/lib/backfill_web/live/bank_accounts_live/reconciliation_component.ex
    apps/backfill_app/lib/backfill_web/live/bank_accounts_live/transactions.ex
    apps/backfill_app/lib/backfill_web/live/dashboard_live.ex
  )

  @surface_inventory ~w(
    apps/backfill_app/lib/backfill_web/controllers/api/bank_transactions/controller.ex
    apps/backfill_app/lib/backfill_web/live/bank_accounts_live.ex
    apps/backfill_app/lib/backfill_web/live/bank_accounts_live/components.ex
  )

  test "all enabled post and unpost hosts converge on the authenticated mutation service" do
    for path <- @core_hosts ++ @web_hosts ++ @surface_inventory do
      assert File.exists?(absolute(path)), "missing inventoried bank mutation host #{path}"
      refute File.read!(absolute(path)) =~ "Phase" <> " P"
    end

    reactor = read("apps/backfill_core/lib/backfill/inbound/finance/bank_transaction_reactor.ex")
    posting = read("apps/backfill_core/lib/backfill/finance/bank_transaction_posting_service.ex")
    invoice = read("apps/backfill_core/lib/backfill/matching/invoice_matcher.ex")
    bill = read("apps/backfill_core/lib/backfill/matching/bill_matcher.ex")
    payment_service = read("apps/backfill_core/lib/backfill/finance/payment_service.ex")

    assert reactor =~ "BankTransactionMutationService.post"
    assert reactor =~ "BankTransactionMutationService.post_batch"
    assert posting =~ "BankTransactionMutationService.categorize_and_post"
    assert invoice =~ "BankTransactionMutationService.apply_to_invoices"
    assert bill =~ "BankTransactionMutationService.apply_to_vendor_bill"
    assert bill =~ "BankTransactionMutationService.apply_to_expense"

    refute invoice =~ "PaymentService.record_payment"
    refute invoice =~ "DocumentGraph.create_edge"
    refute bill =~ "DocumentGraph.create_edge"
    refute bill =~ "Finance.link_expense_to_bank_transaction"
    assert payment_service =~ "actor_provenance"
    assert payment_service =~ "atomic_payment_application?: true"
    assert payment_service =~ ":payment_service_actor_provenance_required"
    assert payment_service =~ "Application.compile_env(:backfill_core, :environment) == :test"
    assert payment_service =~ "allow_legacy_test_fixture?"
  end

  test "production source has no actorless PaymentService mutation caller" do
    payment_service_path = absolute("apps/backfill_core/lib/backfill/finance/payment_service.ex")

    @root
    |> Path.join("apps/*/lib/**/*.ex")
    |> Path.wildcard()
    |> Enum.reject(&(&1 == payment_service_path))
    |> Enum.each(fn path ->
      source = File.read!(path)

      refute source =~ "PaymentService.record_payment(",
             "#{Path.relative_to(path, @root)} must provide authenticated Payment workflow authority"

      refute source =~ "PaymentService.apply_allocation(",
             "#{Path.relative_to(path, @root)} must provide authenticated Payment workflow authority"
    end)
  end

  test "dispatch and suggestion surfaces remain explicitly inventoried" do
    live = read("apps/backfill_app/lib/backfill_web/live/bank_accounts_live.ex")

    api =
      read("apps/backfill_app/lib/backfill_web/controllers/api/bank_transactions/controller.ex")

    for event <- ~w(quick_post post_transaction bulk_post unpost_transaction bulk_unpost) do
      assert live =~ ~s(handle_event("#{event}")
    end

    assert api =~ "InvoiceMatcher.suggest_matches"
    assert api =~ "BillMatcher.suggest_matches"
    refute api =~ "link_to_invoice"
    refute api =~ "link_to_bill"
  end

  test "amount/date/text heuristic pairing has no mutation authority" do
    reactor = read("apps/backfill_core/lib/backfill/inbound/finance/bank_transaction_reactor.ex")
    factory = read("apps/backfill_core/lib/backfill/inbound/finance/linked_document_factory.ex")
    repost = read("apps/backfill_core/lib/backfill/inbound/finance/bank_transaction_repost.ex")

    transfer = read("apps/backfill_core/lib/backfill/matching/transfer_detector.ex")

    card = read("apps/backfill_core/lib/backfill/matching/credit_card_payment_detector.ex")
    fc_sync = read("apps/backfill_core/lib/backfill/workers/fc_sync_worker.ex")

    for source <- [reactor, repost] do
      refute source =~ "find_transfer_match"
      refute source =~ "link_transfer_pair"
      refute source =~ "find_cc_payment_match"
      refute source =~ "link_cc_payment_pair"
      refute source =~ "create_for_transaction("
    end

    refute reactor =~ "TransferDetector"
    refute reactor =~ "CreditCardPaymentDetector"
    refute reactor =~ "LinkedDocumentFactory.create_for_transaction"
    refute factory =~ "Ash.create"
    refute factory =~ "Finance.create_"
    refute factory =~ "Banking.create_bank_transfer"
    assert factory =~ "{:error, :linked_document_factory_retired}"

    assert transfer =~ ":persisted_transfer_pair_authority_required"
    refute transfer =~ "Banking.update_bank_transaction"
    refute transfer =~ "Ecto.UUID.generate"
    assert card =~ ":persisted_credit_card_pair_authority_required"
    refute card =~ "Banking.update_bank_transaction"
    refute card =~ "Ecto.UUID.generate"

    # Financial Connections content matching remains a read-only suggestion. It
    # has no posting/linkage or source-adoption authority, and a suggestion must
    # fail the sync item instead of silently skipping and advancing its cursor.
    assert fc_sync =~ "find_content_duplicate_suggestion"
    assert fc_sync =~ ":heuristic_source_adoption_retired"
    refute fc_sync =~ "adopt_fc_source"
    refute fc_sync =~ "Ash.Changeset.for_update(existing, :adopt_source"
    refute fc_sync =~ "BankTransactionMutationService"
    refute fc_sync =~ "LinkedDocumentFactory"
    refute fc_sync =~ "transfer_pair_id"
  end

  test "web hosts pass authenticated actors and never bypass authorization" do
    for path <- @web_hosts do
      source = read(path)
      refute source =~ "authorize?: false"
    end

    assert read("apps/backfill_app/lib/backfill_web/live/bank_accounts_live/transactions.ex") =~
             "actor: socket.assigns[:actor]"

    assert read("apps/backfill_app/lib/backfill_web/live/bank_accounts_live/bulk_operations.ex") =~
             "actor: socket.assigns[:actor]"

    dashboard = read("apps/backfill_app/lib/backfill_web/live/dashboard_live.ex")
    assert dashboard =~ "actor = socket.assigns[:actor]"
    assert dashboard =~ "actor: actor"

    categorization =
      read("apps/backfill_app/lib/backfill_web/live/bank_accounts_live/categorization.ex")

    assert categorization =~ "BankTransactionPostingService.categorize_and_post"
    assert categorization =~ "InvoiceMatcher.link_to_invoice"
    assert categorization =~ "BillMatcher.link_to_bill"

    reconciliation =
      read(
        "apps/backfill_app/lib/backfill_web/live/bank_accounts_live/reconciliation_component.ex"
      )

    assert reconciliation =~ "BankTransactionSuccessorService.reconcile"
    assert reconciliation =~ "BankTransactionSuccessorService.unreconcile"
    assert reconciliation =~ "actor: socket.assigns[:actor]"
    refute reconciliation =~ "Banking.unreconcile_bank_transaction"
    refute reconciliation =~ "%{status: :posted}"
  end

  test "register mutation hosts resolve IDs through the caller's selected bank account" do
    register = "apps/backfill_app/lib/backfill_web/live/bank_accounts_live"

    for {host, reader} <- [
          {"transactions", "Data.get_account_transaction"},
          {"categorization", "Data.get_account_transaction"},
          {"bulk_operations", "Data.account_transaction_results"}
        ] do
      source = read("#{register}/#{host}.ex")
      assert source =~ reader
      refute source =~ "Banking.get_bank_transaction"
    end

    data = read("#{register}/data.ex")
    assert data =~ "account_transaction_results(socket, [id])"
    assert data =~ "selected_account: %{id: account_id}"
    assert data =~ "Banking.list_bank_transactions_for_account(account_id,"
    assert data =~ "tenant: socket.assigns.tenant.id"
    assert data =~ "actor: socket.assigns.actor"
    assert data =~ "authorize?: true"
    refute data =~ "Banking.get_bank_transaction"
  end

  test "authority derives identities from persisted heads, UUID reads, and explicit order" do
    service = read("apps/backfill_core/lib/backfill/finance/bank_transaction_mutation_service.ex")

    companion =
      read("apps/backfill_core/lib/backfill/provenance/bank_transaction_mutation_companion.ex")

    assert service =~ "BankTransactionMutationCompanion.bank_head"
    assert service =~ "account_id"
    assert service =~ "bank-batch-order"
    assert service =~ "reversal_identity(prior)"
    assert service =~ ~s(["bank_mutation_attempt_id"])
    refute service =~ "Keyword.get(opts, :attempt_id)"

    active_attempt_source =
      service
      |> String.split("defp active_post_attempt", parts: 2)
      |> List.last()
      |> String.split("defp application_companion", parts: 2)
      |> List.first()

    refute active_attempt_source =~ "order_by"

    command_context =
      service
      |> String.split("defp command_context", parts: 2)
      |> List.last()
      |> String.split("defp batch_context", parts: 2)
      |> List.first()

    assert command_context =~ ~s("bank_transaction_id" => transaction.id)
    refute command_context =~ "bank_head"
    refute command_context =~ "categorization"
    refute command_context =~ "amount"
    refute command_context =~ "description"
    refute command_context =~ "metadata"

    batch_group_identity =
      service
      |> String.split("group_identity =", parts: 2)
      |> List.last()
      |> String.split("first_plan =", parts: 2)
      |> List.first()

    assert batch_group_identity =~ "target_locator"
    assert batch_group_identity =~ "target_resource"
    refute batch_group_identity =~ "bank_head"
    refute batch_group_identity =~ "account_reads"
    refute batch_group_identity =~ "categorization"
    refute batch_group_identity =~ "amount"
    refute batch_group_identity =~ "description"
    refute batch_group_identity =~ "metadata"
    assert companion =~ "FOR UPDATE"
    assert companion =~ "FOR SHARE"
    assert companion =~ "resource_heads"
    assert companion =~ "validation.claim_spec != validation.companion.target_spec"
    assert companion =~ ~s(validation.target["head"] != validation.expected_target_head)
    assert companion =~ ~s(validation.target["mode"] != validation.expected_target_mode)
    assert companion =~ "validate_root_effect"
    refute companion =~ ":expense_account_code"
    refute companion =~ ":revenue_account_code"
    refute companion =~ ":transfer_account_code"

    bank_resource = read("apps/backfill_core/lib/backfill/resources/finance/bank_transaction.ex")
    assert bank_resource =~ "direct version linking is retired"
    assert bank_resource =~ "new bank transactions must start pending"
    assert bank_resource =~ "only pending transactions may be excluded"
    assert bank_resource =~ "posted bank transactions require an authenticated atomic amendment"
    refute update_accept_block(bank_resource) =~ ":canonical_document_version_id"
    refute update_accept_block(bank_resource) =~ ":transfer_pair_id"
  end

  test "matcher heuristics remain display-only and never preselect application authority" do
    categorization =
      read("apps/backfill_app/lib/backfill_web/live/bank_accounts_live/categorization.ex")

    refute categorization =~ "auto_selected"
    refute categorization =~ "auto_select_bill_match"
    refute categorization =~ "auto_apply_invoices"
    assert categorization =~ "assign(:selected_invoices, MapSet.new())"
    assert categorization =~ "assign(:selected_bills, MapSet.new())"
  end

  defp read(path), do: path |> absolute() |> File.read!()
  defp absolute(path), do: Path.join(@root, path)

  defp update_accept_block(source) do
    source
    |> String.split("update :update do", parts: 2)
    |> List.last()
    |> String.split("create :ingest do", parts: 2)
    |> List.first()
  end
end

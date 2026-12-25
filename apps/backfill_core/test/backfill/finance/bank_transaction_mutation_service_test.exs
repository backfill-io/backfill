# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.BankTransactionMutationServiceTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  @moduletag sandbox_isolation: "REPEATABLE READ"

  import Ecto.Query

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.Banking
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Finance.BankTransactionMutationService, as: Service
  alias Backfill.Finance.BankTransactionSuccessorService, as: SuccessorService
  alias Backfill.Finance.PaymentService
  alias Backfill.Inbound.Finance.{ExpenseWorkflow, PaymentWorkflow, VendorBillWorkflow}
  alias Backfill.Matching.{BillMatcher, InvoiceMatcher}
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Repo

  alias Backfill.Provenance.{
    BankTransactionLegacyBaseline,
    BankTransactionMutationAttempt,
    BankTransactionMutationCompanion,
    BankTransactionSuccessorAttempt
  }

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    DocumentEdge,
    LedgerMutationGroup,
    TenantConnection
  }

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount,
    BankTransaction,
    BankTransfer,
    BillPayment,
    Deposit,
    Expense,
    Invoice,
    JournalEntry,
    JournalEntryLine,
    Payment,
    VendorBill
  }

  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.RunPoliciesWorker

  require Ash.Query

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    actor = Actor.new(user, tenant, tenant_user)

    _api_connection_id = ConnectionDefaults.ensure_api_connection_id!(tenant)

    bank_account_gl = account_by_slot!(tenant.id, "bank")
    expense_account = account_by_slot!(tenant.id, "expense")
    revenue_account = account_by_slot!(tenant.id, "revenue")
    customer = customer!(tenant)
    vendor = vendor!(tenant)

    Repo.with_tenant(tenant.id, fn ->
      assert {1, _} =
               Account
               |> where([account], account.id == ^expense_account.id)
               |> Repo.update_all(set: [code: nil])
    end)

    bank_account =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "bank-account-#{Ecto.UUID.generate()}",
          institution_name: "Mutation Contract Bank",
          name: "Mutation Contract Checking",
          account_type: "checking",
          currency: "USD",
          gl_account_id: bank_account_gl.id
        },
        tenant: tenant.id,
        authorize?: false
      )

    %{
      actor: actor,
      bank_account: bank_account,
      bank_account_gl: bank_account_gl,
      customer: customer,
      expense_account: expense_account,
      revenue_account: revenue_account,
      tenant: tenant,
      user: user,
      vendor: vendor
    }
  end

  test "posting commits one root, edge, bank projection, immutable attempt, and policy dispatch",
       context do
    transaction = bank_transaction!(context)
    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    assert {:ok, result} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "expense-post")
             )

    assert result.bank_transaction.status == :posted
    assert result.bank_transaction.canonical_document_version_id == result.version_id
    assert %Expense{} = result.linked_document
    assert result.linked_document.expense_account_id == context.expense_account.id
    assert result.linked_document.payment_account_id == context.bank_account_gl.id

    attempt = attempt!(context.tenant.id, transaction.id, :post)
    root = TenantRecords.get!(context.tenant.id, CanonicalMutation, attempt.root_mutation_id)
    edge = TenantRecords.get!(context.tenant.id, DocumentEdge, attempt.document_edge_id)

    assert attempt.target_document_id == result.document_id
    assert attempt.target_version_id == result.version_id
    assert attempt.mutation_group_id == result.mutation_group_id
    assert attempt.authority_digest == attempt.authority["digest"]
    assert attempt.authority["kind"] == "bank_transaction_mutation_authority"
    assert attempt.authority["state"]["group"]["actor_id"] == context.user.id

    assert attempt.authority["state"]["account_reads"] |> Enum.map(& &1["account_id"]) ==
             Enum.sort([context.bank_account_gl.id, context.expense_account.id])

    refute inspect(attempt.authority) =~ "account_code"
    assert root.document_type == "finance.expense"
    assert root.id == attempt.root_mutation_id
    assert edge.source_document_id == transaction.id
    assert edge.target_document_id == result.document_id
    assert edge.metadata["application_status"] == "active"
    assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs + 1

    [policy_job] =
      all_enqueued(worker: RunPoliciesWorker)
      |> Enum.filter(&(&1.args["version_id"] == result.version_id))

    assert policy_job.args["mutation_id"] == root.id

    assert {:error, :policy_occurrence_job_authority_missing} =
             perform_job(RunPoliciesWorker, %{
               "version_id" => result.version_id,
               "tenant_id" => context.tenant.id
             })

    assert {:error, :policy_occurrence_missing} =
             perform_job(RunPoliciesWorker, %{
               "version_id" => result.version_id,
               "tenant_id" => context.tenant.id,
               "mutation_id" => Ecto.UUID.generate()
             })

    assert {:ok, first_enqueue} =
             RunPoliciesWorker.enqueue(
               TenantRecords.get!(context.tenant.id, CanonicalVersion, result.version_id),
               context.tenant.id
             )

    assert {:ok, retry_enqueue} =
             RunPoliciesWorker.enqueue(
               TenantRecords.get!(context.tenant.id, CanonicalVersion, result.version_id),
               context.tenant.id
             )

    assert first_enqueue.id == retry_enqueue.id

    assert all_enqueued(worker: RunPoliciesWorker)
           |> Enum.count(&(&1.args["version_id"] == result.version_id)) == 1

    assert :ok = perform_job(RunPoliciesWorker, policy_job.args)
    assert :ok = perform_job(RunPoliciesWorker, policy_job.args)

    [journal] =
      JournalEntry
      |> Ash.Query.filter(canonical_document_version_id == ^result.version_id)
      |> Ash.read!(tenant: context.tenant.id, authorize?: false)

    lines =
      JournalEntryLine
      |> Ash.Query.filter(journal_entry_id == ^journal.id)
      |> Ash.read!(tenant: context.tenant.id, authorize?: false)

    assert lines |> Enum.map(& &1.account_id) |> Enum.sort() ==
             Enum.sort([context.bank_account_gl.id, context.expense_account.id])

    debits =
      Enum.reduce(lines, Decimal.new(0), fn line, total ->
        Decimal.add(total, line.debit_amount || Decimal.new(0))
      end)

    credits =
      Enum.reduce(lines, Decimal.new(0), fn line, total ->
        Decimal.add(total, line.credit_amount || Decimal.new(0))
      end)

    assert Decimal.eq?(debits, credits)
  end

  test "same authenticated request is exactly once and changed selection is rejected", context do
    transaction = bank_transaction!(context)
    opts = command(context, "exactly-once")

    assert {:ok, first} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               opts
             )

    counts = projection_counts(context.tenant.id)
    current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)

    assert {:ok, retry} =
             Service.categorize_and_post(
               current,
               expense_categorization(context),
               context.tenant,
               opts
             )

    assert retry.mutation_id == first.mutation_id
    assert retry.version_id == first.version_id
    assert projection_counts(context.tenant.id) == counts

    other_expense_account = account!(context.tenant.id, "other-expense")

    assert {:error, :bank_transaction_retry_authority_mismatch} =
             Service.categorize_and_post(
               current,
               %{
                 transaction_type: "expense",
                 expense_account_id: other_expense_account.id
               },
               context.tenant,
               opts
             )

    Repo.with_tenant(context.tenant.id, fn ->
      assert {1, _} =
               Account
               |> where([account], account.id == ^context.expense_account.id)
               |> Repo.update_all(set: [active: false])
    end)

    assert {:error, :bank_transaction_retry_authority_mismatch} =
             Service.categorize_and_post(
               current,
               expense_categorization(context),
               context.tenant,
               opts
             )

    assert {:error, :bank_unpost_account_dependency_changed} =
             Service.unpost(
               current,
               context.tenant,
               command(context, "changed-account-unpost")
             )
  end

  test "companion-posted bank heads reject generic updates, re-ingest, adoption, and lifecycle bypasses",
       context do
    assert {:error, _reason} =
             Ash.create(
               BankTransaction,
               %{
                 tenant_id: context.tenant.id,
                 bank_account_id: context.bank_account.id,
                 source_system: "test",
                 source_id: "posted-create-bypass-#{Ecto.UUID.generate()}",
                 amount: Decimal.new("-42.50"),
                 currency: "USD",
                 posted_at: ~U[2026-07-31 12:00:00Z],
                 transaction_type: "expense",
                 status: :posted
               },
               tenant: context.tenant.id,
               authorize?: false
             )

    transaction = bank_transaction!(context)

    assert {:ok, posted} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "posted-head-freeze")
             )

    accepted_head = posted.bank_transaction

    assert {:error, _} =
             Banking.update_bank_transaction(
               accepted_head,
               %{metadata: Map.put(accepted_head.metadata || %{}, "tampered", true)},
               tenant: context.tenant.id,
               actor: context.actor
             )

    assert {:error, _} =
             Banking.categorize_bank_transaction(
               accepted_head,
               %{category: "changed after post"},
               tenant: context.tenant.id,
               actor: context.actor
             )

    assert {:error, _} =
             Banking.reconcile_bank_transaction(accepted_head,
               tenant: context.tenant.id,
               actor: context.actor
             )

    assert {:error, _} =
             Banking.exclude_bank_transaction(accepted_head, %{reason: "bypass"},
               tenant: context.tenant.id,
               actor: context.actor
             )

    assert {:error, _} =
             Banking.ingest_bank_transaction(
               %{
                 "tenant_id" => context.tenant.id,
                 "bank_account_id" => context.bank_account.id,
                 "canonical" => %{
                   "source_system" => transaction.source_system,
                   "source_id" => transaction.source_id,
                   "amount" => "999.00",
                   "currency" => transaction.currency,
                   "posted_at" => transaction.posted_at,
                   "description" => "provider overwrite"
                 }
               },
               tenant: context.tenant.id,
               authorize?: false
             )

    assert {:error, _} =
             accepted_head
             |> Ash.Changeset.for_update(:adopt_source, %{
               source_system: "changed",
               source_id: "changed-source"
             })
             |> Ash.update(tenant: context.tenant.id, authorize?: false)

    current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)
    assert current.status == :posted
    assert current.canonical_document_version_id == posted.version_id

    assert BankTransactionMutationAttempt
           |> where(
             [attempt],
             attempt.tenant_id == ^context.tenant.id and
               attempt.bank_transaction_id == ^transaction.id
           )
           |> then(&TenantRecords.count(context.tenant.id, &1)) == 1
  end

  test "refund Expense authority preserves reversal semantics and rejects wrong directions",
       context do
    refund = bank_transaction!(context, amount: "42.50")

    assert {:ok, posted} =
             Service.categorize_and_post(
               refund,
               %{
                 transaction_type: "refund",
                 expense_account_id: context.expense_account.id
               },
               context.tenant,
               command(context, "expense-refund")
             )

    assert TenantRecords.get!(context.tenant.id, CanonicalVersion, posted.version_id).payload[
             "transaction_type"
           ] == "refund"

    wrong_expense = bank_transaction!(context, amount: "42.50")

    assert {:error, :bank_transaction_outflow_required} =
             Service.categorize_and_post(
               wrong_expense,
               expense_categorization(context),
               context.tenant,
               command(context, "expense-wrong-direction")
             )

    wrong_deposit = bank_transaction!(context, amount: "-42.50")

    assert {:error, :bank_transaction_inflow_required} =
             Service.categorize_and_post(
               wrong_deposit,
               %{
                 transaction_type: "deposit",
                 revenue_account_id: context.revenue_account.id
               },
               context.tenant,
               command(context, "deposit-wrong-direction")
             )
  end

  test "persisted posting attempts reject tampering", context do
    transaction = bank_transaction!(context)

    assert {:ok, _posted} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "immutable-attempt")
             )

    attempt = attempt!(context.tenant.id, transaction.id, :post)

    error =
      assert_raise Postgrex.Error, fn ->
        Repo.transaction(
          fn ->
            Repo.put_tenant(context.tenant.id)

            Repo.query!(
              "UPDATE bank_transaction_mutation_attempts SET authority_digest = $1 WHERE id = $2",
              [String.duplicate("f", 64), Ecto.UUID.dump!(attempt.id)]
            )
          end,
          mode: :savepoint
        )
      end

    assert error.postgres.code == :raise_exception
    assert error.postgres.message =~ "bank_transaction_mutation_attempts are immutable"

    delete_error =
      assert_raise Postgrex.Error, fn ->
        Repo.transaction(
          fn ->
            Repo.put_tenant(context.tenant.id)

            Repo.query!(
              "DELETE FROM bank_transaction_mutation_attempts WHERE id = $1",
              [Ecto.UUID.dump!(attempt.id)]
            )
          end,
          mode: :savepoint
        )
      end

    assert delete_error.postgres.code == :raise_exception

    other_tenant = TenantsFixtures.tenant_fixture()

    assert with_rls_role(fn ->
             Repo.with_tenant(other_tenant.id, fn ->
               Repo.get(BankTransactionMutationAttempt, attempt.id)
             end)
           end) == nil
  end

  test "bank matching leaves the deposit pending when the payment requires dimensions", ctx do
    invoice = invoice!(ctx, "bank-invoice-dimensions")
    transaction = bank_transaction!(ctx, amount: "20.00")

    Ledger.create_dimension_definition!(
      %{tenant_id: ctx.tenant.id, key: "region", label: "Region", required_scopes: ["payment"]},
      tenant: ctx.tenant.id,
      actor: ctx.actor
    )

    assert {:error, reason} =
             InvoiceMatcher.link_to_invoice(
               transaction,
               ctx.tenant,
               %{invoice.id => Decimal.new("20")},
               command(ctx, "invoice-dimensions")
             )

    assert inspect(reason) =~ "invalid_dimensions"
    assert TenantRecords.get!(ctx.tenant.id, BankTransaction, transaction.id).status == :pending
    assert TenantRecords.get!(ctx.tenant.id, Invoice, invoice.id).payment_status == :unpaid
    assert TenantRecords.count(ctx.tenant.id, Payment) == 0
    assert TenantRecords.count(ctx.tenant.id, BankTransactionMutationAttempt) == 0
  end

  test "accepted retry rejects a missing or tampered reciprocal application edge", context do
    invoice = invoice!(context, "bank-invoice-edge-tamper")
    transaction = bank_transaction!(context, amount: "20.00")
    opts = command(context, "invoice-edge-tamper")

    assert {:ok, posted} =
             Service.apply_to_invoices(
               transaction,
               %{invoice.id => Decimal.new("20")},
               context.tenant,
               opts
             )

    [edge] = application_edges(context.tenant.id, posted.document_id)

    Repo.with_tenant(context.tenant.id, fn ->
      assert {1, _} =
               DocumentEdge
               |> where([stored], stored.id == ^edge.id)
               |> Repo.update_all(
                 set: [
                   metadata: Map.put(edge.metadata, "application_evidence_digest", "tampered")
                 ]
               )
    end)

    counts = projection_counts(context.tenant.id)

    assert {:error, :bank_transaction_retry_authority_mismatch} =
             Service.apply_to_invoices(
               posted.bank_transaction,
               %{invoice.id => Decimal.new("20")},
               context.tenant,
               opts
             )

    assert projection_counts(context.tenant.id) == counts

    assert TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id).status ==
             :posted
  end

  test "unpost rejects a tampered persisted edge without partial reversal", context do
    transaction = bank_transaction!(context)

    assert {:ok, posted} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "edge-tamper-post")
             )

    attempt = attempt!(context.tenant.id, transaction.id, :post)
    edge = TenantRecords.get!(context.tenant.id, DocumentEdge, attempt.document_edge_id)

    Repo.with_tenant(context.tenant.id, fn ->
      assert {1, _} =
               DocumentEdge
               |> where([stored], stored.id == ^edge.id)
               |> Repo.update_all(
                 set: [
                   metadata: Map.put(edge.metadata, "authority_digest", String.duplicate("f", 64))
                 ]
               )
    end)

    counts = projection_counts(context.tenant.id)

    assert {:error, _reason} =
             Service.unpost(
               posted.bank_transaction,
               context.tenant,
               command(context, "edge-tamper-unpost")
             )

    current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)
    assert current.status == :posted
    assert current.canonical_document_version_id == posted.version_id
    assert projection_counts(context.tenant.id) == counts
    assert length(attempts(context.tenant.id, transaction.id)) == 1
  end

  test "every companion failure stage rolls back root, edge, bank state, attempt, and dispatch",
       context do
    for stage <- [:after_application, :after_edge, :after_bank_transaction, :after_attempt] do
      transaction =
        bank_transaction!(context, source_id: "rollback-#{stage}-#{Ecto.UUID.generate()}")

      before_jobs = length(all_enqueued(worker: RunPoliciesWorker))

      assert {:error, _reason} =
               Service.categorize_and_post(
                 transaction,
                 expense_categorization(context),
                 context.tenant,
                 command(context, "rollback-#{stage}", fault_stage: stage)
               )

      current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)
      assert current.status == :pending
      assert is_nil(current.canonical_document_version_id)
      assert attempts(context.tenant.id, transaction.id) == []
      assert bank_edges(context.tenant.id, transaction.id) == []

      expense_source_id = "bank-transaction:#{transaction.id}:expense"

      assert Repo.aggregate(
               from(expense in Expense,
                 where:
                   expense.tenant_id == ^context.tenant.id and
                     expense.source_id == ^expense_source_id
               ),
               :count,
               :id
             ) == 0

      assert length(all_enqueued(worker: RunPoliciesWorker)) == before_jobs
    end
  end

  test "unpost derives reversal only from the persisted attempt and withdraws the exact edge",
       context do
    transaction = bank_transaction!(context)

    assert {:ok, posted} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "unpost-seed")
             )

    prior = attempt!(context.tenant.id, transaction.id, :post)

    [posting_job] =
      all_enqueued(worker: RunPoliciesWorker)
      |> Enum.filter(&(&1.args["version_id"] == prior.target_version_id))

    assert :ok = perform_job(RunPoliciesWorker, posting_job.args)

    [original_journal] =
      JournalEntry
      |> Ash.Query.filter(canonical_document_id == ^prior.target_document_id)
      |> Ash.read!(tenant: context.tenant.id, authorize?: false)

    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    assert {:ok, unposted} =
             Service.unpost(
               posted.bank_transaction,
               context.tenant,
               command(context, "unpost-command")
             )

    assert unposted.bank_transaction.status == :pending
    assert is_nil(unposted.bank_transaction.canonical_document_version_id)

    reversal = attempt!(context.tenant.id, transaction.id, :unpost)
    assert reversal.reverses_attempt_id == prior.id
    assert reversal.target_document_id == prior.target_document_id

    assert get_in(reversal.authority, ["state", "reverses_attempt"]) == %{
             "accepted_at" => DateTime.to_iso8601(prior.accepted_at),
             "action" => "post",
             "authority_digest" => prior.authority_digest,
             "bank_head" => prior.bank_head,
             "bank_transaction_id" => prior.bank_transaction_id,
             "document_edge_id" => prior.document_edge_id,
             "group_kind" => Atom.to_string(prior.group_kind),
             "id" => prior.id,
             "inserted_at" => DateTime.to_iso8601(prior.inserted_at),
             "item_digest" => prior.item_digest,
             "item_key" => prior.item_key,
             "mutation_group_id" => prior.mutation_group_id,
             "predecessor_attempt_id" => "nil",
             "result_bank_head" => prior.result_bank_head,
             "reverses_attempt_id" => "nil",
             "root_mutation_id" => prior.root_mutation_id,
             "target_content_hash" => prior.target_content_hash,
             "target_document_id" => prior.target_document_id,
             "target_document_type" => prior.target_document_type,
             "target_version_id" => prior.target_version_id,
             "tenant_id" => prior.tenant_id
           }

    edge = TenantRecords.get!(context.tenant.id, DocumentEdge, prior.document_edge_id)
    assert edge.metadata["application_status"] == "withdrawn"
    assert edge.metadata["withdrawal_attempt_id"] == reversal.id

    head = TenantRecords.get!(context.tenant.id, CanonicalVersion, reversal.target_version_id)
    assert head.version_type == :tombstone
    assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs + 1

    [reversal_job] =
      all_enqueued(worker: RunPoliciesWorker)
      |> Enum.filter(&(&1.args["version_id"] == reversal.target_version_id))

    assert :ok = perform_job(RunPoliciesWorker, reversal_job.args)
    assert :ok = perform_job(RunPoliciesWorker, reversal_job.args)

    assert TenantRecords.get!(context.tenant.id, JournalEntry, original_journal.id).status in [
             :reversed,
             :superseded
           ]

    [reversal_journal] =
      JournalEntry
      |> Ash.Query.filter(canonical_document_version_id == ^reversal.target_version_id)
      |> Ash.read!(tenant: context.tenant.id, authorize?: false)

    assert reversal_journal.reverses_entry_id == original_journal.id

    orphan = bank_transaction!(context)

    orphan =
      orphan
      |> Ecto.Changeset.change(
        status: :posted,
        canonical_document_version_id: prior.target_version_id
      )
      |> Repo.update!()

    assert {:error, :bank_posting_attempt_missing} =
             Service.unpost(orphan, context.tenant, command(context, "unpost-orphan"))
  end

  test "unpost derives a stable cycle key when the authenticated host omits one", context do
    assert {:ok, posted} =
             Service.categorize_and_post(
               bank_transaction!(context),
               expense_categorization(context),
               context.tenant,
               command(context, "derived-single-post") |> Keyword.delete(:idempotency_key)
             )

    opts =
      command(context, "derived-single-unpost")
      |> Keyword.delete(:idempotency_key)
      |> Keyword.delete(:correlation_id)

    assert {:ok, first} = Service.unpost(posted.bank_transaction, context.tenant, opts)
    counts = projection_counts(context.tenant.id)

    assert {:ok, retry} = Service.unpost(first.bank_transaction, context.tenant, opts)
    assert retry.mutation_id == first.mutation_id
    assert projection_counts(context.tenant.id) == counts
  end

  for {type, amount, canonical_type} <- [
        {"credit_card_charge", "-42.50", "expense"},
        {"bank_fee", "-42.50", "expense"},
        {"credit_card_credit", "42.50", "refund"}
      ] do
    test "individual posting normalizes #{type} to #{canonical_type}", context do
      transaction = bank_transaction!(context, amount: unquote(amount))

      assert {:ok, result} =
               Service.categorize_and_post(
                 transaction,
                 %{
                   transaction_type: unquote(type),
                   expense_account_id: context.expense_account.id
                 },
                 context.tenant,
                 command(context, "individual-subtype")
               )

      assert result.bank_transaction.status == :posted
      assert result.bank_transaction.transaction_type == unquote(type)

      assert TenantRecords.get!(context.tenant.id, CanonicalVersion, result.version_id).payload[
               "transaction_type"
             ] ==
               unquote(canonical_type)
    end
  end

  test "bulk posting normalizes expense subtypes without changing bank classifications",
       context do
    cases = [
      {"expense", "-42.50", "expense"},
      {"credit_card_charge", "-42.50", "expense"},
      {"bank_fee", "-42.50", "expense"},
      {"refund", "42.50", "refund"},
      {"credit_card_credit", "42.50", "refund"}
    ]

    transactions =
      Enum.map(cases, fn {type, amount, _canonical_type} ->
        transaction = bank_transaction!(context, amount: amount)

        Banking.categorize_bank_transaction!(
          transaction,
          %{transaction_type: type, expense_account_id: context.expense_account.id},
          tenant: context.tenant.id,
          actor: context.actor
        )
      end)

    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    assert {:ok, results} =
             Service.post_batch(transactions, context.tenant, command(context, "batch-subtypes"))

    assert length(results) == length(cases)
    assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs + length(cases)

    for {result, {type, _amount, canonical_type}} <- Enum.zip(results, cases) do
      assert result.bank_transaction.status == :posted
      assert result.bank_transaction.transaction_type == type
      assert %Expense{} = result.linked_document
      assert result.linked_document.expense_account_id == context.expense_account.id

      assert TenantRecords.get!(context.tenant.id, CanonicalVersion, result.version_id).payload[
               "transaction_type"
             ] ==
               canonical_type

      policy_job =
        Enum.find(
          all_enqueued(worker: RunPoliciesWorker),
          &(&1.args["version_id"] == result.version_id)
        )

      assert :ok = perform_job(RunPoliciesWorker, policy_job.args)

      [journal] =
        JournalEntry
        |> Ash.Query.filter(canonical_document_version_id == ^result.version_id)
        |> Ash.read!(tenant: context.tenant.id, authorize?: false)

      lines =
        JournalEntryLine
        |> Ash.Query.filter(journal_entry_id == ^journal.id)
        |> Ash.read!(tenant: context.tenant.id, authorize?: false)

      expense_line = Enum.find(lines, &(&1.account_id == context.expense_account.id))
      payment_line = Enum.find(lines, &(&1.account_id == context.bank_account_gl.id))

      if canonical_type == "refund" do
        assert Decimal.eq?(expense_line.credit_amount, Decimal.new("42.50"))
        assert Decimal.eq?(payment_line.debit_amount, Decimal.new("42.50"))
      else
        assert Decimal.eq?(expense_line.debit_amount, Decimal.new("42.50"))
        assert Decimal.eq?(payment_line.credit_amount, Decimal.new("42.50"))
      end
    end
  end

  test "batch identity rejects duplicates and reordered retries", context do
    first =
      context
      |> bank_transaction!(source_id: "batch-first-#{Ecto.UUID.generate()}")
      |> categorize!(context)

    second =
      context
      |> bank_transaction!(source_id: "batch-second-#{Ecto.UUID.generate()}")
      |> categorize!(context)

    assert {:error, :bank_transaction_batch_item_duplicate} =
             Service.post_batch(
               [first, first],
               context.tenant,
               command(context, "batch-duplicate")
             )

    opts = command(context, "batch-order")
    assert {:ok, [_first, _second]} = Service.post_batch([first, second], context.tenant, opts)

    current_first = TenantRecords.get!(context.tenant.id, BankTransaction, first.id)
    current_second = TenantRecords.get!(context.tenant.id, BankTransaction, second.id)

    assert {:error, :bank_transaction_batch_order_mismatch} =
             Service.post_batch([current_second, current_first], context.tenant, opts)

    unpost_opts = command(context, "batch-unpost-order")

    assert {:ok, unposted} =
             Service.unpost_batch([current_first, current_second], context.tenant, unpost_opts)

    assert {:error, :bank_transaction_batch_order_mismatch} =
             Service.unpost_batch(
               unposted |> Enum.map(& &1.bank_transaction) |> Enum.reverse(),
               context.tenant,
               unpost_opts
             )
  end

  test "partial post and unpost batches keep one open group and append only missing items",
       context do
    first =
      context
      |> bank_transaction!(source_id: "partial-batch-first-#{Ecto.UUID.generate()}")
      |> categorize!(context)

    second =
      context
      |> bank_transaction!(source_id: "partial-batch-second-#{Ecto.UUID.generate()}")
      |> categorize!(context)

    post_opts = command(context, "partial-batch-post", progress_pid: self())

    assert {:error, {:bank_transaction_batch_failed, _post_reason, [accepted_first]}} =
             Service.post_batch(
               [first, second],
               context.tenant,
               Keyword.put(post_opts, :fault_stage, {second.id, :after_edge})
             )

    assert_post_progress(2)
    first_attempt = attempt!(context.tenant.id, first.id, :post)
    first_mutation_id = first_attempt.root_mutation_id

    assert TenantRecords.get!(
             context.tenant.id,
             LedgerMutationGroup,
             first_attempt.mutation_group_id
           ).status == :open

    assert TenantRecords.get!(context.tenant.id, BankTransaction, first.id).status == :posted
    assert TenantRecords.get!(context.tenant.id, BankTransaction, second.id).status == :pending
    assert attempts(context.tenant.id, second.id) == []
    assert accepted_first.mutation_id == first_mutation_id

    current_first = TenantRecords.get!(context.tenant.id, BankTransaction, first.id)
    current_second = TenantRecords.get!(context.tenant.id, BankTransaction, second.id)

    assert {:ok, [retried_first, posted_second]} =
             Service.post_batch([current_first, current_second], context.tenant, post_opts)

    assert_post_progress(2)
    assert retried_first.mutation_id == first_mutation_id

    assert TenantRecords.get!(
             context.tenant.id,
             LedgerMutationGroup,
             first_attempt.mutation_group_id
           ).status == :committed

    assert length(attempts(context.tenant.id, first.id)) == 1
    assert length(attempts(context.tenant.id, second.id)) == 1

    unpost_opts = command(context, "partial-batch-unpost")

    assert {:error, {:bank_transaction_batch_failed, _unpost_reason, [accepted_unpost]}} =
             Service.unpost_batch(
               [retried_first.bank_transaction, posted_second.bank_transaction],
               context.tenant,
               Keyword.put(unpost_opts, :fault_stage, {second.id, :after_edge})
             )

    first_unpost_attempt = attempt!(context.tenant.id, first.id, :unpost)
    first_unpost_mutation_id = first_unpost_attempt.root_mutation_id
    assert accepted_unpost.mutation_id == first_unpost_mutation_id

    assert TenantRecords.get!(
             context.tenant.id,
             LedgerMutationGroup,
             first_unpost_attempt.mutation_group_id
           ).status == :open

    assert TenantRecords.get!(context.tenant.id, BankTransaction, first.id).status == :pending
    assert TenantRecords.get!(context.tenant.id, BankTransaction, second.id).status == :posted

    assert {:ok, [retried_unpost, _second_unpost]} =
             Service.unpost_batch(
               [
                 TenantRecords.get!(context.tenant.id, BankTransaction, first.id),
                 TenantRecords.get!(context.tenant.id, BankTransaction, second.id)
               ],
               context.tenant,
               unpost_opts
             )

    assert retried_unpost.mutation_id == first_unpost_mutation_id

    assert TenantRecords.get!(
             context.tenant.id,
             LedgerMutationGroup,
             first_unpost_attempt.mutation_group_id
           ).status ==
             :committed

    assert length(attempts(context.tenant.id, first.id)) == 2
    assert length(attempts(context.tenant.id, second.id)) == 2
  end

  test "derived batch authority retries post and unpost without replaying side effects",
       context do
    first =
      context
      |> bank_transaction!(source_id: "derived-batch-first-#{Ecto.UUID.generate()}")
      |> categorize!(context)

    second =
      context
      |> bank_transaction!(source_id: "derived-batch-second-#{Ecto.UUID.generate()}")
      |> categorize!(context)

    post_opts = command(context, "derived-batch-post") |> Keyword.delete(:idempotency_key)

    assert {:ok, posted} = Service.post_batch([first, second], context.tenant, post_opts)
    post_mutations = Enum.map(posted, & &1.mutation_id)
    posted_transactions = Enum.map(posted, & &1.bank_transaction)
    post_counts = projection_counts(context.tenant.id)

    assert {:ok, post_retry} =
             Service.post_batch(posted_transactions, context.tenant, post_opts)

    assert Enum.map(post_retry, & &1.mutation_id) == post_mutations
    assert projection_counts(context.tenant.id) == post_counts

    unpost_opts = command(context, "derived-batch-unpost") |> Keyword.delete(:idempotency_key)

    assert {:ok, unposted} =
             Service.unpost_batch(posted_transactions, context.tenant, unpost_opts)

    unpost_mutations = Enum.map(unposted, & &1.mutation_id)
    unposted_transactions = Enum.map(unposted, & &1.bank_transaction)
    unpost_counts = projection_counts(context.tenant.id)

    assert {:ok, unpost_retry} =
             Service.unpost_batch(unposted_transactions, context.tenant, unpost_opts)

    assert Enum.map(unpost_retry, & &1.mutation_id) == unpost_mutations
    assert projection_counts(context.tenant.id) == unpost_counts

    assert {:error, _reordered_derived_identity_rejected} =
             Service.unpost_batch(
               Enum.reverse(unposted_transactions),
               context.tenant,
               unpost_opts
             )
  end

  test "a new post after exact unpost creates a chained target and remains exactly once",
       context do
    transaction = bank_transaction!(context)
    categorization = expense_categorization(context)

    assert {:ok, first} =
             Service.categorize_and_post(
               transaction,
               categorization,
               context.tenant,
               command(context, "repost-first")
             )

    assert {:ok, unposted} =
             Service.unpost(
               first.bank_transaction,
               context.tenant,
               command(context, "repost-unpost")
             )

    unpost_attempt_id = unposted.bank_transaction.metadata["bank_unpost_attempt_id"]
    assert is_binary(unpost_attempt_id)

    opts = command(context, "repost-second")

    assert {:ok, second} =
             Service.categorize_and_post(
               unposted.bank_transaction,
               categorization,
               context.tenant,
               opts
             )

    refute second.document_id == first.document_id

    second_attempt =
      TenantRecords.get!(
        context.tenant.id,
        BankTransactionMutationAttempt,
        second.bank_transaction.metadata["bank_mutation_attempt_id"]
      )

    assert second_attempt.predecessor_attempt_id == unpost_attempt_id

    assert get_in(second_attempt.authority, ["state", "predecessor_attempt", "id"]) ==
             unpost_attempt_id

    assert TenantRecords.get!(context.tenant.id, CanonicalVersion, second.version_id).payload[
             "source_id"
           ] ==
             "bank-transaction:#{transaction.id}:expense:after:#{unpost_attempt_id}"

    edges = bank_edges(context.tenant.id, transaction.id)
    assert Enum.count(edges, &(&1.metadata["application_status"] == "withdrawn")) == 1
    assert Enum.count(edges, &(&1.metadata["application_status"] == "active")) == 1

    counts = projection_counts(context.tenant.id)

    assert {:ok, retry} =
             Service.categorize_and_post(
               second.bank_transaction,
               categorization,
               context.tenant,
               opts
             )

    assert retry.mutation_id == second.mutation_id
    assert projection_counts(context.tenant.id) == counts
  end

  test "prior-attempt evidence stays fixed-size across repeated post and unpost cycles",
       context do
    transaction = bank_transaction!(context)
    categorization = expense_categorization(context)

    {_transaction, authority_sizes} =
      Enum.reduce(1..4, {transaction, []}, fn cycle, {current, sizes} ->
        assert {:ok, posted} =
                 Service.categorize_and_post(
                   current,
                   categorization,
                   context.tenant,
                   command(context, "bounded-cycle-post-#{cycle}")
                 )

        assert {:ok, unposted} =
                 Service.unpost(
                   posted.bank_transaction,
                   context.tenant,
                   command(context, "bounded-cycle-unpost-#{cycle}")
                 )

        unpost_attempt =
          TenantRecords.get!(
            context.tenant.id,
            BankTransactionMutationAttempt,
            unposted.bank_transaction.metadata["bank_unpost_attempt_id"]
          )

        prior = get_in(unpost_attempt.authority, ["state", "reverses_attempt"])
        refute Map.has_key?(prior, "authority")
        assert is_binary(prior["authority_digest"])

        {unposted.bank_transaction, [byte_size(Jason.encode!(unpost_attempt.authority)) | sizes]}
      end)

    assert Enum.max(authority_sizes) < 262_144
    assert Enum.max(authority_sizes) - Enum.min(authority_sizes) < 2_048
  end

  test "stale bank heads and cross-tenant bank transactions fail without side effects", context do
    transaction = bank_transaction!(context, amount: "10.00")

    {:ok, _updated} =
      Banking.categorize_bank_transaction(
        transaction,
        %{category: "changed-after-selection"},
        tenant: context.tenant.id,
        actor: context.actor
      )

    assert {:error, _reason} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "stale-head")
             )

    assert attempts(context.tenant.id, transaction.id) == []
    assert bank_edges(context.tenant.id, transaction.id) == []

    other_tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    assert {:error, :tenant_mismatch} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               other_tenant,
               command(context, "cross-tenant")
             )

    other_invoice =
      invoice!(
        %{tenant: other_tenant, customer: customer!(other_tenant)},
        "cross-tenant-bank-target"
      )

    assert {:error, :bank_transaction_selected_invoice_missing} =
             Service.apply_to_invoices(
               transaction,
               %{other_invoice.id => Decimal.new("10")},
               context.tenant,
               command(context, "cross-tenant-target")
             )

    assert attempts(context.tenant.id, transaction.id) == []
    assert bank_edges(context.tenant.id, transaction.id) == []
  end

  test "matching a manually recorded receipt cannot settle a second invoice", context do
    invoice = invoice!(context, "manual-receipt")
    other = invoice!(context, "duplicate-bank-receipt")
    deposit = bank_transaction!(context, amount: "100", reference_number: "ACH-42")
    provenance = workflow_provenance(:create, "manual-receipt")

    assert {:ok, %{document_id: id}} = record_receipt(context, invoice, "ACH-42", provenance)
    before = projection_counts(context.tenant.id)

    assert {:error, {:processing_failed, %{detail: %{message: ":duplicate_payment"}}}} =
             apply_deposit(context, deposit, other)

    assert {:ok, %{document_id: ^id}} = record_receipt(context, invoice, "ACH-42", provenance)
    assert projection_counts(context.tenant.id) == before
    assert tenant_count(Payment, context.tenant.id) == 1
    assert TenantRecords.get!(context.tenant.id, BankTransaction, deposit.id).status == :pending
    assert TenantRecords.get!(context.tenant.id, Invoice, other.id).payment_status == :unpaid
    assert TenantRecords.get!(context.tenant.id, Invoice, invoice.id).payment_status == :paid
  end

  test "a matched deposit blocks manual duplication but permits a distinct receipt", context do
    invoice = invoice!(context, "bank-receipt")
    other = invoice!(context, "second-receipt")
    deposit = bank_transaction!(context, amount: "100", reference_number: "ACH-43")

    assert {:ok, %{document_id: id, bank_transaction: posted}} =
             apply_deposit(context, deposit, invoice)

    before = projection_counts(context.tenant.id)

    assert {:error, {:processing_failed, %{detail: %{message: ":duplicate_payment"}}}} =
             record_receipt(context, other, "ACH-43", workflow_provenance(:create, "duplicate"))

    assert {:ok, %{document_id: ^id}} = apply_deposit(context, posted, invoice)
    assert projection_counts(context.tenant.id) == before
    assert tenant_count(Payment, context.tenant.id) == 1
    assert TenantRecords.get!(context.tenant.id, Invoice, other.id).payment_status == :unpaid

    assert {:ok, _} =
             record_receipt(context, other, "ACH-44", workflow_provenance(:create, "different"))

    assert tenant_count(Payment, context.tenant.id) == 2
    assert TenantRecords.get!(context.tenant.id, Invoice, other.id).payment_status == :paid
  end

  test "bulk assignment cannot move an applied receipt onto an existing bank match", ctx do
    first = invoice!(ctx, "bank-bulk")
    second = invoice!(ctx, "manual-bulk")
    deposit = bank_transaction!(ctx, amount: "100", reference_number: "ACH-45")
    assert {:ok, _} = apply_deposit(ctx, deposit, first)
    cash = account_by_slot!(ctx.tenant.id, "cash")

    assert {:ok, %{document_id: id}} =
             record_receipt(
               %{ctx | bank_account_gl: cash},
               second,
               "ACH-45",
               workflow_provenance(:create, "manual-bulk")
             )

    payment = TenantRecords.get!(ctx.tenant.id, Payment, id)

    provenance =
      workflow_provenance(:bulk_assign_deposit_account, "reassign") |> Keyword.put(:surface, :ui)

    assert {:ok, %{failure_count: 1, results: [%{result: {:error, reason}}]}} =
             PaymentWorkflow.perform_bulk_action(
               ctx.tenant,
               [payment],
               :assign_deposit_account,
               ctx.bank_account_gl.id,
               actor: ctx.actor,
               actor_provenance: provenance
             )

    assert inspect(reason) =~ "duplicate_payment"
    assert TenantRecords.get!(ctx.tenant.id, Payment, id).deposit_account_id == cash.id
    assert TenantRecords.get!(ctx.tenant.id, Invoice, second.id).payment_status == :paid
  end

  test "a missing reference does not bypass cross-channel duplicate detection", context do
    invoice = invoice!(context, "manual-no-ref")
    other = invoice!(context, "bank-no-ref")
    deposit = bank_transaction!(context, amount: "100")

    assert {:ok, _} =
             record_receipt(context, invoice, nil, workflow_provenance(:create, "no-ref"))

    assert {:error, {:processing_failed, %{detail: %{message: ":duplicate_payment"}}}} =
             apply_deposit(context, deposit, other)

    assert tenant_count(Payment, context.tenant.id) == 1
  end

  test "invoice matches skip paid invoices and score the remaining balance", context do
    paid = invoice!(context, "already-paid")
    partial = invoice!(context, "partially-paid")
    open = invoice!(context, "open")
    hundred = bank_transaction!(context, amount: "100", reference_number: "ACH-46")
    forty = bank_transaction!(context, amount: "40")
    sixty = bank_transaction!(context, amount: "60")

    assert {:ok, _} =
             record_receipt(context, paid, "ACH-45", workflow_provenance(:create, "paid"))

    assert {:ok, _} = apply_deposit(context, forty, partial)

    assert {:ok, [match]} =
             InvoiceMatcher.suggest_matches(hundred, context.tenant, actor: context.actor)

    assert match.invoice.id == open.id

    assert {:ok, [match]} =
             InvoiceMatcher.suggest_matches(sixty, context.tenant, actor: context.actor)

    assert match.invoice.id == partial.id
    assert :exact_amount in match.match_reasons
    assert Decimal.eq?(match.amount_difference, 0)
  end

  test "matching an invoice locks its row for update before its version", context do
    invoice = invoice!(context, "bank-invoice-lock-order")
    deposit = bank_transaction!(context, amount: "42.50")
    handler = make_ref()
    key = "#{context.tenant.id}:#{invoice.id}"

    :ok =
      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.track_invoice_locks/4,
        {self(), key}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _} = apply_deposit(context, deposit, invoice)
    assert_received {:invoice_lock, first}
    assert first == :row
    assert_received {:invoice_lock, :version}
  end

  def track_invoice_locks(_, _, %{query: query, params: params}, {owner, key}) do
    cond do
      query =~ "finance_invoices" and query =~ "FOR UPDATE" ->
        send(owner, {:invoice_lock, :row})

      query =~ "pg_advisory_xact_lock" and params == [key] ->
        send(owner, {:invoice_lock, :version})

      true ->
        :ok
    end
  end

  test "explicit Invoice application is one bank root with reciprocal child effects and rollback",
       context do
    invoice = invoice!(context, "bank-invoice-application")
    transaction = bank_transaction!(context, amount: "42.50")

    assert {:ok, result} =
             InvoiceMatcher.link_to_invoice(
               transaction,
               context.tenant,
               %{invoice.id => Decimal.new("42.50")},
               command(context, "invoice-application")
             )

    assert %Payment{} = result.linked_document
    applied = TenantRecords.get!(context.tenant.id, Invoice, invoice.id)
    assert Decimal.eq?(applied.amount_paid, Decimal.new("42.50"))
    assert Decimal.eq?(applied.balance_due, Decimal.new("57.50"))
    assert applied.payment_status == :partially_paid

    attempt = attempt!(context.tenant.id, transaction.id, :post)

    assert get_in(attempt.authority, ["state", "application_authority", "kind"]) ==
             "payment_application_authority"

    assert [%{"document_id" => document_id, "version_id" => version_id}] =
             get_in(attempt.authority, ["state", "resource_heads"])

    assert document_id == invoice.id
    assert is_binary(version_id)

    assert Enum.any?(application_edges(context.tenant.id, result.document_id), fn edge ->
             edge.target_document_id == invoice.id and
               edge.metadata["application_status"] == "active"
           end)

    assert {:ok, invoice_retry} =
             InvoiceMatcher.link_to_invoice(
               result.bank_transaction,
               context.tenant,
               %{invoice.id => Decimal.new("42.50")},
               command(context, "invoice-application")
             )

    assert %Payment{id: payment_id} = invoice_retry.linked_document
    assert payment_id == result.document_id

    wrong_customer_transaction = bank_transaction!(context, amount: "10.00")
    other_customer = customer!(context.tenant)

    assert {:error, :bank_transaction_invoice_customer_mismatch} =
             Service.apply_to_invoices(
               wrong_customer_transaction,
               %{invoice.id => Decimal.new("10")},
               context.tenant,
               command(context, "invoice-party-mismatch",
                 categorization: %{"customer_id" => other_customer.id}
               )
             )

    assert attempts(context.tenant.id, wrong_customer_transaction.id) == []

    partial_invoice = invoice!(context, "bank-invoice-partial-bank-amount")
    partial_transaction = bank_transaction!(context, amount: "40.00")

    assert {:error, :bank_transaction_application_amount_mismatch} =
             Service.apply_to_invoices(
               partial_transaction,
               %{partial_invoice.id => Decimal.new("25")},
               context.tenant,
               command(context, "invoice-partial-bank-amount")
             )

    assert TenantRecords.get!(context.tenant.id, BankTransaction, partial_transaction.id).status ==
             :pending

    assert attempts(context.tenant.id, partial_transaction.id) == []

    rollback_invoice = invoice!(context, "bank-invoice-rollback")
    rollback_transaction = bank_transaction!(context, amount: "40.00")

    assert {:error, _reason} =
             InvoiceMatcher.link_to_invoice(
               rollback_transaction,
               context.tenant,
               %{rollback_invoice.id => Decimal.new("40.00")},
               command(context, "invoice-application-rollback",
                 application_fault_stage: {:after_invoice, rollback_invoice.id}
               )
             )

    unchanged = TenantRecords.get!(context.tenant.id, Invoice, rollback_invoice.id)
    assert Decimal.eq?(unchanged.amount_paid, Decimal.new("0"))
    assert Decimal.eq?(unchanged.balance_due, Decimal.new("100"))
    assert unchanged.payment_status == :unpaid
    assert attempts(context.tenant.id, rollback_transaction.id) == []
    assert bank_edges(context.tenant.id, rollback_transaction.id) == []

    assert TenantRecords.get!(context.tenant.id, BankTransaction, rollback_transaction.id).status ==
             :pending
  end

  test "every outer failure rolls back Payment application, root, edge, bank state, and attempt",
       context do
    for stage <- [:after_application, :after_edge, :after_bank_transaction, :after_attempt] do
      invoice = invoice!(context, "bank-invoice-outer-rollback-#{stage}")

      transaction =
        bank_transaction!(context,
          amount: "25.00",
          source_id: "invoice-outer-rollback-#{stage}-#{Ecto.UUID.generate()}"
        )

      assert {:error, _reason} =
               Service.apply_to_invoices(
                 transaction,
                 %{invoice.id => Decimal.new("25")},
                 context.tenant,
                 command(context, "invoice-outer-rollback-#{stage}", fault_stage: stage)
               )

      unchanged = TenantRecords.get!(context.tenant.id, Invoice, invoice.id)
      assert Decimal.eq?(unchanged.amount_paid, Decimal.new("0"))
      assert Decimal.eq?(unchanged.balance_due, Decimal.new("100"))
      assert unchanged.payment_status == :unpaid

      assert TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id).status ==
               :pending

      assert attempts(context.tenant.id, transaction.id) == []
      assert bank_edges(context.tenant.id, transaction.id) == []

      payment_source_id = "bank-transaction:#{transaction.id}:payment"

      assert Repo.aggregate(
               from(payment in Payment,
                 where:
                   payment.tenant_id == ^context.tenant.id and
                     payment.source_id == ^payment_source_id
               ),
               :count,
               :id
             ) == 0
    end
  end

  test "explicit VendorBill application authenticates allocation identity and balance child",
       context do
    bill = vendor_bill!(context, "bank-bill-application")
    transaction = bank_transaction!(context, amount: "-60.00")

    assert {:ok, result} =
             BillMatcher.link_to_bill(
               transaction,
               context.tenant,
               %{document_type: :vendor_bill, document: bill},
               Decimal.new("60.00"),
               command(context, "vendor-bill-application")
             )

    assert %BillPayment{} = result.document
    assert result.document.payment_account_id == context.bank_account_gl.id
    applied = TenantRecords.get!(context.tenant.id, VendorBill, bill.id)
    assert Decimal.eq?(applied.amount_paid, Decimal.new("60"))
    assert Decimal.eq?(applied.amount_remaining, Decimal.new("40"))
    assert applied.payment_status == :partially_paid

    attempt = attempt!(context.tenant.id, transaction.id, :post)

    assert get_in(attempt.authority, ["state", "application_authority", "kind"]) ==
             "bill_payment_application_authority"

    [allocation] =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, result.version_id).payload[
        "allocations"
      ]

    assert allocation["bill_id"] == bill.id
    assert is_binary(allocation["allocation_id"])

    [policy_job] =
      all_enqueued(worker: RunPoliciesWorker)
      |> Enum.filter(&(&1.args["version_id"] == result.version_id))

    assert :ok = perform_job(RunPoliciesWorker, policy_job.args)

    [journal] =
      JournalEntry
      |> Ash.Query.filter(canonical_document_version_id == ^result.version_id)
      |> Ash.read!(tenant: context.tenant.id, authorize?: false)

    journal_account_ids =
      JournalEntryLine
      |> Ash.Query.filter(journal_entry_id == ^journal.id)
      |> Ash.read!(tenant: context.tenant.id, authorize?: false)
      |> Enum.map(& &1.account_id)

    assert context.bank_account_gl.id in journal_account_ids

    assert {:ok, bill_retry} =
             BillMatcher.link_to_bill(
               result.bank_transaction,
               context.tenant,
               %{document_type: :vendor_bill, document: bill},
               Decimal.new("60.00"),
               command(context, "vendor-bill-application")
             )

    assert %BillPayment{id: bill_payment_id} = bill_retry.document
    assert bill_payment_id == result.document.id

    wrong_vendor_transaction = bank_transaction!(context, amount: "-15.00")
    other_vendor = vendor!(context.tenant)

    assert {:error, :bank_transaction_vendor_mismatch} =
             Service.apply_to_vendor_bill(
               wrong_vendor_transaction,
               bill.id,
               Decimal.new("15"),
               context.tenant,
               command(context, "bill-party-mismatch",
                 categorization: %{"vendor_id" => other_vendor.id}
               )
             )

    assert attempts(context.tenant.id, wrong_vendor_transaction.id) == []

    unmatched = vendor_bill!(context, "bank-bill-partial-bank-amount")
    partial_transaction = bank_transaction!(context, amount: "-60.00")

    assert {:error, :bank_transaction_application_amount_mismatch} =
             Service.apply_to_vendor_bill(
               partial_transaction,
               unmatched.id,
               Decimal.new("40"),
               context.tenant,
               command(context, "vendor-bill-partial-bank-amount")
             )

    assert TenantRecords.get!(context.tenant.id, BankTransaction, partial_transaction.id).status ==
             :pending

    assert attempts(context.tenant.id, partial_transaction.id) == []

    rollback_bill = vendor_bill!(context, "bank-bill-rollback")
    rollback_transaction = bank_transaction!(context, amount: "-45.00")

    assert {:error, _reason} =
             Service.apply_to_vendor_bill(
               rollback_transaction,
               rollback_bill.id,
               Decimal.new("45"),
               context.tenant,
               command(context, "vendor-bill-rollback",
                 application_fault_stage: {:after_vendor_bill, rollback_bill.id}
               )
             )

    unchanged = TenantRecords.get!(context.tenant.id, VendorBill, rollback_bill.id)
    assert Decimal.eq?(unchanged.amount_paid, Decimal.new("0"))
    assert Decimal.eq?(unchanged.amount_remaining, Decimal.new("100"))
    assert unchanged.payment_status == :unpaid

    assert TenantRecords.get!(context.tenant.id, BankTransaction, rollback_transaction.id).status ==
             :pending

    assert attempts(context.tenant.id, rollback_transaction.id) == []
    assert bank_edges(context.tenant.id, rollback_transaction.id) == []
  end

  test "unposting a BillPayment application restores the exact VendorBill and is exactly once",
       context do
    bill = vendor_bill!(context, "bank-bill-unpost")
    transaction = bank_transaction!(context, amount: "-35.00")

    assert {:ok, posted} =
             Service.apply_to_vendor_bill(
               transaction,
               bill.id,
               Decimal.new("35"),
               context.tenant,
               command(context, "vendor-bill-unpost-seed")
             )

    assert %BillPayment{} = posted.linked_document
    applied = TenantRecords.get!(context.tenant.id, VendorBill, bill.id)
    assert Decimal.eq?(applied.amount_paid, Decimal.new("35"))
    assert Decimal.eq?(applied.amount_remaining, Decimal.new("65"))
    assert applied.payment_status == :partially_paid

    unpost_opts = command(context, "vendor-bill-unpost")
    assert {:ok, unposted} = Service.unpost(posted.bank_transaction, context.tenant, unpost_opts)

    restored = TenantRecords.get!(context.tenant.id, VendorBill, bill.id)
    assert Decimal.eq?(restored.amount_paid, Decimal.new("0"))
    assert Decimal.eq?(restored.amount_remaining, Decimal.new("100"))
    assert restored.payment_status == :unpaid
    assert TenantRecords.get!(context.tenant.id, BillPayment, posted.document_id).status == :void

    assert Enum.all?(application_edges(context.tenant.id, posted.document_id), fn edge ->
             edge.metadata["application_status"] == "withdrawn"
           end)

    counts = projection_counts(context.tenant.id)
    current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)

    assert {:ok, retry} = Service.unpost(current, context.tenant, unpost_opts)
    assert retry.mutation_id == unposted.mutation_id
    assert projection_counts(context.tenant.id) == counts
  end

  test "unposting a Payment application atomically restores Invoice balance and is exactly once",
       context do
    invoice = invoice!(context, "bank-invoice-unpost")
    transaction = bank_transaction!(context, amount: "75.00")

    assert {:ok, posted} =
             Service.apply_to_invoices(
               transaction,
               %{invoice.id => Decimal.new("75.00")},
               context.tenant,
               command(context, "invoice-unpost-seed")
             )

    unpost_opts = command(context, "invoice-unpost")

    assert {:ok, unposted} =
             Service.unpost(posted.bank_transaction, context.tenant, unpost_opts)

    assert unposted.bank_transaction.status == :pending
    restored = TenantRecords.get!(context.tenant.id, Invoice, invoice.id)
    assert Decimal.eq?(restored.amount_paid, Decimal.new("0"))
    assert Decimal.eq?(restored.balance_due, Decimal.new("100"))
    assert restored.payment_status == :unpaid
    assert TenantRecords.get!(context.tenant.id, Payment, posted.document_id).status == :void

    assert Enum.all?(application_edges(context.tenant.id, posted.document_id), fn edge ->
             edge.metadata["application_status"] == "withdrawn"
           end)

    counts = projection_counts(context.tenant.id)
    current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)

    assert {:ok, retry} = Service.unpost(current, context.tenant, unpost_opts)
    assert retry.mutation_id == unposted.mutation_id
    assert projection_counts(context.tenant.id) == counts
  end

  test "every unpost failure restores the accepted Payment application and posting authority",
       context do
    for stage <- [:after_application, :after_edge, :after_bank_transaction, :after_attempt] do
      invoice = invoice!(context, "bank-invoice-unpost-rollback-#{stage}")

      transaction =
        bank_transaction!(context,
          amount: "30.00",
          source_id: "invoice-unpost-rollback-#{stage}-#{Ecto.UUID.generate()}"
        )

      assert {:ok, posted} =
               Service.apply_to_invoices(
                 transaction,
                 %{invoice.id => Decimal.new("30")},
                 context.tenant,
                 command(context, "invoice-unpost-rollback-seed-#{stage}")
               )

      baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

      assert {:error, _reason} =
               Service.unpost(
                 posted.bank_transaction,
                 context.tenant,
                 command(context, "invoice-unpost-rollback-#{stage}", fault_stage: stage)
               )

      current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)
      assert current.status == :posted
      assert current.canonical_document_version_id == posted.version_id

      still_applied = TenantRecords.get!(context.tenant.id, Invoice, invoice.id)
      assert Decimal.eq?(still_applied.amount_paid, Decimal.new("30"))
      assert Decimal.eq?(still_applied.balance_due, Decimal.new("70"))
      assert still_applied.payment_status == :partially_paid

      assert TenantRecords.get!(context.tenant.id, Payment, posted.document_id).status ==
               :completed

      assert Enum.all?(application_edges(context.tenant.id, posted.document_id), fn edge ->
               edge.metadata["application_status"] == "active"
             end)

      assert [post_attempt] = attempts(context.tenant.id, transaction.id)
      assert post_attempt.action == :post

      assert TenantRecords.get!(context.tenant.id, DocumentEdge, post_attempt.document_edge_id).metadata[
               "application_status"
             ] ==
               "active"

      assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs
    end
  end

  test "explicit existing Expense match has no hidden application child", context do
    other_payment_account = account!(context.tenant.id, "other-expense-payment-account", "asset")

    mismatched_expense =
      expense!(context, "bank-expense-account-mismatch",
        payment_account_id: other_payment_account.id
      )

    mismatched_transaction = bank_transaction!(context)

    assert {:error, :bank_transaction_payment_account_mismatch} =
             BillMatcher.link_to_bill(
               mismatched_transaction,
               context.tenant,
               %{document_type: :expense, document: mismatched_expense},
               Decimal.new("42.50"),
               command(context, "expense-account-mismatch")
             )

    assert attempts(context.tenant.id, mismatched_transaction.id) == []

    expense = expense!(context, "bank-expense-match")
    transaction = bank_transaction!(context)

    assert {:ok, result} =
             BillMatcher.link_to_bill(
               transaction,
               context.tenant,
               %{document_type: :expense, document: expense},
               Decimal.new("42.50"),
               command(context, "expense-match")
             )

    assert result.document.id == expense.id

    assert get_in(TenantRecords.get!(context.tenant.id, Expense, expense.id).metadata, [
             "bank_transaction_match",
             "bank_transaction_id"
           ]) ==
             transaction.id

    attempt = attempt!(context.tenant.id, transaction.id, :post)
    assert get_in(attempt.authority, ["state", "application_authority"]) == nil

    mutations =
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant.id and
          mutation.mutation_group_id == ^attempt.mutation_group_id
      )
      |> then(&TenantRecords.all(context.tenant.id, &1))

    assert Enum.map(mutations, &{&1.document_type, &1.document_id}) == [
             {"finance.expense", expense.id}
           ]

    edge = TenantRecords.get!(context.tenant.id, DocumentEdge, attempt.document_edge_id)
    assert edge.edge_type == :matches
    assert edge.target_document_type == "expense"

    competing_transaction = bank_transaction!(context)

    assert {:error, :bank_transaction_selected_expense_already_matched} =
             BillMatcher.link_to_bill(
               competing_transaction,
               context.tenant,
               %{document_type: :expense, document: expense},
               Decimal.new("42.50"),
               command(context, "expense-match-competing")
             )

    assert TenantRecords.get!(context.tenant.id, BankTransaction, competing_transaction.id).status ==
             :pending

    assert attempts(context.tenant.id, competing_transaction.id) == []
    assert bank_edges(context.tenant.id, competing_transaction.id) == []

    unpost_opts = command(context, "expense-match-unpost")
    assert {:ok, unposted} = Service.unpost(result.bank_transaction, context.tenant, unpost_opts)

    refute get_in(TenantRecords.get!(context.tenant.id, Expense, expense.id).metadata, [
             "bank_transaction_match"
           ])

    repost_opts =
      context
      |> command("expense-match-derived-repost")
      |> Keyword.delete(:idempotency_key)
      |> Keyword.delete(:correlation_id)

    assert {:ok, reposted} =
             BillMatcher.link_to_bill(
               unposted.bank_transaction,
               context.tenant,
               %{
                 document_type: :expense,
                 document: TenantRecords.get!(context.tenant.id, Expense, expense.id)
               },
               Decimal.new("42.50"),
               repost_opts
             )

    assert reposted.document.id == expense.id
    counts = projection_counts(context.tenant.id)

    assert {:ok, expense_retry} =
             BillMatcher.link_to_bill(
               reposted.bank_transaction,
               context.tenant,
               %{
                 document_type: :expense,
                 document: TenantRecords.get!(context.tenant.id, Expense, expense.id)
               },
               Decimal.new("42.50"),
               repost_opts
             )

    assert expense_retry.document.id == expense.id
    assert projection_counts(context.tenant.id) == counts
  end

  test "Deposit posting owns one root and stable line without assignment children", context do
    transaction = bank_transaction!(context, amount: "125.00")
    post_opts = command(context, "deposit-post")

    assert {:ok, posted} =
             Service.categorize_and_post(
               transaction,
               %{
                 transaction_type: "deposit",
                 revenue_account_id: context.revenue_account.id
               },
               context.tenant,
               post_opts
             )

    assert %Deposit{} = posted.linked_document
    assert posted.linked_document.status == :deposited
    assert posted.linked_document.deposit_to_account_id == context.bank_account_gl.id

    [line] =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, posted.version_id).payload["lines"]

    assert is_binary(line["line_key"])
    assert line["account_id"] == context.revenue_account.id
    assert line["source_document_type"] == "other"
    assert is_nil(line["source_document_id"])

    attempt = attempt!(context.tenant.id, transaction.id, :post)

    assert get_in(attempt.authority, ["state", "application_authority"]) == nil

    assert CanonicalMutation
           |> where(
             [mutation],
             mutation.tenant_id == ^context.tenant.id and
               mutation.mutation_group_id == ^attempt.mutation_group_id
           )
           |> then(&TenantRecords.count(context.tenant.id, &1)) == 1

    refute Repo.exists?(
             from(edge in DocumentEdge,
               where:
                 edge.tenant_id == ^context.tenant.id and
                   edge.source_document_id == ^posted.document_id
             )
           )

    counts = projection_counts(context.tenant.id)

    assert {:ok, deposit_retry} =
             Service.categorize_and_post(
               posted.bank_transaction,
               %{
                 transaction_type: "deposit",
                 revenue_account_id: context.revenue_account.id
               },
               context.tenant,
               post_opts
             )

    assert deposit_retry.mutation_id == posted.mutation_id
    assert projection_counts(context.tenant.id) == counts

    assert {:error, _} =
             Service.unpost(
               posted.bank_transaction,
               context.tenant,
               command(context, "deposit-unpost-rollback", fault_stage: :after_edge)
             )

    assert TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id).status ==
             :posted

    assert TenantRecords.get!(context.tenant.id, Deposit, posted.document_id).status == :deposited
    assert length(attempts(context.tenant.id, transaction.id)) == 1

    assert {:ok, unposted} =
             Service.unpost(
               posted.bank_transaction,
               context.tenant,
               command(context, "deposit-unpost")
             )

    assert unposted.bank_transaction.status == :pending
    assert TenantRecords.get!(context.tenant.id, Deposit, posted.document_id).status == :void

    assert TenantRecords.get!(context.tenant.id, CanonicalVersion, unposted.version_id).version_type ==
             :tombstone
  end

  test "BankTransfer posting binds exact account UUIDs without heuristic causation", context do
    transfer_account = account!(context.tenant.id, "bank-transfer-destination", "asset")
    transaction = bank_transaction!(context, amount: "-88.00")

    post_opts = command(context, "bank-transfer-post")

    assert {:ok, posted} =
             Service.categorize_and_post(
               transaction,
               %{
                 transaction_type: "transfer_out",
                 transfer_account_id: transfer_account.id
               },
               context.tenant,
               post_opts
             )

    assert %BankTransfer{} = posted.linked_document
    assert posted.linked_document.status == :draft
    assert posted.linked_document.from_account_id == context.bank_account_gl.id
    assert posted.linked_document.to_account_id == transfer_account.id

    payload = TenantRecords.get!(context.tenant.id, CanonicalVersion, posted.version_id).payload

    assert payload["from_account_id"] == context.bank_account_gl.id
    assert payload["to_account_id"] == transfer_account.id

    refute Enum.any?(
             ~w(bank_transaction_id posting_attempt_id transfer_pair_id causation_mutation_id root_mutation_id mutation_group_id),
             &Map.has_key?(payload, &1)
           )

    attempt = attempt!(context.tenant.id, transaction.id, :post)

    assert attempt.authority["state"]["account_reads"]
           |> Enum.map(& &1["account_id"])
           |> Enum.sort() == Enum.sort([context.bank_account_gl.id, transfer_account.id])

    counts = projection_counts(context.tenant.id)

    assert {:ok, transfer_retry} =
             Service.categorize_and_post(
               posted.bank_transaction,
               %{
                 transaction_type: "transfer_out",
                 transfer_account_id: transfer_account.id
               },
               context.tenant,
               post_opts
             )

    assert transfer_retry.mutation_id == posted.mutation_id
    assert projection_counts(context.tenant.id) == counts

    assert {:error, _} =
             Service.unpost(
               posted.bank_transaction,
               context.tenant,
               command(context, "bank-transfer-unpost-rollback", fault_stage: :after_edge)
             )

    assert TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id).status ==
             :posted

    assert TenantRecords.get!(context.tenant.id, BankTransfer, posted.document_id).status ==
             :draft

    assert length(attempts(context.tenant.id, transaction.id)) == 1

    assert {:ok, unposted} =
             Service.unpost(
               posted.bank_transaction,
               context.tenant,
               command(context, "bank-transfer-unpost")
             )

    assert unposted.bank_transaction.status == :pending
    assert TenantRecords.get!(context.tenant.id, BankTransfer, posted.document_id).status == :void

    assert TenantRecords.get!(context.tenant.id, CanonicalVersion, unposted.version_id).version_type ==
             :tombstone
  end

  test "PaymentService actor path requires provenance and uses the atomic Payment application",
       context do
    invoice = invoice!(context, "payment-service-actor")

    attrs = %{
      source_system: "manual",
      amount: Decimal.new("25"),
      currency: "USD",
      customer_id: context.customer.id,
      deposit_account_id: context.bank_account_gl.id,
      occurred_at: ~U[2026-07-31 12:00:00Z],
      payment_method: "ach"
    }

    assert {:error, :payment_service_actor_provenance_required} =
             PaymentService.record_payment(
               context.tenant,
               attrs,
               %{invoice.id => Decimal.new("25")},
               actor: context.actor
             )

    create_provenance = workflow_provenance(:create, "payment-service-atomic")

    assert {:ok, %Payment{} = payment} =
             PaymentService.record_payment(
               context.tenant,
               attrs,
               %{invoice.id => Decimal.new("25")},
               actor: context.actor,
               actor_provenance: create_provenance
             )

    assert {:ok, %Payment{id: payment_id}} =
             PaymentService.record_payment(
               context.tenant,
               attrs,
               %{invoice.id => Decimal.new("25")},
               actor: context.actor,
               actor_provenance: create_provenance
             )

    assert payment_id == payment.id

    applied = TenantRecords.get!(context.tenant.id, Invoice, invoice.id)
    assert Decimal.eq?(applied.amount_paid, Decimal.new("25"))
    assert Decimal.eq?(applied.balance_due, Decimal.new("75"))

    assert Enum.any?(application_edges(context.tenant.id, payment.id), fn edge ->
             edge.target_document_id == invoice.id and
               edge.metadata["application_status"] == "active"
           end)

    assert {:error, :payment_service_actor_provenance_required} =
             PaymentService.apply_allocation(
               context.tenant,
               payment.id,
               invoice.id,
               Decimal.new("20"),
               actor: context.actor
             )

    apply_provenance =
      :apply
      |> workflow_provenance("payment-service-apply")
      |> Keyword.put(:target_document_id, payment.id)

    assert :ok =
             PaymentService.apply_allocation(
               context.tenant,
               payment.id,
               invoice.id,
               Decimal.new("20"),
               actor: context.actor,
               actor_provenance: apply_provenance
             )

    application_mutations =
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant.id and mutation.document_id == ^payment.id
      )
      |> then(&TenantRecords.count(context.tenant.id, &1))

    assert :ok =
             PaymentService.apply_allocation(
               context.tenant,
               payment.id,
               invoice.id,
               Decimal.new("20"),
               actor: context.actor,
               actor_provenance: apply_provenance
             )

    assert CanonicalMutation
           |> where(
             [mutation],
             mutation.tenant_id == ^context.tenant.id and mutation.document_id == ^payment.id
           )
           |> then(&TenantRecords.count(context.tenant.id, &1)) == application_mutations

    reapplied = TenantRecords.get!(context.tenant.id, Invoice, invoice.id)
    assert Decimal.eq?(reapplied.amount_paid, Decimal.new("20"))
    assert Decimal.eq?(reapplied.balance_due, Decimal.new("80"))
  end

  test "context-free PaymentService fallback fails before state when test compatibility is disabled",
       context do
    payment_count = TenantRecords.count(context.tenant.id, Payment)
    mutation_count = TenantRecords.count(context.tenant.id, CanonicalMutation)
    edge_count = TenantRecords.count(context.tenant.id, DocumentEdge)

    attrs = %{
      amount: Decimal.new("25"),
      currency: "USD",
      customer_id: context.customer.id,
      deposit_account_id: context.bank_account_gl.id,
      occurred_at: ~U[2026-07-31 12:00:00Z],
      payment_method: "ach"
    }

    assert {:error, :payment_service_actor_provenance_required} =
             PaymentService.record_payment(
               context.tenant,
               attrs,
               %{},
               allow_legacy_test_fixture?: false
             )

    assert {:error, :payment_service_actor_provenance_required} =
             PaymentService.apply_allocation(
               context.tenant,
               Ecto.UUID.generate(),
               Ecto.UUID.generate(),
               Decimal.new("25"),
               allow_legacy_test_fixture?: false
             )

    assert TenantRecords.count(context.tenant.id, Payment) == payment_count
    assert TenantRecords.count(context.tenant.id, CanonicalMutation) == mutation_count
    assert TenantRecords.count(context.tenant.id, DocumentEdge) == edge_count
  end

  test "authenticated bank and PaymentService commands never create a default connection",
       context do
    Repo.with_tenant(context.tenant.id, fn ->
      assert {1, _} =
               TenantConnection
               |> where([connection], connection.tenant_id == ^context.tenant.id)
               |> Repo.delete_all()
    end)

    transaction = bank_transaction!(context)

    assert {:error, :api_connection_required} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "missing-api-connection")
             )

    assert {:error, :api_connection_required} =
             PaymentService.record_payment(
               context.tenant,
               %{
                 amount: Decimal.new("25"),
                 currency: "USD",
                 customer_id: context.customer.id,
                 deposit_account_id: context.bank_account_gl.id,
                 occurred_at: ~U[2026-07-31 12:00:00Z],
                 payment_method: "ach"
               },
               %{},
               actor: context.actor,
               actor_provenance: workflow_provenance(:create, "missing-api-connection")
             )

    assert TenantConnection
           |> Ash.read!(tenant: context.tenant.id, authorize?: false)
           |> Enum.empty?()

    assert attempts(context.tenant.id, transaction.id) == []
  end

  test "a feed statement accepts only its period and can undo only its own selections", ctx do
    opts = [tenant: ctx.tenant.id, actor: ctx.actor]
    july = feed_statement!(ctx, ~D[2026-07-01], ~D[2026-07-31])
    june = feed_statement!(ctx, ~D[2026-06-01], ~D[2026-06-30])
    transaction = legacy_posted_bank_transaction!(ctx)

    assert {:error, :bank_transaction_successor_reconciliation_invalid} =
             SuccessorService.reconcile(
               transaction,
               ctx.tenant,
               command(ctx, "wrong-period", reconciliation: june)
             )

    assert [] == successor_attempts(ctx.tenant.id, transaction.id)
    assert [] == Banking.get_bank_reconciliation!(june.id, opts).reconciled_transaction_ids

    assert {:ok, reconciled} =
             SuccessorService.reconcile(
               transaction,
               ctx.tenant,
               command(ctx, "on-period-end", reconciliation: july)
             )

    assert {:error, :bank_transaction_successor_reconciliation_invalid} =
             SuccessorService.unreconcile(
               reconciled,
               ctx.tenant,
               command(ctx, "wrong-statement", reconciliation: june)
             )

    assert TenantRecords.get!(ctx.tenant.id, BankTransaction, transaction.id).status ==
             :reconciled

    assert [transaction.id] ==
             Banking.get_bank_reconciliation!(july.id, opts).reconciled_transaction_ids

    # An existing selection stored before period validation remains undoable.
    legacy = legacy_posted_bank_transaction!(ctx)
    {:ok, legacy} = SuccessorService.reconcile(legacy, ctx.tenant, command(ctx, "legacy-cleared"))
    june = Banking.add_reconciled_transaction!(june, legacy.id, opts)

    assert {:ok, %{status: :posted}} =
             SuccessorService.unreconcile(
               legacy,
               ctx.tenant,
               command(ctx, "legacy-undo", reconciliation: june)
             )

    assert [] == Banking.get_bank_reconciliation!(june.id, opts).reconciled_transaction_ids
  end

  test "feed completion refreshes changed books and retains the selected transactions", ctx do
    prior = legacy_posted_bank_transaction!(ctx, amount: "-10")
    pending = bank_transaction!(ctx, amount: "-25")

    assert {:ok, statement} =
             CurrencyReconciliation.start_statement(
               ctx.bank_account.id,
               ctx.tenant,
               ~D[2026-07-01],
               ~D[2026-07-31],
               Decimal.new(-10),
               ctx.actor
             )

    assert {:ok, _} =
             SuccessorService.reconcile(
               prior,
               ctx.tenant,
               command(ctx, "select-prior", reconciliation: statement)
             )

    complete = fn draft ->
      CurrencyReconciliation.complete_statement(draft, ctx.bank_account.id, ctx.actor)
    end

    assert {:ok, {:review, reviewed}} = complete.(statement)
    assert reviewed.status == "in_progress"
    assert reviewed.reconciled_transaction_ids == [prior.id]

    assert {:ok, posted} =
             Service.categorize_and_post(
               pending,
               expense_categorization(ctx),
               ctx.tenant,
               command(ctx, "later-post")
             )

    assert {:ok, {:review, changed}} = complete.(reviewed)
    assert changed.status == "in_progress"
    assert Decimal.equal?(changed.ending_book_balance, -35)
    assert Decimal.equal?(changed.difference, 25)
    assert changed.reconciled_transaction_ids == [prior.id]

    assert {:ok, _} =
             Service.unpost(posted.bank_transaction, ctx.tenant, command(ctx, "correct-post"))

    assert {:ok, {:review, corrected}} = complete.(changed)
    assert Decimal.equal?(corrected.difference, 0)
    assert {:ok, {:completed, final}} = complete.(corrected)
    assert final.status == "completed"
    assert Decimal.equal?(final.functional_ending_book_balance, -10)
    assert final.reconciled_transaction_ids == [prior.id]
    assert {:error, _} = complete.(corrected)
  end

  defp feed_statement!(ctx, start_date, end_date) do
    Banking.create_bank_reconciliation!(
      %{
        tenant_id: ctx.tenant.id,
        bank_account_id: ctx.bank_account.id,
        statement_start_date: start_date,
        statement_end_date: end_date,
        statement_ending_balance: 0,
        statement_currency: "USD",
        functional_currency: "USD",
        fx_rate: 1,
        functional_statement_ending_balance: 0,
        functional_ending_book_balance: 0
      },
      tenant: ctx.tenant.id,
      actor: ctx.actor
    )
  end

  test "legacy posted row records one unattributed baseline and chains authenticated successors",
       context do
    transaction = legacy_posted_bank_transaction!(context)
    baseline_head = BankTransactionMutationCompanion.bank_head(transaction)
    reconcile_opts = command(context, "legacy-first-reconcile")

    assert {:ok, reconciled} =
             SuccessorService.reconcile(transaction, context.tenant, reconcile_opts)

    assert reconciled.status == :reconciled

    baseline = legacy_baseline!(context.tenant.id, transaction.id)
    first = successor_attempt!(context.tenant.id, reconciled)

    first_group =
      TenantRecords.get!(context.tenant.id, LedgerMutationGroup, first.mutation_group_id)

    assert baseline.classification == :legacy_unattributed
    assert baseline.bank_head == baseline_head
    assert is_binary(baseline.authority_digest)
    assert baseline.linked_target == nil

    baseline_fields = Map.from_struct(baseline)

    refute Map.has_key?(baseline_fields, :actor_id)
    refute Map.has_key?(baseline_fields, :mutation_group_id)
    refute Map.has_key?(baseline_fields, :root_mutation_id)
    refute Map.has_key?(baseline_fields, :causation_mutation_id)

    assert first.legacy_baseline_id == baseline.id
    assert is_nil(first.posting_attempt_id)
    assert is_nil(first.predecessor_attempt_id)
    assert first.prior_bank_head == baseline.bank_head
    assert first_group.actor_id == context.user.id
    assert first_group.status == :committed
    assert get_in(first.authority, ["state", "root_mutation_id"]) == nil
    assert get_in(first.authority, ["state", "causation_mutation_id"]) == nil

    assert {:ok, retry} =
             SuccessorService.reconcile(reconciled, context.tenant, reconcile_opts)

    assert retry.id == reconciled.id
    assert retry.metadata["bank_successor_attempt_id"] == first.id
    assert successor_attempts(context.tenant.id, transaction.id) == [first]
    assert legacy_baselines(context.tenant.id, transaction.id) == [baseline]

    assert {:ok, posted} =
             SuccessorService.unreconcile(
               reconciled,
               context.tenant,
               command(context, "legacy-second-unreconcile")
             )

    second = successor_attempt!(context.tenant.id, posted)
    assert posted.status == :posted
    assert second.predecessor_attempt_id == first.id
    assert second.legacy_baseline_id == baseline.id
    assert second.prior_bank_head == first.result_bank_head
    assert second.linked_target == first.linked_target
    assert length(successor_attempts(context.tenant.id, transaction.id)) == 2
    assert legacy_baseline!(context.tenant.id, transaction.id) == baseline

    other_tenant = TenantsFixtures.tenant_fixture()

    assert with_rls_role(fn ->
             Repo.with_tenant(other_tenant.id, fn ->
               {
                 Repo.get(BankTransactionLegacyBaseline, baseline.id),
                 Repo.get(BankTransactionSuccessorAttempt, second.id)
               }
             end)
           end) == {nil, nil}
  end

  test "legacy baseline and successor attempts are immutable and reject cross-tenant dependencies",
       context do
    transaction = legacy_posted_bank_transaction!(context)

    assert {:ok, amended} =
             SuccessorService.amend(
               transaction,
               %{category: "authenticated correction"},
               context.tenant,
               command(context, "legacy-immutable")
             )

    baseline = legacy_baseline!(context.tenant.id, transaction.id)
    successor = successor_attempt!(context.tenant.id, amended)

    for {table, id} <- [
          {"bank_transaction_legacy_baselines", baseline.id},
          {"bank_transaction_successor_attempts", successor.id}
        ] do
      error =
        assert_raise Postgrex.Error, fn ->
          Repo.transaction(
            fn ->
              Repo.put_tenant(context.tenant.id)

              Repo.query!(
                "UPDATE #{table} SET authority_digest = $1 WHERE id = $2",
                [String.duplicate("f", 64), Ecto.UUID.dump!(id)]
              )
            end,
            mode: :savepoint
          )
        end

      assert error.postgres.code == :raise_exception
      assert error.postgres.message =~ "immutable"
    end

    other_tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    other_account = account_by_slot!(other_tenant.id, "expense")

    assert {:error, :bank_transaction_successor_cross_tenant_dependency} =
             SuccessorService.amend(
               amended,
               %{expense_account_id: other_account.id},
               context.tenant,
               command(context, "legacy-cross-tenant")
             )

    assert successor_attempts(context.tenant.id, transaction.id) == [successor]
  end

  test "concurrent first legacy commands admit one authenticated winner", context do
    transaction = legacy_posted_bank_transaction!(context)

    tasks =
      for suffix <- ["a", "b"] do
        Task.async(fn ->
          SuccessorService.amend(
            transaction,
            %{category: "winner-#{suffix}"},
            context.tenant,
            command(context, "legacy-concurrent-#{suffix}")
          )
        end)
      end

    results = Task.await_many(tasks, 15_000)

    assert Enum.count(results, &match?({:ok, %BankTransaction{}}, &1)) == 1

    assert Enum.count(results, fn
             {:error, reason}
             when reason in [
                    :bank_transaction_successor_stale_head,
                    :bank_transaction_legacy_baseline_changed
                  ] ->
               true

             _other ->
               false
           end) == 1

    assert length(legacy_baselines(context.tenant.id, transaction.id)) == 1
    assert length(successor_attempts(context.tenant.id, transaction.id)) == 1
  end

  test "legacy successor rollback removes baseline, bank, group, reconciliation, and attempt state",
       context do
    for stage <- [
          :before_bank_transaction,
          :after_bank_transaction,
          :after_reconciliation,
          :after_attempt
        ] do
      transaction =
        legacy_posted_bank_transaction!(context,
          source_id: "legacy-rollback-#{stage}-#{Ecto.UUID.generate()}"
        )

      before_groups = tenant_count(LedgerMutationGroup, context.tenant.id)

      assert {:error, {:bank_transaction_successor_fault, ^stage}} =
               SuccessorService.reconcile(
                 transaction,
                 context.tenant,
                 command(context, "legacy-rollback-#{stage}", fault_stage: stage)
               )

      current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)
      assert current.status == :posted
      assert current.metadata == transaction.metadata
      assert legacy_baselines(context.tenant.id, transaction.id) == []
      assert successor_attempts(context.tenant.id, transaction.id) == []
      assert tenant_count(LedgerMutationGroup, context.tenant.id) == before_groups
    end
  end

  test "unpost authenticates and follows the latest companion-posted successor", context do
    transaction = bank_transaction!(context)

    assert {:ok, posted} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "successor-unpost-post")
             )

    posting_attempt = attempt!(context.tenant.id, transaction.id, :post)

    assert {:ok, reconciled} =
             SuccessorService.reconcile(
               posted.bank_transaction,
               context.tenant,
               command(context, "successor-unpost-reconcile")
             )

    successor = successor_attempt!(context.tenant.id, reconciled)
    assert successor.posting_attempt_id == posting_attempt.id
    assert is_nil(successor.legacy_baseline_id)
    assert successor.linked_target["document_edge_id"] == posting_attempt.document_edge_id
    assert successor.linked_target["root_mutation_id"] == posting_attempt.root_mutation_id

    assert {:ok, unposted} =
             Service.unpost(
               reconciled,
               context.tenant,
               command(context, "successor-unpost-command")
             )

    reversal = attempt!(context.tenant.id, transaction.id, :unpost)
    successor_authority = get_in(reversal.authority, ["state", "successor_authority"])

    assert unposted.bank_transaction.status == :pending
    assert successor_authority["id"] == successor.id
    assert successor_authority["authority_digest"] == successor.authority_digest
    assert successor_authority["result_bank_head"] == successor.result_bank_head
    assert reversal.reverses_attempt_id == posting_attempt.id

    assert TenantRecords.get!(context.tenant.id, DocumentEdge, posting_attempt.document_edge_id).metadata[
             "application_status"
           ] == "withdrawn"
  end

  test "companion-posted successors preserve exact target-driving account authority", context do
    transaction = bank_transaction!(context)

    assert {:ok, posted} =
             Service.categorize_and_post(
               transaction,
               expense_categorization(context),
               context.tenant,
               command(context, "successor-linked-delta-post")
             )

    other_account = account!(context.tenant.id, "successor-other-expense")

    assert {:error, :bank_transaction_successor_linkage_delta_forbidden} =
             SuccessorService.amend(
               posted.bank_transaction,
               %{expense_account_id: other_account.id},
               context.tenant,
               command(context, "successor-linked-delta-amend")
             )

    current = TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)
    assert current.expense_account_id == context.expense_account.id
    assert current.canonical_document_version_id == posted.version_id
    assert successor_attempts(context.tenant.id, transaction.id) == []
  end

  defp assert_post_progress(total) do
    worker = self()

    for expected <- 1..total do
      assert_received {:bank_transaction_posting, ^worker, current, ^total}
      assert current == expected
    end

    refute_received {:bank_transaction_posting, _, _, _}
  end

  defp command(context, suffix, extra \\ []) do
    Keyword.merge(
      [
        actor: context.actor,
        correlation_id: "bank-correlation-#{suffix}",
        executor_id: "bank-transaction-mutation-service-test",
        idempotency_key: "bank-command-#{suffix}",
        idempotency_scope: "bank-transaction-test",
        surface: :ui
      ],
      extra
    )
  end

  defp legacy_posted_bank_transaction!(context, opts \\ []) do
    transaction = bank_transaction!(context, opts)

    Repo.with_tenant(context.tenant.id, fn ->
      transaction |> Ecto.Changeset.change(status: :posted) |> Repo.update!()
    end)
  end

  defp legacy_baseline!(tenant_id, transaction_id) do
    BankTransactionLegacyBaseline
    |> where(
      [baseline],
      baseline.tenant_id == ^tenant_id and baseline.bank_transaction_id == ^transaction_id
    )
    |> then(&TenantRecords.one!(tenant_id, &1))
  end

  defp legacy_baselines(tenant_id, transaction_id) do
    BankTransactionLegacyBaseline
    |> where(
      [baseline],
      baseline.tenant_id == ^tenant_id and baseline.bank_transaction_id == ^transaction_id
    )
    |> then(&TenantRecords.all(tenant_id, &1))
  end

  defp successor_attempt!(tenant_id, transaction) do
    id = transaction.metadata["bank_successor_attempt_id"]

    BankTransactionSuccessorAttempt
    |> where([attempt], attempt.tenant_id == ^tenant_id and attempt.id == ^id)
    |> then(&TenantRecords.one!(tenant_id, &1))
  end

  defp successor_attempts(tenant_id, transaction_id) do
    BankTransactionSuccessorAttempt
    |> where(
      [attempt],
      attempt.tenant_id == ^tenant_id and attempt.bank_transaction_id == ^transaction_id
    )
    |> order_by([attempt], asc: attempt.accepted_at, asc: attempt.id)
    |> then(&TenantRecords.all(tenant_id, &1))
  end

  defp expense_categorization(context) do
    %{transaction_type: "expense", expense_account_id: context.expense_account.id}
  end

  defp bank_transaction!(context, opts \\ []) do
    transaction =
      Ash.create!(
        BankTransaction,
        %{
          tenant_id: context.tenant.id,
          bank_account_id: context.bank_account.id,
          source_system: "test",
          source_id: Keyword.get(opts, :source_id, "bank-transaction-#{Ecto.UUID.generate()}"),
          amount: Decimal.new(Keyword.get(opts, :amount, "-42.50")),
          currency: "USD",
          posted_at: ~U[2026-07-31 12:00:00Z],
          reference_number: opts[:reference_number],
          description: "Explicit selected expense",
          merchant_name: "Mutation Contract Merchant",
          transaction_type: "other",
          status: Keyword.get(opts, :status, :pending)
        },
        tenant: context.tenant.id,
        authorize?: false
      )

    case Keyword.get(opts, :canonical_document_version_id) do
      nil ->
        transaction

      version_id ->
        Repo.with_tenant(context.tenant.id, fn ->
          assert {1, _} =
                   BankTransaction
                   |> where([stored], stored.id == ^transaction.id)
                   |> Repo.update_all(set: [canonical_document_version_id: version_id])
        end)

        TenantRecords.get!(context.tenant.id, BankTransaction, transaction.id)
    end
  end

  defp apply_deposit(context, deposit, invoice) do
    InvoiceMatcher.link_to_invoice(
      deposit,
      context.tenant,
      %{invoice.id => deposit.amount},
      command(context, "match-#{deposit.id}")
    )
  end

  defp record_receipt(context, invoice, reference, provenance) do
    payload = %{
      "amount" => "100.00",
      "currency" => "USD",
      "status" => "completed",
      "occurred_at" => "2026-07-31T00:00:00Z",
      "customer_id" => context.customer.id,
      "deposit_to_account_id" => context.bank_account_gl.id,
      "reference_number" => reference,
      "invoice_id" => invoice.id,
      "allocations" => [%{"invoice_id" => invoice.id, "amount" => "100.00"}]
    }

    PaymentWorkflow.process(context.tenant, payload,
      actor: context.actor,
      actor_provenance: provenance
    )
  end

  defp account_by_slot!(tenant_id, slot) do
    Account
    |> Ash.Query.for_read(:read, %{}, tenant: tenant_id)
    |> Ash.Query.filter(slot == ^slot)
    |> Ash.read_one!(tenant: tenant_id, authorize?: false)
  end

  defp categorize!(transaction, context) do
    {:ok, categorized} =
      Banking.categorize_bank_transaction(
        transaction,
        expense_categorization(context),
        tenant: context.tenant.id,
        actor: context.actor
      )

    categorized
  end

  defp account!(tenant_id, suffix, type \\ "expense") do
    Ash.create!(
      Account,
      %{
        tenant_id: tenant_id,
        source_system: "manual",
        source_id: "#{suffix}-#{Ecto.UUID.generate()}",
        name: suffix,
        type: type,
        active: true
      },
      tenant: tenant_id,
      authorize?: false
    )
  end

  defp customer!(tenant) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "bank-customer-#{Ecto.UUID.generate()}",
            "name" => "Bank Application Customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    customer
  end

  defp vendor!(tenant) do
    Ledger.create_canonical_vendor!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "bank-vendor-#{Ecto.UUID.generate()}",
        name: "Bank Application Vendor",
        currency: "USD"
      },
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp invoice!(context, suffix) do
    invoice =
      Invoice
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: context.tenant.id,
        source_system: "test",
        source_id: "#{suffix}-#{Ecto.UUID.generate()}",
        document_type: "finance.invoice",
        document_number: suffix,
        customer_id: context.customer.id,
        approval_status: :approved,
        payment_status: :unpaid,
        currency: "USD",
        total_amount: Decimal.new("100"),
        balance_due: Decimal.new("100"),
        amount_paid: Decimal.new("0"),
        document_date: ~D[2026-07-31],
        effective_date: ~D[2026-07-31],
        recorded_at: ~U[2026-07-31 12:00:00Z]
      })
      |> Ash.create!(tenant: context.tenant.id, authorize?: false)

    {:ok, _version} =
      Versioning.create_version(invoice, "finance.invoice", context.tenant.id,
        payload_map: %{
          "source_id" => invoice.source_id,
          "source_system" => invoice.source_system,
          "connection_id" => invoice.connection_id,
          "document_number" => invoice.document_number,
          "customer_id" => invoice.customer_id,
          "approval_status" => "approved",
          "payment_status" => "unpaid",
          "status" => "approved",
          "currency" => "USD",
          "total_amount" => "100",
          "balance_due" => "100",
          "amount_paid" => "0",
          "document_date" => "2026-07-31",
          "effective_date" => "2026-07-31",
          "issued_at" => "2026-07-31T12:00:00Z",
          "lines" => [
            %{
              "line_key" => "#{suffix}-line",
              "line_ref" => "#{suffix}-line",
              "amount" => "100",
              "description" => "Bank application invoice"
            }
          ]
        }
      )

    invoice
  end

  defp vendor_bill!(context, suffix) do
    source_id = "#{suffix}-#{Ecto.UUID.generate()}"

    payload = %{
      "bill_id" => source_id,
      "source_id" => source_id,
      "source_system" => "api",
      "document_number" => suffix,
      "status" => "approved",
      "approval_status" => "approved",
      "payment_status" => "unpaid",
      "currency" => "USD",
      "total_amount" => "100",
      "amount_paid" => "0",
      "amount_remaining" => "100",
      "document_date" => "2026-07-31",
      "effective_date" => "2026-07-31",
      "bill_date" => "2026-07-31",
      "due_date" => "2026-08-31",
      "vendor_id" => context.vendor.id,
      "billing_address" => %{},
      "shipping_address" => %{},
      "dimensions" => %{},
      "metadata" => %{},
      "lines" => [
        %{
          "line_key" => "#{suffix}-line",
          "line_ref" => "#{suffix}-line",
          "line_type" => "product",
          "description" => "Bank application payable",
          "amount" => "100",
          "quantity" => "1",
          "unit_amount" => "100",
          "account_id" => context.expense_account.id,
          "account_code" => nil,
          "tax_amount" => "0",
          "taxable_amount" => "100",
          "tax_rate" => "0",
          "discount_amount" => "0",
          "dimensions" => %{},
          "metadata" => %{}
        }
      ]
    }

    assert {:ok, result} =
             VendorBillWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance: workflow_provenance(:create, "vendor-bill-#{suffix}"),
               quarantine?: false
             )

    TenantRecords.get!(context.tenant.id, VendorBill, result.document_id)
  end

  defp expense!(context, suffix, opts \\ []) do
    source_id = "#{suffix}-#{Ecto.UUID.generate()}"

    payload = %{
      "expense_id" => source_id,
      "source_id" => source_id,
      "source_system" => "api",
      "amount" => "42.50",
      "currency" => "USD",
      "expense_date" => "2026-07-31",
      "description" => "Explicit expense match",
      "approval_status" => "approved",
      "expense_account_id" => context.expense_account.id,
      "payment_account_id" => Keyword.get(opts, :payment_account_id, context.bank_account_gl.id),
      "metadata" => %{}
    }

    assert {:ok, result} =
             ExpenseWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance: workflow_provenance(:create, "expense-#{suffix}"),
               quarantine?: false
             )

    TenantRecords.get!(context.tenant.id, Expense, result.document_id)
  end

  defp workflow_provenance(action, suffix) do
    [
      surface: :api,
      action: action,
      idempotency_key: "#{suffix}-#{Ecto.UUID.generate()}",
      correlation_id: "#{suffix}-correlation",
      executor_id: "bank-transaction-mutation-service-test"
    ]
  end

  defp application_edges(tenant_id, document_id) do
    DocumentEdge
    |> where(
      [edge],
      edge.tenant_id == ^tenant_id and edge.source_document_id == ^document_id and
        edge.edge_type == :settles
    )
    |> then(&TenantRecords.all(tenant_id, &1))
  end

  defp attempt!(tenant_id, transaction_id, action) do
    BankTransactionMutationAttempt
    |> where(
      [attempt],
      attempt.tenant_id == ^tenant_id and attempt.bank_transaction_id == ^transaction_id and
        attempt.action == ^action
    )
    |> then(&TenantRecords.one!(tenant_id, &1))
  end

  defp attempts(tenant_id, transaction_id) do
    BankTransactionMutationAttempt
    |> where(
      [attempt],
      attempt.tenant_id == ^tenant_id and attempt.bank_transaction_id == ^transaction_id
    )
    |> then(&TenantRecords.all(tenant_id, &1))
  end

  defp bank_edges(tenant_id, transaction_id) do
    DocumentEdge
    |> where(
      [edge],
      edge.tenant_id == ^tenant_id and edge.source_document_id == ^transaction_id and
        edge.source_document_type == "bank_transaction"
    )
    |> then(&TenantRecords.all(tenant_id, &1))
  end

  defp projection_counts(tenant_id) do
    %{
      attempts: tenant_count(BankTransactionMutationAttempt, tenant_id),
      edges: tenant_count(DocumentEdge, tenant_id),
      mutations: tenant_count(CanonicalMutation, tenant_id),
      versions: tenant_count(CanonicalVersion, tenant_id)
    }
  end

  defp tenant_count(resource, tenant_id) do
    resource
    |> where([record], record.tenant_id == ^tenant_id)
    |> then(&TenantRecords.count(tenant_id, &1))
  end
end

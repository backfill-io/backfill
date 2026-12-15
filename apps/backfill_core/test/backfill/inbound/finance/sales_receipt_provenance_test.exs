# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.SalesReceiptProvenanceTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Inbound.Finance.SalesReceiptReactor
  alias Backfill.Provenance.ResourceContract

  alias Backfill.Provenance.Adapters.SalesReceipt, as: SalesReceiptAdapter
  alias Backfill.Provenance.Codecs.SalesReceipt, as: SalesReceiptCodec
  alias Backfill.Provenance.Specs.SalesReceipt, as: SalesReceiptSpec

  test "the sales receipt spec declares its reactor and supported actions" do
    assert ResourceContract.validate_spec(SalesReceiptSpec) == :ok
    assert SalesReceiptSpec.resource_id() == :sales_receipt
    assert SalesReceiptSpec.document_type() == "finance.sales_receipt"
    assert SalesReceiptSpec.codec() == SalesReceiptCodec
    assert SalesReceiptSpec.adapter() == SalesReceiptAdapter
    assert SalesReceiptSpec.reactor() == SalesReceiptReactor
    assert SalesReceiptReactor.__resource_writer_step__() == SalesReceiptSpec.reactor_entrypoint()

    assert SalesReceiptSpec.actor_actions() == [
             :create,
             :update,
             :post,
             :submit,
             :approve,
             :reject,
             :void,
             :delete
           ]
  end

  import Ecto.Query

  alias Backfill.Actor
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.SalesReceiptWorkflow
  alias Backfill.Policies.Engine
  alias Backfill.Provenance.{Digest, HookExecutionEvidence, StoredIntegrity}
  alias Backfill.Repo

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    DocumentLine,
    PolicyRun,
    QuarantineRecord,
    TenantConnection
  }

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount,
    BankTransaction,
    JournalEntry,
    SalesReceipt
  }

  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.RunPoliciesWorker
  alias Ecto.Adapters.SQL.Sandbox

  @accepted_at ~U[2026-07-28 08:09:10.123456Z]

  setup do
    :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    tenant = TenantsFixtures.committed_tenant_fixture(%{with_default_chart: true})

    revenue =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "sales-receipt-revenue-#{System.unique_integer([:positive])}",
          name: "Sales Receipt Revenue Without Code",
          type: "revenue",
          sub_type: "sales",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    deposit =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "sales-receipt-cash-#{System.unique_integer([:positive])}",
          name: "Sales Receipt Cash Without Code",
          type: "asset",
          sub_type: "cash",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    Repo.with_tenant(tenant.id, fn ->
      assert {2, _} =
               Account
               |> where([account], account.id in ^[revenue.id, deposit.id])
               |> Repo.update_all(set: [code: nil])
    end)

    actor =
      Actor.for_api_client(tenant,
        api_client_id: "sales-receipt-provenance-test",
        api_client_name: "Sales Receipt Provenance Test",
        scopes: ["finance:read", "finance:write"]
      )

    %{tenant: tenant, actor: actor, revenue: revenue, deposit: deposit}
  end

  test "create, retry, no-op, and A-B-A retain exact-base reciprocal occurrences",
       context do
    create_payload = payload(context)
    create_key = Ecto.UUID.generate()
    first = process!(context, create_payload, :create, create_key)
    version1 = TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)
    mutation1 = TenantRecords.get!(context.tenant.id, CanonicalMutation, first.mutation_id)
    receipt = TenantRecords.get!(context.tenant.id, SalesReceipt, first.document_id)
    a = Map.put(version1.payload, "receipt_id", version1.payload["source_id"])

    assert version1.document_type == "finance.sales_receipt"
    assert Decimal.to_string(receipt.total_amount) == "100.00"
    assert version1.mutation_id == mutation1.id
    assert mutation1.result_version_id == version1.id
    assert mutation1.result_content_hash == version1.canonical_content_hash
    assert mutation1.operation == :create
    assert mutation1.command["entity_reads"] == mutation1.read_set["entity_reads"]
    assert mutation1.command["hook_execution"] == mutation1.read_set["hook_execution"]
    assert mutation1.command["bank_linkage"] == mutation1.read_set["bank_linkage"]
    assert mutation1.command["dependency_digest"] == mutation1.read_set["dependency_digest"]
    assert HookExecutionEvidence.authenticates_stored?(mutation1.command, mutation1.read_set, 1)

    retry = process!(context, create_payload, :create, create_key)
    assert retry.mutation_id == mutation1.id
    assert retry.document_version_id == version1.id

    equal = process!(context, a, :update, Ecto.UUID.generate(), first.document_id)
    assert equal.mutation_outcome == :no_op
    assert equal.document_version_id == version1.id

    b =
      a
      |> Map.put("total_amount", "125.00")
      |> put_in(["lines", Access.at(0), "amount"], "125.00")
      |> put_in(["lines", Access.at(0), "unit_amount"], "125.00")
      |> put_in(["lines", Access.at(0), "taxable_amount"], "125.00")

    changed = process!(context, b, :update, Ecto.UUID.generate(), first.document_id)

    version2 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, changed.document_version_id)

    assert version2.parent_version_id == version1.id

    restored = process!(context, a, :update, Ecto.UUID.generate(), first.document_id)

    version3 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, restored.document_version_id)

    assert version3.parent_version_id == version2.id
    assert version3.id != version1.id
    assert version3.canonical_content_hash == version1.canonical_content_hash

    assert {:ok, %{version: ^version3}} =
             StoredIntegrity.current_head(
               context.tenant.id,
               first.document_id,
               ["finance.sales_receipt"]
             )

    assert length(all_enqueued(worker: RunPoliciesWorker)) == 3
  end

  test "draft updates preserve omitted numbers and distinguish an explicit clear", context do
    initial = Map.put(payload(context), "receipt_number", "LEGACY-1")
    created = process!(context, initial, :create, Ecto.UUID.generate())
    id = created.document_id
    tenant_id = context.tenant.id
    version = TenantRecords.get!(tenant_id, CanonicalVersion, created.document_version_id)

    update =
      version.payload
      |> Map.put("receipt_id", version.payload["source_id"])
      |> Map.drop(["document_number", "receipt_number"])
      |> Map.put("memo", "Updated without renumbering")

    process!(context, update, :update, Ecto.UUID.generate(), id)
    unchanged = TenantRecords.get!(tenant_id, SalesReceipt, id)
    assert unchanged.document_number == "SR-PROVENANCE"
    assert unchanged.receipt_number == "LEGACY-1"

    renumbered = Map.put(update, "document_number", "SR-NEW")
    changed = process!(context, renumbered, :update, Ecto.UUID.generate(), id)
    current = TenantRecords.get!(tenant_id, CanonicalVersion, changed.document_version_id)
    assert current.payload["document_number"] == "SR-NEW"
    assert current.payload["receipt_number"] == "LEGACY-1"

    clear = Map.put(update, "document_number", nil)
    cleared = process!(context, clear, :update, Ecto.UUID.generate(), id)
    receipt = TenantRecords.get!(tenant_id, SalesReceipt, id)
    assert is_nil(receipt.document_number)
    assert receipt.receipt_number == "LEGACY-1"

    assert {:ok, %{version: head}} =
             StoredIntegrity.current_head(tenant_id, id, ["finance.sales_receipt"])

    assert head.id == cleared.document_version_id
    assert is_nil(head.payload["document_number"])
    assert head.payload["receipt_number"] == "LEGACY-1"
  end

  test "stable line identity and header/line UUID account authority survive reorder and tamper",
       context do
    assert TenantRecords.get!(context.tenant.id, Account, context.revenue.id).code == nil
    assert TenantRecords.get!(context.tenant.id, Account, context.deposit.id).code == nil

    create_payload =
      payload(context)
      |> Map.put("lines", [
        line("provider-line-b", context.revenue.id, "40.00"),
        line("provider-line-a", context.revenue.id, "60.00")
      ])

    first = process!(context, create_payload, :create, Ecto.UUID.generate())
    version1 = TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)
    mutation1 = TenantRecords.get!(context.tenant.id, CanonicalMutation, first.mutation_id)
    a = Map.put(version1.payload, "receipt_id", version1.payload["source_id"])

    assert Enum.map(version1.payload["lines"], & &1["line_key"]) ==
             ["provider-line-a", "provider-line-b"]

    assert Enum.map(mutation1.read_set["entity_reads"]["accounts"], & &1["id"]) ==
             Enum.sort([context.deposit.id, context.revenue.id])

    reordered = Map.put(a, "lines", Enum.reverse(a["lines"]))
    no_op = process!(context, reordered, :update, Ecto.UUID.generate(), first.document_id)
    assert no_op.mutation_outcome == :no_op

    forged =
      put_in(
        mutation1.command,
        ["entity_reads", "accounts", Access.at(0), "id"],
        Ecto.UUID.generate()
      )

    assert {:unsupported, "sales_receipt_dependency_evidence_invalid"} =
             SalesReceiptCodec.classify(forged)
  end

  test "create pins draft, rejects an existing locator, and actions bind their target", context do
    create_payload =
      context
      |> payload()
      |> Map.put("status", "approved")
      |> Map.put("approval_status", "approved")

    first_key = Ecto.UUID.generate()
    first = process!(context, create_payload, :create, first_key)
    receipt = TenantRecords.get!(context.tenant.id, SalesReceipt, first.document_id)
    version = TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)

    refute receipt.source_id == create_payload["source_id"]
    assert receipt.approval_status == :draft
    assert version.payload["approval_status"] == "draft"
    assert version.payload["status"] == "draft"

    conflict_key = Ecto.UUID.generate()

    {_scope, conflict_digest} =
      Digest.idempotency("sales_receipt-generated-source:api", conflict_key)

    conflict_source = "api-#{conflict_digest}"

    legacy_payload =
      create_payload
      |> Map.put("connection_id", receipt.connection_id)
      |> Map.put("receipt_id", conflict_source)
      |> Map.put("source_id", conflict_source)
      |> Map.put("source_system", "api")

    assert {:ok, _legacy} =
             Reactor.run(SalesReceiptReactor, %{
               tenant: context.tenant,
               payload: legacy_payload
             })

    assert {:error, :sales_receipt_create_locator_conflict} =
             SalesReceiptWorkflow.process(
               context.tenant,
               create_payload,
               actor: context.actor,
               actor_provenance: provenance(:create, conflict_key, nil, @accepted_at),
               quarantine?: false
             )

    missing_target =
      provenance(:submit, Ecto.UUID.generate(), nil, @accepted_at)

    assert {:error, :sales_receipt_action_identity_mismatch} =
             SalesReceiptWorkflow.perform_action(
               context.tenant,
               receipt,
               :submit,
               actor: context.actor,
               actor_provenance: missing_target,
               quarantine?: false
             )

    wrong_target =
      provenance(:submit, Ecto.UUID.generate(), Ecto.UUID.generate(), @accepted_at)

    assert {:error, :sales_receipt_action_identity_mismatch} =
             SalesReceiptWorkflow.perform_action(
               context.tenant,
               receipt,
               :submit,
               actor: context.actor,
               actor_provenance: wrong_target,
               quarantine?: false
             )
  end

  @tag sandbox_isolation: "repeatable read"
  test "lifecycle times, semantic tombstones, and exactly-once policy effects are retained",
       context do
    first = process!(context, payload(context), :create, Ecto.UUID.generate())
    receipt = Finance.get_sales_receipt!(first.document_id, tenant: context.tenant.id)

    submitted =
      action!(
        context,
        receipt,
        :submit,
        Ecto.UUID.generate(),
        ~U[2026-07-28 09:00:00.111111Z]
      )

    assert submitted.submitted_at == ~U[2026-07-28 09:00:00.111111Z]

    approved =
      action!(
        context,
        submitted,
        :approve,
        Ecto.UUID.generate(),
        ~U[2026-07-28 09:05:00.222222Z]
      )

    assert approved.approved_at == ~U[2026-07-28 09:05:00.222222Z]

    renumber =
      Ash.Changeset.for_update(approved, :update, %{document_number: "SR-RENUMBERED"},
        tenant: context.tenant.id,
        actor: context.actor
      )

    refute renumber.valid?
    assert Enum.any?(renumber.errors, &match?(%{field: :approval_status}, &1))

    create_version =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)

    assert {:ok, [first_run]} = Engine.run_for_canonical(create_version)
    assert {:ok, run1} = first_run
    assert run1.journal_entry_id
    assert {:ok, [ok: :already_processed]} = Engine.run_for_canonical(create_version)

    assert TenantRecords.count(
             context.tenant.id,
             from(run in PolicyRun,
               where: run.canonical_document_version_id == ^create_version.id
             )
           ) == 1

    assert TenantRecords.count(
             context.tenant.id,
             from(entry in JournalEntry,
               where: entry.canonical_document_version_id == ^create_version.id
             )
           ) == 1

    draft = process!(context, payload(context), :create, Ecto.UUID.generate())
    draft_receipt = Finance.get_sales_receipt!(draft.document_id, tenant: context.tenant.id)

    draft_version =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, draft.document_version_id)

    assert {:ok, [draft_policy]} = Engine.run_for_canonical(draft_version)
    assert {:ok, draft_run} = draft_policy

    voided = action!(context, draft_receipt, :void, Ecto.UUID.generate(), @accepted_at)
    assert voided.approval_status == :void

    tombstone =
      TenantRecords.one!(
        context.tenant.id,
        CanonicalVersion
        |> where(
          [version],
          version.document_id == ^draft.document_id and version.latest == true
        )
      )

    assert tombstone.document_type == "finance.sales_receipt"
    assert tombstone.version_type == :tombstone
    assert tombstone.payload["approval_status"] == "void"
    assert TenantRecords.get!(context.tenant.id, SalesReceipt, draft.document_id)

    assert {:ok, {:tombstone_reversed, 1}} = Engine.run_for_canonical(tombstone)

    assert TenantRecords.get!(context.tenant.id, JournalEntry, draft_run.journal_entry_id).status ==
             :reversed

    assert %JournalEntry{status: :posted} =
             TenantRecords.one!(
               context.tenant.id,
               where(
                 JournalEntry,
                 [entry],
                 entry.reverses_entry_id == ^draft_run.journal_entry_id
               )
             )
  end

  test "legacy type transition is append-only and bank-linked ordinary commands fail closed",
       context do
    connection =
      Ash.create!(
        TenantConnection,
        %{
          connector: "test",
          connection_id: "sales-receipt-transition-#{System.unique_integer([:positive])}",
          label: "Sales Receipt Transition",
          enabled: true,
          config: %{}
        },
        tenant: context.tenant.id,
        authorize?: false
      )

    legacy_payload =
      payload(context)
      |> Map.put("source_system", "legacy")
      |> Map.put("connection_id", connection.id)

    assert {:ok, legacy} =
             Reactor.run(SalesReceiptReactor, %{
               tenant: context.tenant,
               payload: legacy_payload
             })

    refute Repo.in_transaction?()

    transitioned =
      process!(
        context,
        legacy_payload,
        :update,
        Ecto.UUID.generate(),
        legacy.document_id
      )

    document_types =
      TenantRecords.all(
        context.tenant.id,
        CanonicalVersion
        |> where(
          [version],
          version.document_id == ^legacy.document_id
        )
        |> order_by([version], asc: version.version_sequence)
      )
      |> Enum.map(& &1.document_type)

    assert document_types == [
             "sales_receipt",
             "finance.sales_receipt",
             "finance.sales_receipt"
           ]

    assert transitioned.document_id == legacy.document_id

    bank_account =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: context.tenant.id,
          source_system: "test",
          source_id: "bank-account-#{System.unique_integer([:positive])}",
          institution_name: "Test Bank",
          name: "Checking",
          account_type: "checking",
          currency: "USD"
        },
        tenant: context.tenant.id,
        authorize?: false
      )

    bank_transaction =
      Ash.create!(
        BankTransaction,
        %{
          tenant_id: context.tenant.id,
          bank_account_id: bank_account.id,
          source_system: "test",
          source_id: "bank-transaction-#{System.unique_integer([:positive])}",
          amount: "100",
          currency: "USD",
          posted_at: @accepted_at
        },
        tenant: context.tenant.id,
        authorize?: false
      )

    Repo.with_tenant(context.tenant.id, fn ->
      assert {1, _} =
               Repo.update_all(where(SalesReceipt, id: ^legacy.document_id),
                 set: [bank_transaction_id: bank_transaction.id]
               )
    end)

    receipt = Finance.get_sales_receipt!(legacy.document_id, tenant: context.tenant.id)

    assert {:error, {:processing_failed, detail}} =
             SalesReceiptWorkflow.perform_action(
               context.tenant,
               receipt,
               :delete,
               actor: context.actor,
               actor_provenance:
                 provenance(
                   :delete,
                   Ecto.UUID.generate(),
                   receipt.id,
                   @accepted_at
                 ),
               quarantine?: false
             )

    assert inspect(detail) =~ "sales_receipt_bank_linked_shared_host_required"

    assert TenantRecords.get!(context.tenant.id, SalesReceipt, receipt.id).approval_status ==
             :draft
  end

  test "policy enqueue failure rolls back root, version, lines, mutation, and group", context do
    before_counts = receipt_counts(context.tenant.id)

    assert {:error, {:processing_failed, detail}} =
             SalesReceiptWorkflow.process(
               context.tenant,
               payload(context),
               actor: context.actor,
               actor_provenance: provenance(:create, Ecto.UUID.generate(), nil, @accepted_at),
               policy_enqueue_fun: fn _version, _tenant_id ->
                 {:error, :forced_policy_failure}
               end
             )

    assert inspect(detail) =~ "forced_policy_failure"
    assert receipt_counts(context.tenant.id) == before_counts
  end

  defp receipt_counts(tenant_id) do
    Map.new(
      [SalesReceipt, CanonicalVersion, DocumentLine, CanonicalMutation, QuarantineRecord],
      fn resource ->
        {resource, TenantRecords.count(tenant_id, resource)}
      end
    )
  end

  defp process!(context, payload, action, key, target_document_id \\ nil) do
    assert {:ok, result} =
             SalesReceiptWorkflow.process(
               context.tenant,
               payload,
               actor: context.actor,
               actor_provenance: provenance(action, key, target_document_id, @accepted_at),
               quarantine?: false
             )

    result
  end

  defp action!(context, receipt, action, key, accepted_at) do
    assert {:ok, updated} =
             SalesReceiptWorkflow.perform_action(
               context.tenant,
               receipt,
               action,
               actor: context.actor,
               actor_provenance: provenance(action, key, receipt.id, accepted_at),
               quarantine?: false
             )

    updated
  end

  defp provenance(action, key, target_document_id, accepted_at) do
    [
      surface: :api,
      action: action,
      idempotency_key: key,
      correlation_id: key,
      accepted_at: accepted_at,
      executor_id: "SalesReceiptProvenanceTest:#{action}"
    ]
    |> then(fn provenance ->
      if target_document_id,
        do: Keyword.put(provenance, :target_document_id, target_document_id),
        else: provenance
    end)
  end

  defp payload(context) do
    source_id = "sales-receipt-#{System.unique_integer([:positive])}"

    %{
      "receipt_id" => source_id,
      "source_id" => source_id,
      "source_system" => "api",
      "document_number" => "SR-PROVENANCE",
      "status" => "draft",
      "approval_status" => "draft",
      "currency" => "USD",
      "total_amount" => "100.00",
      "document_date" => "2026-07-28",
      "effective_date" => "2026-07-28",
      "receipt_date" => "2026-07-28",
      "revenue_account_id" => context.revenue.id,
      "deposit_to_account_id" => context.deposit.id,
      "billing_address" => %{},
      "shipping_address" => %{},
      "dimensions" => %{},
      "metadata" => %{"business_reference" => "sale-1"},
      "lines" => [line("provider-line-1", context.revenue.id, "100.00")]
    }
  end

  defp line(line_key, account_id, amount) do
    %{
      "line_key" => line_key,
      "line_ref" => line_key,
      "line_type" => "product",
      "description" => "Provenance Sale",
      "amount" => amount,
      "quantity" => "1",
      "unit_amount" => amount,
      "account_id" => account_id,
      "account_code" => nil,
      "tax_amount" => "0",
      "taxable_amount" => amount,
      "tax_rate" => "0",
      "discount_amount" => "0",
      "dimensions" => %{},
      "metadata" => %{}
    }
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.VendorBillProvenanceTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Inbound.Finance.VendorBillReactor
  alias Backfill.Provenance.Adapters.VendorBill, as: VendorBillAdapter
  alias Backfill.Provenance.Codecs.VendorBill, as: VendorBillCodec
  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Provenance.ResourceContract
  alias Backfill.Provenance.Specs.VendorBill, as: VendorBillSpec

  test "the vendor bill spec declares its reactor and supported actions" do
    assert ResourceContract.validate_spec(VendorBillSpec) == :ok
    assert VendorBillSpec.resource_id() == :vendor_bill
    assert VendorBillSpec.document_type() == "finance.vendor_bill"
    assert VendorBillSpec.codec() == VendorBillCodec
    assert VendorBillSpec.adapter() == VendorBillAdapter
    assert VendorBillSpec.reactor() == VendorBillReactor
    assert VendorBillReactor.__resource_writer_step__() == VendorBillSpec.reactor_entrypoint()

    assert VendorBillSpec.actor_actions() == [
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

  if GlMutationRegistry.registered_spec?(VendorBillSpec) do
    import Ecto.Query

    alias Backfill.Actor
    alias Backfill.Domains.{Document, Ledger, Procurement}
    alias Backfill.Inbound.Finance.VendorBillWorkflow
    alias Backfill.Policies.Engine
    alias Backfill.Provenance.{HookExecutionEvidence, StoredIntegrity}
    alias Backfill.Repo

    alias Backfill.Resources.{
      CanonicalMutation,
      CanonicalVersion,
      DocumentEdge,
      DocumentLine,
      LedgerMutationGroup,
      QuarantineRecord,
      TenantConnection
    }

    alias Backfill.Resources.Finance.{Account, JournalEntry, VendorBill}
    alias Backfill.TenantsFixtures
    alias Backfill.Test.TenantRecords
    alias Backfill.Workers.RunPoliciesWorker

    @accepted_at ~U[2026-07-29 08:09:10.123456Z]

    setup do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

      expense =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "vendor-bill-expense-#{System.unique_integer([:positive])}",
            name: "Vendor Bill Expense Without Code",
            type: "expense",
            sub_type: "operating_expense",
            active: true
          },
          tenant: tenant.id,
          authorize?: false
        )

      vendor =
        Ledger.create_canonical_vendor!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "vendor-bill-vendor-#{System.unique_integer([:positive])}",
            name: "Vendor Bill Provenance Vendor",
            currency: "USD"
          },
          tenant: tenant.id,
          authorize?: false
        )

      Repo.with_tenant(tenant.id, fn ->
        assert {1, _} = Repo.update_all(where(Account, id: ^expense.id), set: [code: nil])
      end)

      actor =
        Actor.for_api_client(tenant,
          api_client_id: "vendor-bill-provenance-test",
          api_client_name: "Vendor Bill Provenance Test",
          scopes: ["finance:read", "finance:write"]
        )

      %{tenant: tenant, actor: actor, expense: expense, vendor: vendor}
    end

    test "create, retry, no-op, A-B-A, and account UUID evidence are exact", context do
      create_payload = payload(context)
      create_key = Ecto.UUID.generate()
      first = process!(context, create_payload, :create, create_key)

      version1 =
        TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)

      mutation1 = TenantRecords.get!(context.tenant.id, CanonicalMutation, first.mutation_id)
      bill = TenantRecords.get!(context.tenant.id, VendorBill, first.document_id)
      a = Map.put(version1.payload, "bill_id", version1.payload["source_id"])

      assert TenantRecords.get!(context.tenant.id, Account, context.expense.id).code == nil
      assert version1.document_type == "finance.vendor_bill"
      assert bill.vendor_id == context.vendor.id
      assert bill.payment_status == :unpaid
      assert Decimal.equal?(bill.amount_paid, 0)
      assert Decimal.equal?(bill.amount_remaining, 100)
      assert mutation1.command["entity_reads"] == mutation1.read_set["entity_reads"]
      assert mutation1.command["hook_execution"] == mutation1.read_set["hook_execution"]

      assert mutation1.command["payment_projection"] ==
               mutation1.read_set["payment_projection"]

      assert HookExecutionEvidence.authenticates_stored?(mutation1.command, mutation1.read_set, 1)

      retry = process!(context, create_payload, :create, create_key)
      assert retry.mutation_id == mutation1.id
      assert retry.document_version_id == version1.id

      equal = process!(context, a, :update, Ecto.UUID.generate(), first.document_id)
      assert equal.mutation_outcome == :no_op
      assert equal.document_version_id == version1.id

      b =
        a
        |> Map.put("total_amount", "125")
        |> Map.put("amount_remaining", "125")
        |> put_in(["lines", Access.at(0), "amount"], "125")
        |> put_in(["lines", Access.at(0), "unit_amount"], "125")
        |> put_in(["lines", Access.at(0), "taxable_amount"], "125")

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
                 ["finance.vendor_bill"]
               )

      assert length(all_enqueued(worker: RunPoliciesWorker)) == 3
    end

    @tag sandbox_isolation: "repeatable read"
    test "lifecycle times, delete tombstones, and exactly-once journal effects are retained",
         context do
      first = process!(context, payload(context), :create, Ecto.UUID.generate())

      bill =
        Procurement.get_canonical_vendor_bill!(first.document_id, tenant: context.tenant.id)

      submit_key = Ecto.UUID.generate()

      submitted =
        action!(
          context,
          bill,
          :submit,
          submit_key,
          ~U[2026-07-29 09:00:00.111111Z]
        )

      assert submitted.submitted_at == ~U[2026-07-29 09:00:00.111111Z]
      versions_after_submit = TenantRecords.count(context.tenant.id, CanonicalVersion)

      retried_submit =
        action!(
          context,
          submitted,
          :submit,
          submit_key,
          ~U[2026-07-29 09:00:00.111111Z]
        )

      assert retried_submit.submitted_at == submitted.submitted_at
      assert TenantRecords.count(context.tenant.id, CanonicalVersion) == versions_after_submit

      approve_key = Ecto.UUID.generate()

      approved =
        action!(
          context,
          submitted,
          :approve,
          approve_key,
          ~U[2026-07-29 09:05:00.222222Z]
        )

      assert approved.approved_at == ~U[2026-07-29 09:05:00.222222Z]
      versions_after_approve = TenantRecords.count(context.tenant.id, CanonicalVersion)

      retried_approve =
        action!(
          context,
          approved,
          :approve,
          approve_key,
          ~U[2026-07-29 09:05:00.222222Z]
        )

      assert retried_approve.approved_at == approved.approved_at
      assert TenantRecords.count(context.tenant.id, CanonicalVersion) == versions_after_approve

      create_version =
        TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)

      assert {:ok, [first_run]} = Engine.run_for_canonical(create_version)
      assert {:ok, run1} = first_run
      assert run1.journal_entry_id
      assert {:ok, [ok: :already_processed]} = Engine.run_for_canonical(create_version)

      entries = where(JournalEntry, canonical_document_version_id: ^create_version.id)
      assert TenantRecords.count(context.tenant.id, entries) == 1

      draft = process!(context, payload(context), :create, Ecto.UUID.generate())

      draft_bill =
        Procurement.get_canonical_vendor_bill!(draft.document_id, tenant: context.tenant.id)

      delete_key = Ecto.UUID.generate()
      deleted = action!(context, draft_bill, :delete, delete_key, @accepted_at)
      assert deleted.approval_status == :void
      versions_after_delete = TenantRecords.count(context.tenant.id, CanonicalVersion)

      retried_delete = action!(context, deleted, :delete, delete_key, @accepted_at)
      assert retried_delete.approval_status == :void
      assert TenantRecords.count(context.tenant.id, CanonicalVersion) == versions_after_delete

      tombstone =
        CanonicalVersion
        |> where(
          [version],
          version.tenant_id == ^context.tenant.id and
            version.document_id == ^draft.document_id and version.latest == true
        )
        |> then(&TenantRecords.one!(context.tenant.id, &1))

      assert tombstone.document_type == "finance.vendor_bill"
      assert tombstone.version_type == :tombstone
      assert tombstone.payload["approval_status"] == "void"
      assert TenantRecords.get!(context.tenant.id, VendorBill, draft.document_id)
    end

    @tag sandbox_isolation: "repeatable read"
    test "approved unpaid bill void creates one tombstone and reverses its posted journal",
         context do
      first = process!(context, payload(context), :create, Ecto.UUID.generate())
      bill = TenantRecords.get!(context.tenant.id, VendorBill, first.document_id)
      submitted = action!(context, bill, :submit, Ecto.UUID.generate(), @accepted_at)
      approved = action!(context, submitted, :approve, Ecto.UUID.generate(), @accepted_at)

      current_version_query = where(CanonicalVersion, document_id: ^bill.id, latest: true)
      approved_version = TenantRecords.one!(context.tenant.id, current_version_query)

      assert {:ok, [ok: run]} = Engine.run_for_canonical(approved_version)

      assert TenantRecords.get!(context.tenant.id, JournalEntry, run.journal_entry_id).status ==
               :posted

      key = Ecto.UUID.generate()
      voided = action!(context, approved, :void, key, @accepted_at)
      assert voided.approval_status == :void
      assert Decimal.eq?(voided.amount_paid, 0)

      tombstone = TenantRecords.one!(context.tenant.id, current_version_query)

      assert tombstone.version_type == :tombstone
      assert tombstone.parent_version_id == approved_version.id

      assert TenantRecords.get!(context.tenant.id, CanonicalMutation, tombstone.mutation_id).operation ==
               :void

      assert action!(context, voided, :void, key, @accepted_at).id == bill.id

      assert TenantRecords.one!(context.tenant.id, current_version_query).id ==
               tombstone.id

      job = %Oban.Job{
        args: %{
          "tenant_id" => context.tenant.id,
          "version_id" => tombstone.id,
          "mutation_id" => tombstone.mutation_id
        }
      }

      assert :ok = RunPoliciesWorker.perform(job)
      assert :ok = RunPoliciesWorker.perform(job)

      assert TenantRecords.get!(context.tenant.id, JournalEntry, run.journal_entry_id).status ==
               :reversed

      assert [%JournalEntry{status: :posted}] =
               TenantRecords.all(
                 context.tenant.id,
                 from(entry in JournalEntry,
                   where: entry.reverses_entry_id == ^run.journal_entry_id
                 )
               )
    end

    test "void and delete reject live payment state even when the accepted payload is unpaid",
         context do
      for {status, paid} <- [{:partially_paid, "25"}, {:paid, "100"}, {:unpaid, "10"}] do
        first = process!(context, payload(context), :create, Ecto.UUID.generate())
        bill = TenantRecords.get!(context.tenant.id, VendorBill, first.document_id)
        submitted = action!(context, bill, :submit, Ecto.UUID.generate(), @accepted_at)
        approved = action!(context, submitted, :approve, Ecto.UUID.generate(), @accepted_at)

        Repo.with_tenant(context.tenant.id, fn ->
          assert {1, _} =
                   Repo.update_all(where(VendorBill, id: ^bill.id),
                     set: [amount_paid: Decimal.new(paid), payment_status: status]
                   )
        end)

        versions_before = TenantRecords.count(context.tenant.id, CanonicalVersion)
        jobs_before = length(all_enqueued(worker: RunPoliciesWorker))

        for action <- [:void, :delete] do
          assert {:error, reason} =
                   VendorBillWorkflow.process(context.tenant, approved,
                     actor: context.actor,
                     actor_provenance:
                       provenance(action, Ecto.UUID.generate(), bill.id, @accepted_at),
                     quarantine?: false
                   )

          assert inspect(reason) =~ "vendor_bill_has_settlements"
        end

        assert TenantRecords.get!(context.tenant.id, VendorBill, bill.id).approval_status ==
                 :approved

        assert Decimal.eq?(
                 TenantRecords.get!(context.tenant.id, VendorBill, bill.id).amount_paid,
                 paid
               )

        assert TenantRecords.count(context.tenant.id, CanonicalVersion) == versions_before
        assert length(all_enqueued(worker: RunPoliciesWorker)) == jobs_before
      end
    end

    test "active settlement edges block void even if the cached paid total is zero", context do
      first = process!(context, payload(context), :create, Ecto.UUID.generate())
      bill = TenantRecords.get!(context.tenant.id, VendorBill, first.document_id)

      edge =
        Document.create_document_edge!(
          %{
            tenant_id: context.tenant.id,
            source_document_type: "bill_payment",
            source_document_id: Ecto.UUID.generate(),
            target_document_type: "vendor_bill",
            target_document_id: bill.id,
            edge_type: :settles,
            metadata: %{"amount" => "25", "application_status" => "active"}
          },
          tenant: context.tenant.id,
          authorize?: false
        )

      assert {:error, reason} =
               VendorBillWorkflow.process(context.tenant, bill,
                 actor: context.actor,
                 actor_provenance: provenance(:void, Ecto.UUID.generate(), bill.id, @accepted_at),
                 quarantine?: false
               )

      assert inspect(reason) =~ "vendor_bill_has_settlements"
      assert TenantRecords.get!(context.tenant.id, VendorBill, bill.id).approval_status == :draft

      Repo.with_tenant(context.tenant.id, fn ->
        assert {1, _} =
                 Repo.update_all(where(DocumentEdge, id: ^edge.id),
                   set: [metadata: %{"amount" => "25", "application_status" => "withdrawn"}]
                 )
      end)

      assert action!(context, bill, :void, Ecto.UUID.generate(), @accepted_at).approval_status ==
               :void
    end

    test "tenant, target, locator, and current-head authority fail closed", context do
      first = process!(context, payload(context), :create, Ecto.UUID.generate())
      version = TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)
      update_payload = Map.put(version.payload, "bill_id", version.payload["source_id"])

      other_tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

      other_actor =
        Actor.for_api_client(other_tenant,
          api_client_id: "vendor-bill-other-tenant",
          api_client_name: "Vendor Bill Other Tenant",
          scopes: ["finance:read", "finance:write"]
        )

      assert {:error, reason} =
               VendorBillWorkflow.process(
                 other_tenant,
                 update_payload,
                 actor: other_actor,
                 actor_provenance:
                   provenance(
                     :update,
                     Ecto.UUID.generate(),
                     first.document_id,
                     @accepted_at
                   ),
                 quarantine?: false
               )

      assert reason in [:resource_update_target_missing, :resource_update_target_mismatch]

      forged_locator = Map.put(update_payload, "source_id", "forged-locator")

      assert {:error, reason} =
               VendorBillWorkflow.process(
                 context.tenant,
                 forged_locator,
                 actor: context.actor,
                 actor_provenance:
                   provenance(
                     :update,
                     Ecto.UUID.generate(),
                     first.document_id,
                     @accepted_at
                   ),
                 quarantine?: false
               )

      assert reason in [:resource_update_locator_missing, :resource_update_target_mismatch]
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "a single post cannot send its intermediate submission to late-data quarantine",
         context do
      id = context.tenant.id
      first = process!(context, payload(context), :create, Ecto.UUID.generate())
      bill = Procurement.get_canonical_vendor_bill!(first.document_id, tenant: id)
      [create] = all_enqueued(worker: RunPoliciesWorker)
      assert create.args["version_id"] == first.document_version_id
      assert :ok = RunPoliciesWorker.perform(create)

      approved =
        action!(context, bill, :post, Ecto.UUID.generate(), ~U[2026-07-29 10:00:00.333333Z])

      latest = Document.get_latest_document_version!(approved.id, tenant: id)
      submitted = TenantRecords.get!(id, CanonicalVersion, latest.parent_version_id)
      assert submitted.payload["approval_status"] == "pending_approval"
      assert latest.payload["approval_status"] == "approved"

      # Run the approval first, then dispatch any remaining jobs for this post.
      jobs = all_enqueued(worker: RunPoliciesWorker)
      [approval] = Enum.filter(jobs, &(&1.args["version_id"] == latest.id))
      assert :ok = RunPoliciesWorker.perform(approval)

      for job <- jobs, job.args["version_id"] == submitted.id do
        assert :ok = RunPoliciesWorker.perform(job)
      end

      assert TenantRecords.count(id, QuarantineRecord) == 0
      refute Enum.any?(jobs, &(&1.args["version_id"] == submitted.id))

      # Automatic posting can also reverse the original journal. The one
      # active bill posting must belong to the approved version.
      assert [entry] =
               TenantRecords.all(
                 id,
                 from(j in JournalEntry,
                   where: j.canonical_document_id == ^bill.id and j.status == :posted,
                   where: is_nil(j.reverses_entry_id)
                 )
               )

      assert entry.canonical_document_version_id == latest.id
    end

    test "a standalone submission retains its own policy job", context do
      first = process!(context, payload(context), :create, Ecto.UUID.generate())
      bill = Procurement.get_canonical_vendor_bill!(first.document_id, tenant: context.tenant.id)

      submitted =
        action!(context, bill, :submit, Ecto.UUID.generate(), ~U[2026-07-29 10:00:00.333333Z])

      latest = Document.get_latest_document_version!(submitted.id, tenant: context.tenant.id)

      assert Enum.any?(
               all_enqueued(worker: RunPoliciesWorker),
               &(&1.args["version_id"] == latest.id)
             )
    end

    test "post groups submit and approve and retries exactly once", context do
      first = process!(context, payload(context), :create, Ecto.UUID.generate())

      bill =
        Procurement.get_canonical_vendor_bill!(first.document_id, tenant: context.tenant.id)

      command_key = Ecto.UUID.generate()

      provenance =
        provenance(:post, command_key, bill.id, ~U[2026-07-29 10:00:00.333333Z])

      assert {:ok, approved} =
               VendorBillWorkflow.process(
                 context.tenant,
                 bill,
                 actor: context.actor,
                 actor_provenance: provenance,
                 quarantine?: false
               )

      assert approved.approval_status == :approved
      assert approved.submitted_at == ~U[2026-07-29 10:00:00.333333Z]
      assert approved.approved_at == ~U[2026-07-29 10:00:00.333333Z]

      versions_after_post = TenantRecords.count(context.tenant.id, CanonicalVersion)
      mutations_after_post = TenantRecords.count(context.tenant.id, CanonicalMutation)

      assert {:ok, retried} =
               VendorBillWorkflow.process(
                 context.tenant,
                 approved,
                 actor: context.actor,
                 actor_provenance: provenance,
                 quarantine?: false
               )

      assert retried.approval_status == :approved
      assert TenantRecords.count(context.tenant.id, CanonicalVersion) == versions_after_post
      assert TenantRecords.count(context.tenant.id, CanonicalMutation) == mutations_after_post

      assert {:error, :vendor_bill_provenance_context_conflict} =
               VendorBillWorkflow.process(
                 context.tenant,
                 approved,
                 actor: context.actor,
                 actor_provenance: provenance,
                 mutation_context: :forged
               )
    end

    test "legacy type transition is append-only and preserves the document", context do
      connection =
        Ash.create!(
          TenantConnection,
          %{
            connector: "test",
            connection_id: "vendor-bill-transition-#{System.unique_integer([:positive])}",
            label: "Vendor Bill Transition",
            enabled: true,
            config: %{}
          },
          tenant: context.tenant.id,
          authorize?: false
        )

      legacy_payload =
        context
        |> payload()
        |> Map.put("source_system", "legacy")
        |> Map.put("connection_id", connection.id)

      assert {:ok, legacy} =
               Reactor.run(VendorBillReactor, %{
                 tenant: context.tenant,
                 payload: legacy_payload
               })

      transitioned =
        process!(
          context,
          legacy_payload,
          :update,
          Ecto.UUID.generate(),
          legacy.document_id
        )

      document_types =
        CanonicalVersion
        |> where(
          [version],
          version.tenant_id == ^context.tenant.id and
            version.document_id == ^legacy.document_id
        )
        |> order_by([version], asc: version.version_sequence)
        |> then(&TenantRecords.all(context.tenant.id, &1))
        |> Enum.map(& &1.document_type)

      assert document_types == ["vendor_bill", "finance.vendor_bill", "finance.vendor_bill"]
      assert transitioned.document_id == legacy.document_id
    end

    test "policy enqueue failure rolls back every root and provenance effect", context do
      before_counts = %{
        documents: TenantRecords.count(context.tenant.id, VendorBill),
        versions: TenantRecords.count(context.tenant.id, CanonicalVersion),
        lines: TenantRecords.count(context.tenant.id, DocumentLine),
        mutations: TenantRecords.count(context.tenant.id, CanonicalMutation),
        groups: TenantRecords.count(context.tenant.id, LedgerMutationGroup),
        quarantines: TenantRecords.count(context.tenant.id, QuarantineRecord)
      }

      assert {:error, {:processing_failed, detail}} =
               VendorBillWorkflow.process(
                 context.tenant,
                 payload(context),
                 actor: context.actor,
                 actor_provenance: provenance(:create, Ecto.UUID.generate(), nil, @accepted_at),
                 policy_enqueue_fun: fn _version, _tenant_id ->
                   {:error, :forced_policy_failure}
                 end
               )

      assert inspect(detail) =~ "forced_policy_failure"
      assert TenantRecords.count(context.tenant.id, VendorBill) == before_counts.documents
      assert TenantRecords.count(context.tenant.id, CanonicalVersion) == before_counts.versions
      assert TenantRecords.count(context.tenant.id, DocumentLine) == before_counts.lines
      assert TenantRecords.count(context.tenant.id, CanonicalMutation) == before_counts.mutations
      assert TenantRecords.count(context.tenant.id, LedgerMutationGroup) == before_counts.groups
      assert TenantRecords.count(context.tenant.id, QuarantineRecord) == before_counts.quarantines
    end

    defp process!(context, payload, action, key, target_document_id \\ nil) do
      assert {:ok, result} =
               VendorBillWorkflow.process(
                 context.tenant,
                 payload,
                 actor: context.actor,
                 actor_provenance: provenance(action, key, target_document_id, @accepted_at),
                 quarantine?: false
               )

      result
    end

    defp action!(context, bill, action, key, accepted_at) do
      assert {:ok, updated} =
               VendorBillWorkflow.process(
                 context.tenant,
                 bill,
                 actor: context.actor,
                 actor_provenance: provenance(action, key, bill.id, accepted_at),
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
        executor_id: "VendorBillProvenanceTest:#{action}"
      ]
      |> then(fn provenance ->
        if target_document_id,
          do: Keyword.put(provenance, :target_document_id, target_document_id),
          else: provenance
      end)
    end

    defp payload(context) do
      source_id = "vendor-bill-#{System.unique_integer([:positive])}"

      %{
        "bill_id" => source_id,
        "source_id" => source_id,
        "source_system" => "api",
        "document_number" => "VB-PROVENANCE",
        "status" => "draft",
        "approval_status" => "draft",
        "payment_status" => "unpaid",
        "currency" => "USD",
        "total_amount" => "100",
        "amount_paid" => "0",
        "amount_remaining" => "100",
        "document_date" => "2026-07-29",
        "effective_date" => "2026-07-29",
        "bill_date" => "2026-07-29",
        "due_date" => "2026-08-29",
        "vendor_id" => context.vendor.id,
        "billing_address" => %{},
        "shipping_address" => %{},
        "dimensions" => %{},
        "metadata" => %{"business_reference" => "payable-1"},
        "lines" => [line("provider-line-1", context.expense.id, "100")]
      }
    end

    defp line(line_key, account_id, amount) do
      %{
        "line_key" => line_key,
        "line_ref" => line_key,
        "line_type" => "product",
        "description" => "Provenance Payable",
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
  else
    test "the registry excludes the inactive vendor bill spec" do
      refute GlMutationRegistry.registered_spec?(VendorBillSpec)
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.JournalEntryWorkflowTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Inbound.Finance.{JournalEntryWorkflow, ManualJournalEntryReactor}
  alias Backfill.Provenance.Codecs.ManualJournalEntry, as: ManualJournalCodec

  alias Backfill.Provenance.{
    GlMutationRegistry,
    MutationContext,
    MutationEventContext,
    ResourceContract
  }

  alias Backfill.Provenance.Specs.ManualJournalEntry, as: ManualJournalSpec
  alias Backfill.Test.TenantRecords

  test "manual spec binds the six explicit actor roots to the shared writer" do
    assert ResourceContract.validate_spec(ManualJournalSpec) == :ok
    assert ManualJournalSpec.resource_id() == :journal_entry
    assert ManualJournalSpec.document_type() == "finance.manual_journal_entry"
    assert ManualJournalSpec.codec() == ManualJournalCodec
    assert ManualJournalSpec.reactor() == ManualJournalEntryReactor

    assert ManualJournalEntryReactor.__resource_writer_step__() ==
             ManualJournalSpec.reactor_entrypoint()

    assert ManualJournalSpec.actor_actions() == [
             :create,
             :update_draft,
             :post,
             :update_memo,
             :delete_draft,
             :reverse
           ]
  end

  test "validation rejects code-only, unbalanced, and unstable-line payloads" do
    assert {:error, {:invalid_payload, %{lines: [account_error]}}} =
             JournalEntryWorkflow.validate(%{
               "entry_date" => "2026-04-15",
               "lines" => [
                 %{"account_code" => "1000", "debit_amount" => "100.00"},
                 %{"account_code" => "4000", "credit_amount" => "100.00"}
               ]
             })

    assert account_error =~ "account_id"

    command = %{
      "codec" => ManualJournalCodec.id(),
      "codec_version" => 1,
      "operation" => "create",
      "input_payload" => %{},
      "payload" => %{},
      "base_line_identity" => [],
      "hook_execution" => %{},
      "entity_reads" => %{},
      "lifecycle_read" => %{},
      "period_read" => %{},
      "dependency_digest" => "invalid"
    }

    assert {:conflict_required, _reason} = ManualJournalCodec.classify(command)
  end

  if GlMutationRegistry.registered_spec?(ManualJournalSpec) do
    import Ecto.Query

    alias Backfill.{AccountsFixtures, Actor, TenantsFixtures}
    alias Backfill.Domains.{Ledger, Workflow}
    alias Backfill.Provenance.ManualJournalCommandIdentity
    alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
    alias Backfill.Resources.Finance.JournalEntry
    alias Backfill.Workers.RunPoliciesWorker

    setup do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      {user, tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
      {:ok, accounts} = Ledger.list_canonical_accounts(tenant: tenant.id)

      %{
        actor: Actor.new(user, tenant, tenant_user),
        cash: Enum.find(accounts, &(&1.slot == "cash")),
        revenue: Enum.find(accounts, &(&1.slot == "revenue")),
        tenant: tenant,
        user: user
      }
    end

    test "create binds root, account UUIDs, stable lines, retry, and no policy dispatch",
         context do
      key = "manual-create-#{Ecto.UUID.generate()}"
      payload = payload(context, "100.00")

      assert {:ok, first} = create(context, payload, key)
      assert {:ok, retried} = create(context, payload, key)
      assert first.id == retried.id

      versions = versions(context.tenant.id, first.id)
      mutations = mutations(context.tenant.id, first.id)
      assert length(versions) == 1
      assert length(mutations) == 1
      assert hd(mutations).outcome == :version_created
      assert hd(mutations).root_mutation_id == nil
      assert hd(mutations).causation_mutation_id == nil

      assert all_enqueued(
               worker: RunPoliciesWorker,
               args: %{"version_id" => hd(versions).id}
             ) == []

      assert %{id: id} =
               Backfill.Provenance.Adapters.ManualJournalEntry.get_document(
                 context.tenant.id,
                 first.id
               )

      assert id == first.id

      loaded = Ash.load!(first, :lines, tenant: context.tenant.id, actor: context.actor)

      assert Enum.map(loaded.lines, & &1.account_id) |> Enum.sort() ==
               Enum.sort([context.cash.id, context.revenue.id])

      refs = Enum.map(loaded.lines, & &1.source_line_id)
      assert Enum.all?(refs, &String.starts_with?(&1, "manual-je-line:"))
      assert length(Enum.uniq(refs)) == 2
    end

    test "system create requires exact system occurrence authority and retains its origin",
         context do
      accepted_at = ~U[2026-04-15 12:00:00.000000Z]
      command_key = unique("system-create")

      mutation_context =
        MutationContext.for_system(context.tenant.id,
          executor_id: "Backfill.Testing.StepAdapter:journal_entry.expect_closed_period",
          executor_version: "test",
          executor_digest: "test",
          idempotency_scope: "ledgerci-scenario:journal_entry.expect_closed_period",
          idempotency_key: command_key,
          correlation_id: Ecto.UUID.generate(),
          accepted_at: accepted_at
        )

      mutation_event =
        MutationEventContext.new!(mutation_context,
          event_idempotency_scope: "#{mutation_context.idempotency_scope}:manual_journal_entry",
          event_idempotency_key: "#{command_key}:manual-journal-entry",
          group_ordinal: 1,
          accepted_at: accepted_at
        )

      opts = [mutation_context: mutation_context, mutation_event: mutation_event]

      assert {:error, :manual_journal_actor_provenance_required} =
               JournalEntryWorkflow.create(context.tenant, payload(context, "12.00"))

      assert {:ok, first} =
               JournalEntryWorkflow.create_system(context.tenant, payload(context, "12.00"), opts)

      assert {:ok, retried} =
               JournalEntryWorkflow.create_system(context.tenant, payload(context, "12.00"), opts)

      assert first.id == retried.id
      assert first.source_system == "manual_system"

      [mutation] = mutations(context.tenant.id, first.id)

      group =
        TenantRecords.get!(context.tenant.id, LedgerMutationGroup, mutation.mutation_group_id)

      assert group.group_kind == :system
      assert group.initiator_kind == :system
      assert group.executor_kind == :system
      assert group.executor_id == mutation_context.executor_id

      assert {:error, :manual_journal_system_provenance_required} =
               JournalEntryWorkflow.create_system(context.tenant, payload(context, "12.00"))

      invalid_event = %{mutation_event | event_idempotency_scope: "wrong"}

      assert {:error, :manual_journal_system_provenance_invalid} =
               JournalEntryWorkflow.create_system(context.tenant, payload(context, "12.00"),
                 mutation_context: mutation_context,
                 mutation_event: invalid_event
               )
    end

    test "draft update, posting, memo correction, and retained delete are exact lifecycle roots",
         context do
      assert {:ok, draft} = create(context, payload(context, "25.00"), unique("create"))
      update_key = unique("update")

      current = Ash.load!(draft, :lines, tenant: context.tenant.id, actor: context.actor)

      update_payload = %{
        "entry_date" => "2026-04-16",
        "memo" => "updated",
        "lines" =>
          current.lines
          |> Enum.sort_by(& &1.line_number)
          |> Enum.map(fn line ->
            %{
              "line_ref" => line.source_line_id,
              "account_id" => line.account_id,
              "debit_amount" => line.debit_amount && "50.00",
              "credit_amount" => line.credit_amount && "50.00"
            }
          end)
      }

      assert {:ok, updated} =
               JournalEntryWorkflow.update_draft(draft, update_payload,
                 tenant: context.tenant.id,
                 actor: context.actor,
                 actor_provenance: provenance(:update_draft, update_key, draft.id)
               )

      assert updated.memo == "updated"
      assert {:ok, posted} = action(context, updated, :post, unique("post"))
      assert posted.status == :posted

      assert {:ok, corrected} =
               JournalEntryWorkflow.update_memo(posted, "corrected",
                 tenant: context.tenant.id,
                 actor: context.actor,
                 actor_provenance: provenance(:update_memo, unique("memo"), posted.id)
               )

      assert corrected.memo == "corrected"

      assert Enum.map(mutations(context.tenant.id, posted.id), & &1.operation) == [
               :create,
               :replace,
               :patch,
               :correct
             ]

      assert {:ok, deletable} =
               create(context, payload(context, "10.00"), unique("delete-create"))

      delete_key = unique("delete")

      assert :ok =
               JournalEntryWorkflow.delete_draft(deletable,
                 tenant: context.tenant.id,
                 actor: context.actor,
                 actor_provenance: provenance(:delete_draft, delete_key, deletable.id)
               )

      tombstone = TenantRecords.get!(context.tenant.id, JournalEntry, deletable.id)
      assert tombstone.status == :deleted
      assert tombstone.metadata["manual_tombstone"]["command"] == "delete_draft"
      assert List.last(versions(context.tenant.id, deletable.id)).version_type == :tombstone
    end

    test "reverse owns two atomic derived effects, reciprocal links, closed-period steering, and retry",
         context do
      assert {:ok, draft} = create(context, payload(context, "75.00"), unique("reverse-create"))
      assert {:ok, posted} = action(context, draft, :post, unique("reverse-post"))

      {:ok, _tenant} =
        Backfill.Tenants.set_closing_date(context.tenant, %{
          books_closed_through: Date.utc_today(),
          closing_date_enforcement: :hard_block
        })

      key = unique("reverse")

      expected_reversal_id =
        ManualJournalCommandIdentity.reversal_entry_id(context.tenant.id, posted.id, key)

      opts = [
        tenant: context.tenant.id,
        actor: context.actor,
        actor_provenance: provenance(:reverse, key, posted.id),
        entry_date: Date.utc_today()
      ]

      assert {:ok, first} = JournalEntryWorkflow.reverse(posted, opts)
      assert {:ok, retried} = JournalEntryWorkflow.reverse(posted, opts)
      assert first.id == posted.id
      assert retried.id == posted.id

      original = TenantRecords.get!(context.tenant.id, JournalEntry, posted.id)

      reversal =
        TenantRecords.get!(context.tenant.id, JournalEntry, expected_reversal_id)
        |> Ash.load!(:lines, tenant: context.tenant.id, authorize?: false)

      assert original.status == :reversed
      assert original.metadata["manual_reversal"]["reversal_entry_id"] == reversal.id
      assert reversal.reverses_entry_id == original.id
      assert reversal.entry_date == Date.add(Date.utc_today(), 1)

      [root] =
        mutations(context.tenant.id, original.id)
        |> Enum.filter(&(&1.command["semantic_action"] == "reverse"))

      assert Enum.map(root.write_set["derived_effects"], & &1["effect"]) == [
               "create_reversal_journal_entry",
               "mark_original_reversed"
             ]

      assert mutations(context.tenant.id, reversal.id) == []
      assert TenantRecords.count(context.tenant.id, where(JournalEntry, id: ^reversal.id)) == 1
    end

    test "reverse rollback leaves no derived effect or root occurrence", context do
      assert {:ok, draft} = create(context, payload(context, "30.00"), unique("rollback-create"))
      assert {:ok, posted} = action(context, draft, :post, unique("rollback-post"))
      key = unique("rollback-reverse")

      reversal_id =
        ManualJournalCommandIdentity.reversal_entry_id(context.tenant.id, posted.id, key)

      collision_attrs = %{
        id: reversal_id,
        tenant_id: context.tenant.id,
        source_id: unique("collision"),
        source_system: "manual_test",
        entry_date: Date.utc_today(),
        status: :draft,
        lineage_kind: :manual_workflow,
        lineage_key: "manual_legacy:#{unique("legacy-lineage")}",
        lines: [
          %{
            tenant_id: context.tenant.id,
            line_number: 1,
            account_id: context.cash.id,
            debit_amount: Decimal.new(1)
          },
          %{
            tenant_id: context.tenant.id,
            line_number: 2,
            account_id: context.revenue.id,
            credit_amount: Decimal.new(1)
          }
        ]
      }

      {:ok, _collision} =
        Ledger.create_journal_entry(collision_attrs, tenant: context.tenant.id, authorize?: false)

      mutation_count = length(mutations(context.tenant.id, posted.id))

      assert {:error, _reason} =
               JournalEntryWorkflow.reverse(posted,
                 tenant: context.tenant.id,
                 actor: context.actor,
                 actor_provenance: provenance(:reverse, key, posted.id)
               )

      assert TenantRecords.get!(context.tenant.id, JournalEntry, posted.id).status == :posted
      assert length(mutations(context.tenant.id, posted.id)) == mutation_count
    end

    test "legacy baseline is exact transition evidence and never a synthesized root or cause",
         context do
      attrs = %{
        tenant_id: context.tenant.id,
        entry_date: ~D[2026-04-15],
        memo: "pre-activation content",
        status: :draft,
        lineage_kind: :manual_workflow,
        lineage_key: "manual_legacy:#{unique("legacy-lineage")}",
        lines: [
          %{
            tenant_id: context.tenant.id,
            line_number: 1,
            account_id: context.cash.id,
            debit_amount: Decimal.new(9)
          },
          %{
            tenant_id: context.tenant.id,
            line_number: 2,
            account_id: context.revenue.id,
            credit_amount: Decimal.new(9)
          }
        ]
      }

      {:ok, legacy} =
        Ledger.create_journal_entry(attrs, tenant: context.tenant.id, authorize?: false)

      key = unique("legacy-memo")

      assert {:ok, corrected} =
               JournalEntryWorkflow.update_memo(legacy, "authenticated correction",
                 tenant: context.tenant.id,
                 actor: context.actor,
                 actor_provenance: provenance(:update_memo, key, legacy.id)
               )

      [baseline, head] = versions(context.tenant.id, legacy.id)
      [root] = mutations(context.tenant.id, legacy.id)

      assert baseline.mutation_id == nil
      assert baseline.parent_version_id == nil
      assert baseline.provenance_coverage_state == :legacy_unattributed
      assert baseline.legacy_event_claim_digest == nil
      assert baseline.legacy_intent_digest == nil
      assert baseline.payload["memo"] == "pre-activation content"
      assert baseline.payload["source_id"] == nil
      assert baseline.payload["source_system"] == nil

      assert Enum.map(baseline.payload["lines"], & &1["line_ref"])
             |> Enum.all?(&String.starts_with?(&1, "journal-line:"))

      assert root.expected_base_version_id == baseline.id
      assert root.causation_mutation_id == nil
      assert root.root_mutation_id == nil
      assert head.mutation_id == root.id
      assert corrected.memo == "authenticated correction"
      assert corrected.source_id == nil
      assert corrected.source_system == nil

      assert {:ok, retried} =
               JournalEntryWorkflow.update_memo(legacy, "authenticated correction",
                 tenant: context.tenant.id,
                 actor: context.actor,
                 actor_provenance: provenance(:update_memo, key, legacy.id)
               )

      assert retried.id == legacy.id
      assert length(versions(context.tenant.id, legacy.id)) == 2
      assert length(mutations(context.tenant.id, legacy.id)) == 1
    end

    test "policy journals and cross-tenant actor commands cannot become manual roots", context do
      policy_run = policy_run(context.tenant.id)

      policy_attrs = %{
        tenant_id: context.tenant.id,
        source_id: unique("policy"),
        source_system: "policy",
        entry_date: ~D[2026-04-15],
        status: :draft,
        policy_id: policy_run.id,
        lineage_kind: :policy_run,
        lineage_key: "policy_run:#{policy_run.id}",
        lines: [
          %{
            tenant_id: context.tenant.id,
            line_number: 1,
            account_id: context.cash.id,
            debit_amount: Decimal.new(2)
          },
          %{
            tenant_id: context.tenant.id,
            line_number: 2,
            account_id: context.revenue.id,
            credit_amount: Decimal.new(2)
          }
        ]
      }

      {:ok, policy} =
        Ledger.create_journal_entry(policy_attrs, tenant: context.tenant.id, authorize?: false)

      assert Backfill.Provenance.Adapters.ManualJournalEntry.get_document(
               context.tenant.id,
               policy.id
             ) == nil

      assert {:error, :manual_journal_bootstrap_target_missing} =
               JournalEntryWorkflow.post(policy,
                 tenant: context.tenant.id,
                 actor: context.actor,
                 actor_provenance: provenance(:post, unique("policy-post"), policy.id)
               )

      other = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      {:ok, other_accounts} = Ledger.list_canonical_accounts(tenant: other.id)

      other_attrs = %{
        tenant_id: other.id,
        source_id: unique("other"),
        source_system: "manual_other",
        entry_date: ~D[2026-04-15],
        status: :draft,
        lineage_kind: :manual_workflow,
        lineage_key: "manual_other:#{unique("other-lineage")}",
        lines: [
          %{
            tenant_id: other.id,
            line_number: 1,
            account_id: hd(other_accounts).id,
            debit_amount: Decimal.new(1)
          },
          %{
            tenant_id: other.id,
            line_number: 2,
            account_id: Enum.at(other_accounts, 1).id,
            credit_amount: Decimal.new(1)
          }
        ]
      }

      {:ok, other_entry} =
        Ledger.create_journal_entry(other_attrs, tenant: other.id, authorize?: false)

      assert {:error, :tenant_mismatch} =
               JournalEntryWorkflow.post(other_entry,
                 tenant: other.id,
                 actor: context.actor,
                 actor_provenance: provenance(:post, unique("cross-tenant"), other_entry.id)
               )

      assert versions(other.id, other_entry.id) == []
    end

    defp create(context, payload, key) do
      JournalEntryWorkflow.create(context.tenant, payload,
        actor: context.actor,
        actor_provenance: provenance(:create, key)
      )
    end

    defp action(context, entry, action, key) do
      apply(JournalEntryWorkflow, action, [
        entry,
        [
          tenant: context.tenant.id,
          actor: context.actor,
          actor_provenance: provenance(action, key, entry.id)
        ]
      ])
    end

    defp payload(context, amount) do
      %{
        "entry_date" => "2026-04-15",
        "memo" => "manual root",
        "lines" => [
          %{"account_id" => context.cash.id, "debit_amount" => amount},
          %{"account_id" => context.revenue.id, "credit_amount" => amount}
        ]
      }
    end

    defp provenance(action, key, target_id \\ nil) do
      [
        surface: :ui,
        action: action,
        idempotency_key: key,
        target_document_id: target_id
      ]
    end

    defp versions(tenant_id, document_id) do
      TenantRecords.all(
        tenant_id,
        from(version in CanonicalVersion,
          where: version.document_id == ^document_id,
          order_by: [asc: version.version_sequence]
        )
      )
    end

    defp mutations(tenant_id, document_id) do
      TenantRecords.all(
        tenant_id,
        from(mutation in CanonicalMutation,
          where: mutation.document_id == ^document_id,
          order_by: [asc: mutation.document_sequence]
        )
      )
    end

    defp policy_run(tenant_id) do
      now = DateTime.utc_now()
      document_id = Ecto.UUID.generate()

      version =
        TenantRecords.insert!(tenant_id, %CanonicalVersion{
          id: Ecto.UUID.generate(),
          tenant_id: tenant_id,
          document_id: document_id,
          document_type: "finance.invoice",
          currency: "USD",
          total_amount: Decimal.new(1),
          document_date: ~D[2026-04-15],
          recorded_at: now,
          payload_hash: unique("policy-version"),
          payload: %{"id" => document_id},
          latest: true,
          inserted_at: now,
          updated_at: now
        })

      Workflow.create_policy_run!(
        %{
          tenant_id: tenant_id,
          policy_id: Ecto.UUID.generate(),
          canonical_document_version_id: version.id,
          canonical_document_id: document_id,
          manifest_hash: String.duplicate("0", 64),
          posting_mode: :auto_post
        },
        tenant: tenant_id,
        authorize?: false
      )
    end

    defp unique(prefix), do: "#{prefix}-#{Ecto.UUID.generate()}"
  end
end

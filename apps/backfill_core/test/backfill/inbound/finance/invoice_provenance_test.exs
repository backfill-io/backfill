# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.InvoiceProvenanceTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query

  alias Backfill.Documents.{LinesPersistence, Versioning}
  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.InvoiceWorkflow

  alias Backfill.Provenance.{
    CanonicalContent,
    DocumentTypeTransition,
    MutationContext,
    MutationEventContext
  }

  alias Backfill.Repo

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    DocumentLine,
    LedgerMutationGroup,
    PolicyRun
  }

  alias Backfill.Resources.Finance.{Invoice, JournalEntry}
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.RunPoliciesWorker
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.mode(Repo, :auto)
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    connection =
      Ash.create!(
        Backfill.Resources.TenantConnection,
        %{
          connector: "test",
          connection_id: "invoice-provenance-#{System.unique_integer([:positive])}",
          label: "Invoice Provenance",
          enabled: true,
          config: %{}
        },
        tenant: tenant.id
      )

    context =
      MutationContext.for_system(tenant.id,
        executor_id: "invoice-resource-writer-test",
        executor_version: "v1",
        executor_digest: String.duplicate("a", 64),
        idempotency_scope: "invoice-resource-writer-test",
        idempotency_key: Ecto.UUID.generate()
      )

    on_exit(fn ->
      :ok = Sandbox.mode(Repo, :auto)
      TenantsFixtures.delete_committed_tenant!(tenant.id)
      :ok = Sandbox.mode(Repo, :manual)
    end)

    %{tenant: tenant, connection: connection, context: context}
  end

  test "a system command can refetch its invoice by ID only within its tenant", context do
    alias Backfill.Provenance.Adapters.Invoice, as: Adapter

    result =
      process!(
        context.tenant,
        payload(context.connection.id, "10.00"),
        context.context,
        event(context.context, 1, "adapter-lookup")
      )

    assert %Invoice{id: id} = Adapter.get_document(context.tenant.id, result.document_id)
    assert id == result.document_id

    other = TenantsFixtures.committed_tenant_fixture()
    assert Adapter.get_document(other.id, id) == nil
    assert Adapter.get_document(context.tenant.id, Ecto.UUID.generate()) == nil

    assert_raise Ash.Error.Invalid, fn ->
      Adapter.get_document(context.tenant.id, "invalid-uuid")
    end
  end

  test "shared writer versions the accepted customer address snapshot exactly once", context do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: context.tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "invoice-provenance-customer-#{System.unique_integer([:positive])}",
            "name" => "Provenance Address Customer",
            "billing_address" => %{
              "line1" => "500 Atomic Way",
              "city" => "Austin",
              "state" => "TX",
              "postal_code" => "78701",
              "country" => "United States",
              "country_code" => "US"
            }
          }
        },
        tenant: context.tenant.id
      )

    invoice_payload =
      context.connection.id
      |> payload("100.00")
      |> Map.put("customer_id", customer.id)

    result =
      process!(
        context.tenant,
        invoice_payload,
        context.context,
        event(context.context, 1, "address-snapshot")
      )

    invoice = TenantRecords.get!(context.tenant.id, Invoice, result.document_id)
    version = TenantRecords.get!(context.tenant.id, CanonicalVersion, result.document_version_id)
    mutation = TenantRecords.get!(context.tenant.id, CanonicalMutation, result.mutation_id)

    assert invoice.billing_state == "TX"
    assert invoice.billing_country_code == "US"
    assert invoice.billing_address["line1"] == "500 Atomic Way"
    assert invoice.billing_address["city"] == "Austin"
    assert version.payload["billing_address"] == invoice.billing_address
    assert version.payload["billing_state"] == "TX"
    assert mutation.command["payload"]["billing_address"] == invoice.billing_address
    assert mutation.result_version_id == version.id
    assert count(CanonicalVersion, context.tenant.id, invoice.id) == 1
    assert count(CanonicalMutation, context.tenant.id, invoice.id) == 1
    assert length(policy_jobs(MapSet.new([version.id]))) == 1
  end

  test "one open group retains A to B to A and same-event retry identity", context do
    a = payload(context.connection.id, "100.00")

    event1 = event(context.context, 1, "event-1")
    first = process!(context.tenant, a, context.context, event1)
    version1 = TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)
    mutation1 = TenantRecords.get!(context.tenant.id, CanonicalMutation, first.mutation_id)

    assert version1.mutation_id == mutation1.id
    assert mutation1.result_version_id == version1.id
    assert mutation1.result_content_hash == version1.canonical_content_hash

    retry = process!(context.tenant, a, context.context, event1)
    assert retry.mutation_id == first.mutation_id
    assert retry.document_version_id == version1.id

    b = Map.put(a, "total_amount", "125.00")
    event2 = event(context.context, 2, "event-2", version1)
    second = process!(context.tenant, b, context.context, event2)
    version2 = TenantRecords.get!(context.tenant.id, CanonicalVersion, second.document_version_id)

    event3 = event(context.context, 3, "event-3", version2)
    third = process!(context.tenant, a, context.context, event3)
    version3 = TenantRecords.get!(context.tenant.id, CanonicalVersion, third.document_version_id)

    assert first.document_id == second.document_id
    assert second.document_id == third.document_id
    assert version2.parent_version_id == version1.id
    assert version3.parent_version_id == version2.id
    assert version3.id != version1.id
    assert version3.canonical_content_hash == version1.canonical_content_hash

    assert [version1.version_sequence, version2.version_sequence, version3.version_sequence] ==
             [1, 2, 3]

    version_ids = MapSet.new([version1.id, version2.id, version3.id])
    jobs = policy_jobs(version_ids)
    assert Enum.map(jobs, & &1.args["version_id"]) |> MapSet.new() == version_ids
    assert length(jobs) == 3

    assert count(CanonicalMutation, context.tenant.id, first.document_id) == 3
    assert count(CanonicalVersion, context.tenant.id, first.document_id) == 3
    assert length(policy_jobs(version_ids)) == 3
  end

  test "a distinct equal-state event records a no-op without rewriting state or policy",
       context do
    payload = payload(context.connection.id, "100.00")

    first =
      process!(context.tenant, payload, context.context, event(context.context, 1, "create"))

    version = TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)
    invoice = TenantRecords.get!(context.tenant.id, Invoice, first.document_id)

    second =
      process!(
        context.tenant,
        payload,
        context.context,
        event(context.context, 2, "equal-state", version)
      )

    assert second.mutation_outcome == :no_op
    assert second.document_version_id == version.id
    assert count(CanonicalMutation, context.tenant.id, invoice.id) == 2
    assert count(CanonicalVersion, context.tenant.id, invoice.id) == 1
    assert length(policy_jobs(MapSet.new([version.id]))) == 1

    assert TenantRecords.get!(context.tenant.id, Invoice, invoice.id).updated_at ==
             invoice.updated_at

    mutation = TenantRecords.get!(context.tenant.id, CanonicalMutation, second.mutation_id)
    assert mutation.expected_base_version_id == version.id
    assert mutation.result_version_id == nil
    assert mutation.outcome == :no_op
  end

  test "same-event and worker retries create one policy run and journal entry", context do
    payload =
      context.connection.id
      |> payload("100.00")
      |> Map.put("status", "approved")

    mutation_event = event(context.context, 1, "journal")
    first = process!(context.tenant, payload, context.context, mutation_event)
    retry = process!(context.tenant, payload, context.context, mutation_event)

    assert retry.mutation_id == first.mutation_id
    assert retry.document_version_id == first.document_version_id
    assert length(policy_jobs(MapSet.new([first.document_version_id]))) == 1

    job = %Oban.Job{
      args: %{
        "tenant_id" => context.tenant.id,
        "version_id" => first.document_version_id,
        "mutation_id" => first.mutation_id
      }
    }

    assert :ok = RunPoliciesWorker.perform(job)
    assert :ok = RunPoliciesWorker.perform(job)

    policy_runs =
      PolicyRun
      |> where(
        [run],
        run.tenant_id == ^context.tenant.id and
          run.canonical_document_version_id == ^first.document_version_id
      )
      |> then(&TenantRecords.all(context.tenant.id, &1))

    assert [policy_run] = policy_runs
    assert policy_run.status == :completed
    assert is_binary(policy_run.journal_entry_id)

    assert JournalEntry
           |> where(
             [entry],
             entry.tenant_id == ^context.tenant.id and
               entry.canonical_document_version_id == ^first.document_version_id
           )
           |> then(&TenantRecords.count(context.tenant.id, &1)) == 1
  end

  test "forged and stale bases fail without changing the accepted head", context do
    a = payload(context.connection.id, "100.00")
    first = process!(context.tenant, a, context.context, event(context.context, 1, "create"))
    version1 = TenantRecords.get!(context.tenant.id, CanonicalVersion, first.document_version_id)

    forged =
      MutationEventContext.new!(context.context,
        event_idempotency_scope: "#{context.context.idempotency_scope}:invoice",
        group_ordinal: 2,
        event_idempotency_key: "forged",
        expected_base_version_id: version1.id,
        expected_base_content_hash: String.duplicate("f", 64)
      )

    assert_processing_error(
      InvoiceWorkflow.process(
        context.tenant,
        Map.put(a, "total_amount", "125.00"),
        mutation_context: context.context,
        mutation_event: forged,
        finalize_mutation_group?: false,
        quarantine?: false
      ),
      "expected_base_content_hash_mismatch"
    )

    assert count(CanonicalMutation, context.tenant.id, first.document_id) == 1
    assert count(CanonicalVersion, context.tenant.id, first.document_id) == 1

    b = Map.put(a, "total_amount", "125.00")

    second =
      process!(
        context.tenant,
        b,
        context.context,
        event(context.context, 2, "update", version1)
      )

    version2 = TenantRecords.get!(context.tenant.id, CanonicalVersion, second.document_version_id)
    stale = event(context.context, 3, "stale", version1)

    assert_processing_error(
      InvoiceWorkflow.process(
        context.tenant,
        Map.put(a, "total_amount", "150.00"),
        mutation_context: context.context,
        mutation_event: stale,
        finalize_mutation_group?: false,
        quarantine?: false
      ),
      "stale_expected_base"
    )

    assert count(CanonicalMutation, context.tenant.id, first.document_id) == 3
    assert count(CanonicalVersion, context.tenant.id, first.document_id) == 2
    assert TenantRecords.get!(context.tenant.id, CanonicalVersion, version2.id).latest

    assert Decimal.equal?(
             TenantRecords.get!(context.tenant.id, Invoice, first.document_id).total_amount,
             Decimal.new("125")
           )

    rejected =
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant.id and mutation.document_id == ^first.document_id and
          mutation.group_ordinal == 3
      )
      |> then(&TenantRecords.one!(context.tenant.id, &1))

    assert rejected.outcome == :rejected
    assert rejected.expected_base_version_id == version1.id
    assert rejected.result_version_id == nil

    assert_processing_error(
      InvoiceWorkflow.process(
        context.tenant,
        Map.put(a, "total_amount", "150.00"),
        mutation_context: context.context,
        mutation_event: stale,
        finalize_mutation_group?: false,
        quarantine?: false
      ),
      "stale_expected_base"
    )

    assert count(CanonicalMutation, context.tenant.id, first.document_id) == 3
  end

  test "policy enqueue failure rolls back document, version, lines, occurrence, and group",
       context do
    payload = payload(context.connection.id, "100.00")

    assert_processing_error(
      InvoiceWorkflow.process(
        context.tenant,
        payload,
        mutation_context: context.context,
        mutation_event: event(context.context, 1, "rollback"),
        finalize_mutation_group?: false,
        policy_enqueue_fun: fn _version, _tenant_id -> {:error, :injected_failure} end,
        quarantine?: false
      ),
      "injected_failure"
    )

    assert TenantRecords.count(
             context.tenant.id,
             where(Invoice, source_id: ^payload["invoice_id"])
           ) == 0

    assert TenantRecords.count(context.tenant.id, CanonicalVersion) == 0
    assert TenantRecords.count(context.tenant.id, CanonicalMutation) == 0
    assert TenantRecords.count(context.tenant.id, DocumentLine) == 0
    assert TenantRecords.count(context.tenant.id, LedgerMutationGroup) == 0
  end

  test "tenant identity is enforced before the same source locator can cross tenants", context do
    other_tenant = TenantsFixtures.tenant_fixture()
    on_exit(fn -> TenantsFixtures.delete_committed_tenant!(other_tenant.id) end)

    other_connection =
      Ash.create!(
        Backfill.Resources.TenantConnection,
        %{
          connector: "test",
          connection_id: "invoice-other-#{System.unique_integer([:positive])}",
          label: "Other Invoice Provenance",
          enabled: true,
          config: %{}
        },
        tenant: other_tenant.id
      )

    other_context =
      MutationContext.for_system(other_tenant.id,
        executor_id: "invoice-resource-writer-test",
        executor_version: "v1",
        executor_digest: String.duplicate("a", 64),
        idempotency_scope: "invoice-resource-writer-test",
        idempotency_key: Ecto.UUID.generate()
      )

    first_payload = payload(context.connection.id, "100.00")

    first =
      process!(context.tenant, first_payload, context.context, event(context.context, 1, "one"))

    assert_processing_error(
      InvoiceWorkflow.process(
        context.tenant,
        first_payload,
        mutation_context: other_context,
        mutation_event: event(other_context, 1, "mismatch"),
        finalize_mutation_group?: false,
        quarantine?: false
      ),
      "tenant_mismatch"
    )

    other_payload =
      first_payload
      |> Map.put("connection_id", other_connection.id)
      |> Map.put("invoice_id", first_payload["invoice_id"])

    second =
      process!(
        other_tenant,
        other_payload,
        other_context,
        event(other_context, 1, "other")
      )

    refute first.document_id == second.document_id

    assert TenantRecords.get!(context.tenant.id, Invoice, first.document_id).tenant_id ==
             context.tenant.id

    assert TenantRecords.get!(other_tenant.id, Invoice, second.document_id).tenant_id ==
             other_tenant.id
  end

  test "semantic lifecycle and balance actions use one authoritative version and policy boundary",
       context do
    base_payload = payload(context.connection.id, "100.00")

    created =
      process!(
        context.tenant,
        base_payload,
        context.context,
        event(context.context, 1, "create")
      )

    version1 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, created.document_version_id)

    submitted =
      process!(
        context.tenant,
        base_payload,
        context.context,
        event(context.context, 2, "submit", version1),
        semantic_action: :submit
      )

    version2 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, submitted.document_version_id)

    assert version2.payload["approval_status"] == "pending_approval"

    approved =
      process!(
        context.tenant,
        base_payload,
        context.context,
        event(context.context, 3, "approve", version2),
        semantic_action: :approve
      )

    version3 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, approved.document_version_id)

    assert version3.payload["approval_status"] == "approved"
    assert version3.payload["approved_by"] == "api"

    balance_payload =
      base_payload
      |> Map.put("approval_status", "approved")
      |> Map.put("amount_paid", "40.00")

    balanced =
      process!(
        context.tenant,
        balance_payload,
        context.context,
        event(context.context, 4, "balance", version3),
        semantic_action: :update_balance
      )

    version4 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, balanced.document_version_id)

    assert version4.payload["amount_paid"] == "40.00"
    assert version4.payload["balance_due"] == "60.00"
    assert version4.payload["payment_status"] == "partially_paid"

    paid =
      process!(
        context.tenant,
        balance_payload,
        context.context,
        event(context.context, 5, "mark-paid", version4),
        semantic_action: :mark_paid
      )

    version5 = TenantRecords.get!(context.tenant.id, CanonicalVersion, paid.document_version_id)
    assert version5.payload["payment_status"] == "paid"

    paid_invoice = TenantRecords.get!(context.tenant.id, Invoice, created.document_id)

    paid_version_ids =
      MapSet.new([version1.id, version2.id, version3.id, version4.id, version5.id])

    paid_policy_jobs = policy_jobs(paid_version_ids)

    assert_processing_error(
      InvoiceWorkflow.process(
        context.tenant,
        balance_payload,
        mutation_context: context.context,
        mutation_event: event(context.context, 6, "void-settled", version5),
        semantic_action: :void,
        finalize_mutation_group?: false,
        quarantine?: false
      ),
      "invoice_has_settlements"
    )

    assert TenantRecords.get!(context.tenant.id, Invoice, created.document_id) == paid_invoice
    assert count(CanonicalVersion, context.tenant.id, created.document_id) == 5
    assert count(CanonicalMutation, context.tenant.id, created.document_id) == 5
    assert policy_jobs(paid_version_ids) == paid_policy_jobs

    withdrawal_payload = Map.put(balance_payload, "amount_paid", "0.00")

    withdrawn =
      process!(
        context.tenant,
        withdrawal_payload,
        context.context,
        event(context.context, 6, "withdraw-balance", version5),
        semantic_action: :update_balance
      )

    version6 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, withdrawn.document_version_id)

    assert Decimal.eq?(Decimal.new(version6.payload["amount_paid"]), 0)
    assert Decimal.eq?(Decimal.new(version6.payload["balance_due"]), 100)
    assert version6.payload["payment_status"] == "unpaid"

    voided =
      process!(
        context.tenant,
        withdrawal_payload,
        context.context,
        event(context.context, 7, "void", version6),
        semantic_action: :void
      )

    version7 = TenantRecords.get!(context.tenant.id, CanonicalVersion, voided.document_version_id)
    assert version7.parent_version_id == version6.id
    assert version7.version_type == :tombstone
    assert version7.payload["approval_status"] == "void"

    version_ids =
      MapSet.new([
        version1.id,
        version2.id,
        version3.id,
        version4.id,
        version5.id,
        version6.id,
        version7.id
      ])

    assert count(CanonicalVersion, context.tenant.id, created.document_id) == 7
    assert count(CanonicalMutation, context.tenant.id, created.document_id) == 7
    assert length(policy_jobs(version_ids)) == 7

    assert_processing_error(
      InvoiceWorkflow.process(
        context.tenant,
        balance_payload,
        mutation_context: context.context,
        mutation_event: event(context.context, 8, "illegal-reject", version7),
        semantic_action: :reject,
        finalize_mutation_group?: false,
        quarantine?: false
      ),
      "can only reject pending invoices"
    )

    assert count(CanonicalVersion, context.tenant.id, created.document_id) == 7
    assert count(CanonicalMutation, context.tenant.id, created.document_id) == 7
  end

  test "delete is an explicit tombstone occurrence rather than generic payload replacement",
       context do
    base_payload =
      context.connection.id
      |> payload("100.00")
      |> Map.put("status", "approved")

    created =
      process!(
        context.tenant,
        base_payload,
        context.context,
        event(context.context, 1, "create")
      )

    version1 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, created.document_version_id)

    deleted =
      process!(
        context.tenant,
        base_payload,
        context.context,
        event(context.context, 2, "delete", version1),
        semantic_action: :delete
      )

    version2 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, deleted.document_version_id)

    mutation = TenantRecords.get!(context.tenant.id, CanonicalMutation, deleted.mutation_id)

    assert version2.version_type == :tombstone
    assert version2.parent_version_id == version1.id
    assert version2.payload["approval_status"] == "void"
    assert mutation.operation == :tombstone
    assert mutation.command["semantic_action"] == "delete"
    assert length(policy_jobs(MapSet.new([version1.id, version2.id]))) == 2
  end

  test "legacy invoice document type transitions append-only before shared writes", context do
    payload = payload(context.connection.id, "100.00")

    invoice =
      Invoice
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: context.tenant.id,
        connection_id: context.connection.id,
        source_system: "api",
        source_id: payload["invoice_id"],
        document_type: "finance.invoice",
        document_number: payload["invoice_id"],
        approval_status: :draft,
        payment_status: :unpaid,
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        document_date: ~D[2026-07-23],
        effective_date: ~D[2026-07-23],
        recorded_at: ~U[2026-07-23 12:00:00Z]
      })
      |> Ash.create!(tenant: context.tenant.id, authorize?: false)

    canonical =
      payload
      |> Backfill.Inbound.Payloads.Invoice.validate()
      |> then(fn {:ok, validated} -> Backfill.Canonical.Invoice.from_payload(validated) end)

    payload_map = Backfill.Canonical.Invoice.to_map(canonical)

    {:ok, legacy} =
      Versioning.create_version(invoice, "invoice", context.tenant.id, payload_map: payload_map)

    {:ok, _lines} =
      LinesPersistence.persist_lines(
        context.tenant.id,
        invoice.id,
        legacy.id,
        canonical.line_items,
        authorize?: false
      )

    original = immutable_version_evidence(legacy)
    policy_count = length(policy_jobs(MapSet.new([legacy.id])))

    transition_context =
      MutationContext.for_system(context.tenant.id,
        executor_id: "invoice-document-type-transition-test",
        executor_version: "v1",
        executor_digest: String.duplicate("d", 64),
        idempotency_scope: "invoice-document-type-transition",
        idempotency_key: Ecto.UUID.generate()
      )

    assert {:ok, transition_event} =
             DocumentTypeTransition.event_context(
               transition_context,
               invoice.id,
               "invoice",
               "transition"
             )

    assert {:ok, transition} =
             DocumentTypeTransition.transition(
               context.tenant,
               invoice.id,
               "invoice",
               transition_context,
               transition_event
             )

    assert immutable_version_evidence(
             TenantRecords.get!(context.tenant.id, CanonicalVersion, legacy.id)
           ) == original

    refute TenantRecords.get!(context.tenant.id, CanonicalVersion, legacy.id).latest
    assert transition.version.document_type == "finance.invoice"
    assert transition.version.parent_version_id == legacy.id
    assert transition.version.payload == legacy.payload
    assert transition.version.payload_hash == legacy.payload_hash
    assert transition.mutation.expected_base_version_id == legacy.id
    assert transition.mutation.result_version_id == transition.version.id
    assert transition.mutation.operation == :document_type_transition
    assert length(policy_jobs(MapSet.new([legacy.id, transition.version.id]))) == policy_count

    assert {:ok, retry_event} =
             DocumentTypeTransition.event_context(
               transition_context,
               invoice.id,
               "invoice",
               "transition"
             )

    assert {:ok, retry} =
             DocumentTypeTransition.transition(
               context.tenant,
               invoice.id,
               "invoice",
               transition_context,
               retry_event
             )

    assert retry.mutation.id == transition.mutation.id
    assert retry.version.id == transition.version.id

    writer_context =
      MutationContext.for_system(context.tenant.id,
        executor_id: "invoice-resource-writer-test",
        executor_version: "v1",
        executor_digest: String.duplicate("a", 64),
        idempotency_scope: "invoice-after-document-type-transition",
        idempotency_key: Ecto.UUID.generate()
      )

    updated =
      process!(
        context.tenant,
        Map.put(payload, "total_amount", "125.00"),
        writer_context,
        event(writer_context, 1, "update", transition.version)
      )

    version3 =
      TenantRecords.get!(context.tenant.id, CanonicalVersion, updated.document_version_id)

    assert version3.document_type == "finance.invoice"
    assert version3.parent_version_id == transition.version.id

    assert TenantRecords.get!(context.tenant.id, CanonicalVersion, legacy.id).payload_hash ==
             legacy.payload_hash
  end

  defp process!(tenant, payload, context, event, opts \\ []) do
    assert {:ok, result} =
             InvoiceWorkflow.process(
               tenant,
               payload,
               [
                 mutation_context: context,
                 mutation_event: event,
                 finalize_mutation_group?: false,
                 quarantine?: false
               ] ++ opts
             )

    result
  end

  defp event(context, ordinal, key, base \\ nil) do
    opts = [
      event_idempotency_scope: "#{context.idempotency_scope}:invoice",
      group_ordinal: ordinal,
      event_idempotency_key: key
    ]

    opts =
      if base do
        Keyword.merge(opts,
          expected_base_version_id: base.id,
          expected_base_content_hash:
            base.canonical_content_hash || CanonicalContent.hash(base.document_type, base.payload)
        )
      else
        opts
      end

    MutationEventContext.new!(context, opts)
  end

  defp payload(connection_id, total_amount) do
    %{
      "invoice_id" => "invoice-#{System.unique_integer([:positive])}",
      "connection_id" => connection_id,
      "source_system" => "api",
      "currency" => "USD",
      "total_amount" => total_amount,
      "document_date" => "2026-07-23",
      "status" => "draft",
      "lines" => [
        %{
          "line_key" => "provider-line-1",
          "line_ref" => "provider-line-1",
          "amount" => total_amount,
          "description" => "Provenance Invoice"
        }
      ]
    }
  end

  defp count(resource, tenant_id, document_id) do
    TenantRecords.count(tenant_id, where(resource, document_id: ^document_id))
  end

  defp assert_processing_error(result, reason) do
    assert {:error, {:processing_failed, detail}} = result
    assert inspect(detail) =~ reason
  end

  defp immutable_version_evidence(version) do
    Map.take(version, [
      :id,
      :tenant_id,
      :document_id,
      :document_type,
      :payload_hash,
      :canonical_content_hash,
      :canonical_content_hash_version,
      :mutation_id,
      :parent_version_id,
      :version_sequence,
      :payload,
      :inserted_at
    ])
  end

  defp policy_jobs(version_ids) do
    all_enqueued(worker: Backfill.Workers.RunPoliciesWorker)
    |> Enum.filter(&MapSet.member?(version_ids, &1.args["version_id"]))
  end
end

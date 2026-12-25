# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.PaymentApplicationTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  require Ash.Query

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.DocumentGraph
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Money.CurrencyCapability
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Policies.Engine
  alias Backfill.Provenance.ResourcePropagation
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, LedgerMutationGroup}
  alias Backfill.Resources.DocumentEdge
  alias Backfill.Resources.Finance.{Account, Invoice, Payment}
  alias Backfill.TenantContext
  alias Backfill.Tenants
  alias Backfill.TenantsFixtures
  alias Backfill.Workers.RunPoliciesWorker

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    TenantContext.put(tenant.id)

    customer = customer!(tenant, "payment-application-customer")
    account = account_by_slot!(tenant.id, "cash")

    %{
      actor: Actor.new(user, tenant, tenant_user),
      account: account,
      customer: customer,
      tenant: tenant,
      user: user
    }
  end

  test "Payment root atomically authenticates sorted Invoice children and survives retry",
       context do
    invoice1 = invoice!(context, "atomic-invoice-1")
    invoice2 = invoice!(context, "atomic-invoice-2")
    key = "ui-payment-create-#{Ecto.UUID.generate()}"
    baseline_policy_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    payload =
      payment_payload(context, [
        allocation(invoice2.id, "40"),
        allocation(invoice1.id, "60")
      ])

    assert {:ok, first} =
             PaymentWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance: provenance(:ui, :create, key),
               atomic_payment_application?: true,
               quarantine?: false
             )

    root = tenant_get!(context.tenant.id, CanonicalMutation, first.mutation_id)
    group = tenant_get!(context.tenant.id, LedgerMutationGroup, first.mutation_group_id)
    payment = tenant_get!(context.tenant.id, Payment, first.document_id)

    assert group.group_kind == :ui
    assert group.initiator_id == context.user.id
    assert group.actor_id == context.user.id
    assert group.status == :committed
    assert root.group_ordinal == 1
    assert root.command["application_evidence"] == root.read_set["application_evidence"]
    assert root.command["application_evidence"]["kind"] == "payment_application"

    children =
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant.id and
          mutation.mutation_group_id == ^group.id and mutation.id != ^root.id
      )
      |> order_by([mutation], asc: mutation.group_ordinal)
      |> tenant_all(context.tenant.id)

    assert Enum.map(children, & &1.document_id) == Enum.sort([invoice1.id, invoice2.id])

    assert Enum.all?(children, fn child ->
             child.causation_mutation_id == root.id and child.root_mutation_id == root.id
           end)

    assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_policy_jobs + 3

    edges = payment_edges(context.tenant.id, payment.id)
    assert Enum.map(edges, & &1.target_document_id) == Enum.sort([invoice1.id, invoice2.id])

    for edge <- edges do
      child = Enum.find(children, &(&1.document_id == edge.target_document_id))
      assert edge.metadata["application_status"] == "active"
      assert edge.metadata["payment_mutation_id"] == root.id
      assert edge.metadata["invoice_mutation_id"] == child.id
      assert edge.metadata["invoice_version_id"] == child.result_version_id

      assert edge.metadata["application_evidence_digest"] ==
               root.command["application_evidence"]["digest"]
    end

    assert_invoice_balance!(context.tenant.id, invoice1.id, "60", "40", :partially_paid)
    assert_invoice_balance!(context.tenant.id, invoice2.id, "40", "60", :partially_paid)

    version_count = tenant_count(CanonicalVersion, context.tenant.id)
    mutation_count = tenant_count(CanonicalMutation, context.tenant.id)
    edge_count = tenant_count(DocumentEdge, context.tenant.id)

    assert {:ok, retry} =
             PaymentWorkflow.process(
               context.tenant,
               Map.put(payload, "allocations", Enum.reverse(payload["allocations"])),
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :create, key,
                   executor_version: "post-deploy-v2",
                   executor_digest: String.duplicate("e", 64)
                 ),
               atomic_payment_application?: true,
               quarantine?: false
             )

    assert retry.mutation_id == first.mutation_id
    assert retry.document_version_id == first.document_version_id
    assert tenant_count(CanonicalVersion, context.tenant.id) == version_count
    assert tenant_count(CanonicalMutation, context.tenant.id) == mutation_count
    assert tenant_count(DocumentEdge, context.tenant.id) == edge_count

    changed =
      put_in(payload, ["allocations", Access.at(0), "amount"], "41")

    assert {:error, {:processing_failed, detail}} =
             PaymentWorkflow.process(context.tenant, changed,
               actor: context.actor,
               actor_provenance: provenance(:ui, :create, key),
               atomic_payment_application?: true,
               quarantine?: false
             )

    assert inspect(detail) =~ "event_idempotency_conflict"
  end

  test "edit reconciles amount changes and removals, no-op is explicit, and delete unwinds",
       context do
    invoice1 = invoice!(context, "reconcile-invoice-1")
    invoice2 = invoice!(context, "reconcile-invoice-2")

    original_payload =
      payment_payload(context, [
        allocation(invoice1.id, "60"),
        allocation(invoice2.id, "40")
      ])

    assert {:ok, created} =
             PaymentWorkflow.process(context.tenant, original_payload,
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :create, "reconcile-create-#{Ecto.UUID.generate()}"),
               atomic_payment_application?: true,
               quarantine?: false
             )

    payment = tenant_get!(context.tenant.id, Payment, created.document_id)

    created_version =
      tenant_get!(context.tenant.id, CanonicalVersion, created.document_version_id)

    [first_allocation, second_allocation] = created_version.payload["allocations"]

    kept =
      if first_allocation["invoice_id"] == invoice1.id,
        do: first_allocation,
        else: second_allocation

    update_payload =
      created_version.payload
      |> Map.put("allocations", [Map.put(kept, "amount", "70")])
      |> Map.put("amount", "100")
      |> Map.put("invoice_id", invoice1.id)
      |> Map.put("payment_id", payment.source_id)

    assert {:ok, updated} =
             PaymentWorkflow.process(context.tenant, update_payload,
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :update, "reconcile-update-#{Ecto.UUID.generate()}",
                   target_document_id: payment.id
                 ),
               atomic_payment_application?: true,
               quarantine?: false
             )

    updated_root = tenant_get!(context.tenant.id, CanonicalMutation, updated.mutation_id)
    edges = payment_edges(context.tenant.id, payment.id)
    active = Enum.find(edges, &(&1.target_document_id == invoice1.id))
    withdrawn = Enum.find(edges, &(&1.target_document_id == invoice2.id))

    assert active.metadata["amount"] == "70"
    assert active.metadata["application_status"] == "active"
    assert withdrawn.metadata["application_status"] == "withdrawn"
    assert withdrawn.metadata["withdrawal_mutation_id"] == updated_root.id
    assert_invoice_balance!(context.tenant.id, invoice1.id, "70", "30", :partially_paid)
    assert_invoice_balance!(context.tenant.id, invoice2.id, "0", "100", :unpaid)

    updated_version =
      tenant_get!(context.tenant.id, CanonicalVersion, updated.document_version_id)

    assert {:ok, no_op} =
             PaymentWorkflow.process(
               context.tenant,
               Map.put(updated_version.payload, "payment_id", payment.source_id),
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :update, "reconcile-no-op-#{Ecto.UUID.generate()}",
                   target_document_id: payment.id
                 ),
               atomic_payment_application?: true,
               quarantine?: false
             )

    assert no_op.mutation_outcome == :no_op

    delete_key = "reconcile-delete-#{Ecto.UUID.generate()}"

    assert {:ok, deleted} =
             PaymentWorkflow.perform_action(context.tenant, payment, :delete,
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :delete, delete_key, target_document_id: payment.id)
             )

    assert deleted.id == payment.id
    assert deleted.status == :void

    delete_root =
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant.id and mutation.document_id == ^payment.id
      )
      |> tenant_all(context.tenant.id)
      |> Enum.find(&(&1.command["semantic_action"] == "delete"))

    assert tenant_get!(context.tenant.id, CanonicalVersion, delete_root.result_version_id).version_type ==
             :tombstone

    assert Enum.all?(
             payment_edges(context.tenant.id, payment.id),
             &(&1.metadata["application_status"] == "withdrawn")
           )

    assert_invoice_balance!(context.tenant.id, invoice1.id, "0", "100", :unpaid)
    assert tenant_get!(context.tenant.id, Payment, payment.id).status == :void

    before_retry = tenant_count(CanonicalMutation, context.tenant.id)

    assert {:ok, retried_delete} =
             PaymentWorkflow.perform_action(context.tenant, payment, :delete,
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :delete, delete_key,
                   target_document_id: payment.id,
                   executor_version: "post-deploy-v2",
                   executor_digest: String.duplicate("f", 64)
                 )
             )

    assert retried_delete.id == payment.id
    assert tenant_count(CanonicalMutation, context.tenant.id) == before_retry
  end

  test "voiding a completed payment checks its original period even without allocations",
       context do
    payment = create_unallocated_payment!(context, "closed-payment")
    date = DateTime.to_date(payment.occurred_at)
    versions = tenant_count(CanonicalVersion, context.tenant.id)
    jobs = length(all_enqueued(worker: RunPoliciesWorker))
    assert {:ok, _} = Tenants.set_closing_date(context.tenant, %{books_closed_through: date})

    assert {:error, {:processing_failed, %{detail: %{type: :period_closed, entry_date: ^date}}}} =
             PaymentWorkflow.perform_action(context.tenant, payment, :void,
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :void, Ecto.UUID.generate(), target_document_id: payment.id)
             )

    assert tenant_get!(context.tenant.id, Payment, payment.id).status == :completed
    assert tenant_count(CanonicalVersion, context.tenant.id) == versions
    assert length(all_enqueued(worker: RunPoliciesWorker)) == jobs
  end

  test "amountless legacy settlement edges count as zero for apply and void", context do
    invoice = invoice!(context, "legacy-payment-link-invoice")

    assert {:ok, legacy_edge} =
             DocumentGraph.create_edge(
               context.tenant.id,
               {Ecto.UUID.generate(), "payment"},
               {invoice.id, "invoice"},
               :settles,
               source_system: "stripe",
               source_ref: "payment-link-#{Ecto.UUID.generate()}",
               metadata: %{"linked_via" => "payment_links_extension"}
             )

    assert {:ok, created} =
             PaymentWorkflow.process(
               context.tenant,
               payment_payload(context, [allocation(invoice.id, "40")]),
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :create, "legacy-edge-create-#{Ecto.UUID.generate()}"),
               atomic_payment_application?: true,
               quarantine?: false
             )

    payment = tenant_get!(context.tenant.id, Payment, created.document_id)
    assert_invoice_balance!(context.tenant.id, invoice.id, "40", "60", :partially_paid)
    assert tenant_get!(context.tenant.id, DocumentEdge, legacy_edge.id).metadata["amount"] == nil

    assert {:ok, voided} =
             PaymentWorkflow.perform_action(context.tenant, payment, :void,
               actor: context.actor,
               actor_provenance:
                 provenance(
                   :ui,
                   :void,
                   "legacy-edge-void-#{Ecto.UUID.generate()}",
                   target_document_id: payment.id
                 )
             )

    assert voided.status == :void
    assert_invoice_balance!(context.tenant.id, invoice.id, "0", "100", :unpaid)
    assert tenant_get!(context.tenant.id, DocumentEdge, legacy_edge.id).metadata["amount"] == nil
  end

  test "present invalid settlement amounts still fail and roll back", context do
    invoice = invoice!(context, "invalid-legacy-edge-invoice")

    assert {:ok, _edge} =
             DocumentGraph.create_edge(
               context.tenant.id,
               {Ecto.UUID.generate(), "payment"},
               {invoice.id, "invoice"},
               :settles,
               source_system: "legacy",
               metadata: %{"amount" => "not-a-decimal"}
             )

    result =
      PaymentWorkflow.process(
        context.tenant,
        payment_payload(context, [allocation(invoice.id, "40")]),
        actor: context.actor,
        actor_provenance: provenance(:ui, :create, "invalid-edge-create-#{Ecto.UUID.generate()}"),
        atomic_payment_application?: true,
        quarantine?: false
      )

    assert {:error, {:processing_failed, detail}} = result
    assert inspect(detail) =~ "payment_settlement_edge_amount_invalid"
    assert tenant_count(Payment, context.tenant.id) == 0
    assert_invoice_balance!(context.tenant.id, invoice.id, "0", "100", :unpaid)
  end

  test "faults after each companion stage roll back Payment, edge, Invoice child, policy, and group",
       context do
    invoice = invoice!(context, "rollback-invoice")
    baseline_versions = tenant_count(CanonicalVersion, context.tenant.id)
    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    for {label, stage} <- [
          {"after-payment", :after_payment},
          {"after-edge", {:after_edge, invoice.id}},
          {"after-invoice", {:after_invoice, invoice.id}}
        ] do
      key = "rollback-#{label}-#{Ecto.UUID.generate()}"

      assert {:error, {:processing_failed, detail}} =
               PaymentWorkflow.process(
                 context.tenant,
                 payment_payload(context, [allocation(invoice.id, "100")]),
                 actor: context.actor,
                 actor_provenance: provenance(:mcp, :create, key),
                 atomic_payment_application?: true,
                 payment_application_fault: stage,
                 quarantine?: false
               )

      assert inspect(detail) =~ "payment_application_fault"
      assert tenant_count(Payment, context.tenant.id) == 0
      assert tenant_count(DocumentEdge, context.tenant.id) == 0
      assert tenant_count(CanonicalMutation, context.tenant.id) == 0
      assert tenant_count(LedgerMutationGroup, context.tenant.id) == 0
      assert tenant_count(CanonicalVersion, context.tenant.id) == baseline_versions
      assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs
      assert_invoice_balance!(context.tenant.id, invoice.id, "0", "100", :unpaid)
    end
  end

  test "bulk deposit assignment keeps one partial group and deterministic per-Payment retry",
       context do
    first = create_unallocated_payment!(context, "bulk-first")
    second = create_unallocated_payment!(context, "bulk-second")
    forged_second = %{second | tenant_id: Ecto.UUID.generate()}
    bank_account = account_by_slot!(context.tenant.id, "bank")
    command_key = "bulk-deposit-#{Ecto.UUID.generate()}"

    opts = [
      actor: context.actor,
      actor_provenance: provenance(:ui, :bulk_assign_deposit_account, command_key)
    ]

    assert {:ok, result} =
             PaymentWorkflow.perform_bulk_action(
               context.tenant,
               [forged_second, first],
               :assign_deposit_account,
               bank_account.id,
               opts
             )

    assert result.success_count == 1
    assert result.failure_count == 1
    assert result.group_status == :partial
    assert tenant_get!(context.tenant.id, LedgerMutationGroup, result.group_id).status == :partial
    assert tenant_get!(context.tenant.id, Payment, first.id).deposit_account_id == bank_account.id

    assert tenant_get!(context.tenant.id, Payment, second.id).deposit_account_id ==
             context.account.id

    bulk_mutations =
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant.id and
          mutation.mutation_group_id == ^result.group_id
      )
      |> tenant_all(context.tenant.id)

    assert Enum.map(bulk_mutations, & &1.document_id) == [first.id]
    assert hd(bulk_mutations).group_ordinal == 1
    mutation_id = hd(bulk_mutations).id

    assert {:ok, retry} =
             PaymentWorkflow.perform_bulk_action(
               context.tenant,
               [first, forged_second],
               :assign_deposit_account,
               bank_account.id,
               opts
             )

    assert retry.group_id == result.group_id
    assert retry.group_status == :partial

    assert [%CanonicalMutation{id: ^mutation_id}] =
             CanonicalMutation
             |> where(
               [mutation],
               mutation.tenant_id == ^context.tenant.id and
                 mutation.mutation_group_id == ^result.group_id
             )
             |> tenant_all(context.tenant.id)

    assert {:error, :payment_bulk_command_identity_mismatch} =
             PaymentWorkflow.perform_bulk_action(
               context.tenant,
               [first, forged_second],
               :assign_deposit_account,
               context.account.id,
               opts
             )
  end

  test "bulk reassignment rechecks payment dimensions and the posting period", ctx do
    payment = create_unallocated_payment!(ctx, "bulk-protected")
    bank = account_by_slot!(ctx.tenant.id, "bank")
    versions = tenant_count(CanonicalVersion, ctx.tenant.id)

    Ledger.create_dimension_definition!(
      %{tenant_id: ctx.tenant.id, key: "region", label: "Region", required_scopes: ["payment"]},
      tenant: ctx.tenant.id,
      actor: ctx.actor
    )

    reassign = fn ->
      assert {:ok, %{failure_count: 1, results: [%{result: {:error, reason}}]}} =
               PaymentWorkflow.perform_bulk_action(
                 ctx.tenant,
                 [payment],
                 :assign_deposit_account,
                 bank.id,
                 actor: ctx.actor,
                 actor_provenance:
                   provenance(:ui, :bulk_assign_deposit_account, Ecto.UUID.generate())
               )

      assert tenant_get!(ctx.tenant.id, Payment, payment.id).deposit_account_id == ctx.account.id
      assert tenant_count(CanonicalVersion, ctx.tenant.id) == versions
      reason
    end

    assert inspect(reassign.()) =~ "invalid_dimensions"

    assert {:ok, _} =
             Tenants.set_closing_date(ctx.tenant, %{
               books_closed_through: DateTime.to_date(payment.occurred_at)
             })

    assert inspect(reassign.()) =~ "period_closed"
  end

  test "cross-customer and cross-tenant Invoice UUIDs fail before any Payment effect", context do
    other_customer = customer!(context.tenant, "other-customer")
    other_invoice = invoice!(%{context | customer: other_customer}, "other-customer-invoice")
    other_tenant = TenantsFixtures.tenant_fixture()
    other_tenant_customer = customer!(other_tenant, "other-tenant-customer")

    other_tenant_invoice =
      invoice!(
        %{context | tenant: other_tenant, customer: other_tenant_customer},
        "other-tenant-invoice"
      )

    Repo.put_tenant(context.tenant.id)

    assert_application_rejected(
      context,
      other_invoice.id,
      :payment_invoice_customer_mismatch
    )

    assert_application_rejected(
      context,
      other_tenant_invoice.id,
      :payment_invoice_dependency_missing
    )

    assert tenant_count(Payment, context.tenant.id) == 0
    assert tenant_count(CanonicalMutation, context.tenant.id) == 0
    assert tenant_count(DocumentEdge, context.tenant.id) == 0
  end

  test "authenticated create always applies allocations even when the caller disables the old option",
       context do
    invoice = invoice!(context, "mandatory-application")

    opts = [
      actor: context.actor,
      actor_provenance: provenance(:api, :create, Ecto.UUID.generate()),
      atomic_payment_application?: false,
      quarantine?: false
    ]

    payload = payment_payload(context, [allocation(invoice.id, "100")])

    assert {:ok, first} = PaymentWorkflow.process(context.tenant, payload, opts)
    assert_invoice_balance!(context.tenant.id, invoice.id, "100", "0", :paid)
    versions = tenant_count(CanonicalVersion, context.tenant.id)
    assert {:ok, retried} = PaymentWorkflow.process(context.tenant, payload, opts)
    assert retried.document_id == first.document_id
    assert tenant_count(CanonicalVersion, context.tenant.id) == versions
    assert length(payment_edges(context.tenant.id, first.document_id)) == 1
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "required payment dimensions must pass review before a receipt settles an invoice", ctx do
    invoice = invoice!(ctx, "dimension-invoice")
    opts = [tenant: ctx.tenant.id, actor: ctx.actor]
    {:ok, tenant} = Tenants.update_tenant(ctx.tenant, %{posting_mode: :require_approval}, opts)
    actor = %{ctx.actor | tenant: tenant}

    region =
      Ledger.create_dimension_definition!(
        %{
          tenant_id: tenant.id,
          key: "region",
          label: "Region",
          type: :enum,
          config: %{"use_value_set" => true},
          required_scopes: ["payment"]
        },
        opts
      )

    Ledger.create_dimension_value!(
      %{tenant_id: tenant.id, dimension_definition_id: region.id, value: "west", label: "West"},
      opts
    )

    Ledger.create_dimension_value!(
      %{
        tenant_id: tenant.id,
        dimension_definition_id: region.id,
        value: "east",
        label: "East",
        active: false
      },
      opts
    )

    payload =
      ctx
      |> payment_payload([allocation(invoice.id, "39.99")])
      |> Map.put("amount", "39.99")

    command = [
      actor: actor,
      actor_provenance: provenance(:ui, :create, Ecto.UUID.generate()),
      quarantine?: false
    ]

    jobs = length(all_enqueued(worker: RunPoliciesWorker))
    versions = tenant_count(CanonicalVersion, tenant.id)

    for dimensions <- [%{}, %{"region" => " "}, %{"region" => "unknown"}, %{"region" => "east"}] do
      assert {:error, {:processing_failed, detail}} =
               PaymentWorkflow.process(
                 tenant,
                 Map.put(payload, "dimensions", dimensions),
                 command
               )

      assert inspect(detail) =~ "invalid_dimensions"
      assert tenant_count(Payment, tenant.id) == 0
      assert tenant_count(DocumentEdge, tenant.id) == 0
      assert tenant_count(CanonicalVersion, tenant.id) == versions
      assert length(all_enqueued(worker: RunPoliciesWorker)) == jobs
      assert_invoice_balance!(tenant.id, invoice.id, "0", "100", :unpaid)
    end

    corrected = Map.put(payload, "dimensions", %{"region" => "west"})
    assert {:ok, result} = PaymentWorkflow.process(tenant, corrected, command)
    assert_invoice_balance!(tenant.id, invoice.id, "39.99", "60.01", :partially_paid)
    version = tenant_get!(tenant.id, CanonicalVersion, result.document_version_id)
    assert {:ok, [{:ok, run}]} = Engine.run_for_canonical(version)
    assert {:ok, review} = PolicyJournalApproval.review(actor, run.journal_entry_id)
    assert review.entry.status == :draft
    assert Enum.all?(review.entry.lines, &(&1.dimensions["region"] == "west"))

    assert {:ok, %{status: :posted}} =
             PolicyJournalApproval.approve(actor, run.journal_entry_id, review.digest)
  end

  test "API payments cannot settle an invoice with an invalid reference dimension", ctx do
    invoice = invoice!(ctx, "reference-invoice")

    Ledger.create_dimension_definition!(
      %{
        tenant_id: ctx.tenant.id,
        key: "project",
        label: "Project",
        type: :reference,
        required_scopes: ["payment"]
      },
      tenant: ctx.tenant.id,
      actor: ctx.actor
    )

    payload = payment_payload(ctx, [allocation(invoice.id, "100")])

    opts = [
      actor: ctx.actor,
      actor_provenance: provenance(:api, :create, Ecto.UUID.generate()),
      quarantine?: false
    ]

    invalid = Map.put(payload, "dimensions", %{"project" => "not-a-uuid"})

    assert {:error, {:processing_failed, detail}} =
             PaymentWorkflow.process(ctx.tenant, invalid, opts)

    assert inspect(detail) =~ "invalid_dimensions"
    assert tenant_count(Payment, ctx.tenant.id) == 0
    assert_invoice_balance!(ctx.tenant.id, invoice.id, "0", "100", :unpaid)

    valid = Map.put(payload, "dimensions", %{"project" => Ecto.UUID.generate()})
    assert {:ok, _} = PaymentWorkflow.process(ctx.tenant, valid, opts)
    assert_invoice_balance!(ctx.tenant.id, invoice.id, "100", "0", :paid)
  end

  test "pending allocations apply once on confirmation", context do
    invoice = invoice!(context, "pending-application")

    payload =
      payment_payload(context, [allocation(invoice.id, "40")]) |> Map.put("status", "pending")

    assert {:ok, created} =
             PaymentWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance: provenance(:api, :create, Ecto.UUID.generate()),
               quarantine?: false
             )

    payment = tenant_get!(context.tenant.id, Payment, created.document_id)
    assert payment.status == :pending
    assert_invoice_balance!(context.tenant.id, invoice.id, "0", "100", :unpaid)
    assert payment_edges(context.tenant.id, payment.id) == []

    opts = [
      actor: context.actor,
      actor_provenance:
        provenance(:api, :complete, Ecto.UUID.generate(), target_document_id: payment.id),
      quarantine?: false
    ]

    assert {:ok, completed} = PaymentWorkflow.confirm(context.tenant, payment, opts)
    assert completed.status == :completed
    assert_invoice_balance!(context.tenant.id, invoice.id, "40", "60", :partially_paid)
    versions = tenant_count(CanonicalVersion, context.tenant.id)
    assert {:ok, _} = PaymentWorkflow.confirm(context.tenant, completed, opts)
    assert tenant_count(CanonicalVersion, context.tenant.id) == versions
    assert length(payment_edges(context.tenant.id, payment.id)) == 1
  end

  test "pre-application accepted commands retain their original effect on retry", context do
    invoice = invoice!(context, "pre-application-payment")
    key = Ecto.UUID.generate()
    command_provenance = provenance(:api, :create, key)
    source_id = Ecto.UUID.generate()

    payload =
      context
      |> payment_payload([
        Map.put(allocation(invoice.id, "100"), "allocation_id", Ecto.UUID.generate())
      ])
      |> Map.merge(%{
        "source_system" => "api",
        "source_id" => source_id,
        "payment_id" => source_id,
        "invoice_id" => invoice.id,
        "connection_id" => ConnectionDefaults.ensure_api_connection_id!(context.tenant)
      })

    assert {:ok, mutation_context} =
             ResourcePropagation.actor_context(
               :payment,
               context.actor,
               :api,
               :create,
               key,
               command_provenance
             )

    assert {:ok, mutation_event} =
             ResourcePropagation.event_context(:payment, mutation_context, payload, key)

    # Reproduce the old authenticated writer path, which accepted a Payment root
    # without the application companion. Do not alter immutable accepted evidence.
    assert {:ok, accepted} =
             PaymentWorkflow.process(context.tenant, payload,
               actor: context.actor,
               mutation_context: mutation_context,
               mutation_event: mutation_event,
               command_action: :create,
               default_connection?: false,
               quarantine?: false
             )

    command = tenant_get!(context.tenant.id, CanonicalMutation, accepted.mutation_id).command
    refute Map.has_key?(command, "application_evidence")
    assert_invoice_balance!(context.tenant.id, invoice.id, "0", "100", :unpaid)
    versions = tenant_count(CanonicalVersion, context.tenant.id)

    retry_opts = [
      actor: context.actor,
      actor_provenance: command_provenance,
      quarantine?: false
    ]

    assert {:ok, retry} = PaymentWorkflow.process(context.tenant, payload, retry_opts)
    assert retry.mutation_id == accepted.mutation_id
    assert tenant_count(CanonicalVersion, context.tenant.id) == versions
    assert payment_edges(context.tenant.id, accepted.document_id) == []
    assert_invoice_balance!(context.tenant.id, invoice.id, "0", "100", :unpaid)

    assert {:ok, _applied} =
             PaymentWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance:
                 provenance(:ui, :apply, Ecto.UUID.generate(),
                   target_document_id: accepted.document_id
                 ),
               quarantine?: false
             )

    assert_invoice_balance!(context.tenant.id, invoice.id, "100", "0", :paid)
    versions = tenant_count(CanonicalVersion, context.tenant.id)
    assert {:ok, retry} = PaymentWorkflow.process(context.tenant, payload, retry_opts)
    assert retry.mutation_id == accepted.mutation_id
    assert tenant_count(CanonicalVersion, context.tenant.id) == versions
    assert length(payment_edges(context.tenant.id, accepted.document_id)) == 1
    assert_invoice_balance!(context.tenant.id, invoice.id, "100", "0", :paid)
  end

  test "currency and valuation mismatches reject the whole batch before any accepted effect",
       context do
    assert {:ok, _} = CurrencyCapability.transition(context.tenant.id, :foreign_documents)
    usd = invoice!(context, "currency-usd")
    eur = invoice!(context, "currency-eur", "EUR")
    baseline_versions = tenant_count(CanonicalVersion, context.tenant.id)
    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))
    usd_payload = payment_payload(context, [allocation(usd.id, "100")])

    cases = [
      {Map.put(usd_payload, "currency", "EUR"), :payment_allocation_currency_mismatch},
      {payment_payload(context, [allocation(eur.id, "100")]) |> Map.put("currency", "EUR"),
       :payment_allocation_valuation_unsupported},
      {payment_payload(context, [allocation(usd.id, "40"), allocation(eur.id, "60")]),
       :payment_allocation_currency_mismatch},
      {put_in(usd_payload, ["allocations", Access.at(0), "document_amount"], "50"),
       :payment_allocation_amount_mismatch},
      {put_in(
         usd_payload,
         ["allocations", Access.at(0), "original_functional_carrying_amount"],
         "50"
       ), :payment_allocation_valuation_unsupported}
    ]

    for {payload, reason} <- cases do
      result =
        PaymentWorkflow.process(context.tenant, payload,
          actor: context.actor,
          actor_provenance: provenance(:ui, :create, Ecto.UUID.generate()),
          quarantine?: false
        )

      assert {:error, _} = result
      assert inspect(result) =~ Atom.to_string(reason)
      assert tenant_count(Payment, context.tenant.id) == 0
      assert tenant_count(DocumentEdge, context.tenant.id) == 0
      assert tenant_count(CanonicalMutation, context.tenant.id) == 0
      assert tenant_count(LedgerMutationGroup, context.tenant.id) == 0
      assert tenant_count(CanonicalVersion, context.tenant.id) == baseline_versions
      assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs
      assert_invoice_balance!(context.tenant.id, usd.id, "0", "100", :unpaid)
      assert_invoice_balance!(context.tenant.id, eur.id, "0", "100", :unpaid)
    end
  end

  test "foreign unapplied payments remain available", context do
    assert {:ok, _} = CurrencyCapability.transition(context.tenant.id, :foreign_documents)
    payload = payment_payload(context, []) |> Map.put("currency", "EUR")

    assert {:ok, result} =
             PaymentWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance: provenance(:ui, :create, Ecto.UUID.generate()),
               quarantine?: false
             )

    assert tenant_get!(context.tenant.id, Payment, result.document_id).currency == "EUR"
    assert payment_edges(context.tenant.id, result.document_id) == []
  end

  test "imported paid balances without settlement evidence are not overwritten", context do
    invoice = invoice!(context, "imported-partial-payment", "USD", "25")
    baseline_versions = tenant_count(CanonicalVersion, context.tenant.id)
    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    payload =
      context
      |> payment_payload([allocation(invoice.id, "10")])
      |> Map.put("amount", "10")

    assert {:error, reason} =
             PaymentWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance: provenance(:api, :create, Ecto.UUID.generate()),
               quarantine?: false
             )

    assert inspect(reason) =~ "payment_invoice_settlement_projection_unreconciled"
    assert_invoice_balance!(context.tenant.id, invoice.id, "25", "75", :partially_paid)
    assert tenant_count(Payment, context.tenant.id) == 0
    assert tenant_count(CanonicalMutation, context.tenant.id) == 0
    assert tenant_count(LedgerMutationGroup, context.tenant.id) == 0
    assert tenant_count(DocumentEdge, context.tenant.id) == 0
    assert tenant_count(CanonicalVersion, context.tenant.id) == baseline_versions
    assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs
  end

  defp assert_application_rejected(context, invoice_id, reason) do
    result =
      PaymentWorkflow.process(
        context.tenant,
        payment_payload(context, [allocation(invoice_id, "100")]),
        actor: context.actor,
        actor_provenance: provenance(:mcp, :create, "rejected-#{reason}-#{Ecto.UUID.generate()}"),
        atomic_payment_application?: true,
        quarantine?: false
      )

    assert inspect(result) =~ Atom.to_string(reason)
    assert match?({:error, _reason}, result)
  end

  defp provenance(surface, action, key, opts \\ []) do
    Keyword.merge(
      [
        surface: surface,
        action: action,
        idempotency_key: key,
        correlation_id: "correlation-#{key}",
        executor_id: "payment-application-test",
        executor_version: "test-v1",
        executor_digest: String.duplicate("d", 64)
      ],
      opts
    )
  end

  defp payment_payload(context, allocations) do
    %{
      "amount" => "100",
      "currency" => "USD",
      "status" => "completed",
      "customer_id" => context.customer.id,
      "deposit_to_account_id" => context.account.id,
      "occurred_at" => "2026-07-26T08:09:10Z",
      "allocations" => allocations,
      "metadata" => %{}
    }
  end

  defp create_unallocated_payment!(context, suffix) do
    key = "#{suffix}-#{Ecto.UUID.generate()}"

    assert {:ok, result} =
             PaymentWorkflow.process(context.tenant, payment_payload(context, []),
               actor: context.actor,
               actor_provenance: provenance(:ui, :create, key),
               atomic_payment_application?: true,
               quarantine?: false
             )

    tenant_get!(context.tenant.id, Payment, result.document_id)
  end

  defp allocation(invoice_id, amount) do
    %{
      "invoice_id" => invoice_id,
      "amount" => amount,
      "allocated_at" => "2026-07-26T08:09:10Z"
    }
  end

  defp customer!(tenant, source_id) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "#{source_id}-#{System.unique_integer([:positive])}",
            "name" => source_id,
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    customer
  end

  defp invoice!(context, source_id, currency \\ "USD", paid \\ "0") do
    amount_paid = Decimal.new(paid)
    balance_due = Decimal.sub(Decimal.new("100"), amount_paid)
    payment_status = if Decimal.positive?(amount_paid), do: :partially_paid, else: :unpaid

    invoice =
      Invoice
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: context.tenant.id,
        source_system: "test",
        source_id: "#{source_id}-#{System.unique_integer([:positive])}",
        document_type: "finance.invoice",
        document_number: source_id,
        customer_id: context.customer.id,
        approval_status: :approved,
        payment_status: payment_status,
        currency: currency,
        total_amount: Decimal.new("100"),
        balance_due: balance_due,
        amount_paid: amount_paid,
        document_date: ~D[2026-07-26],
        effective_date: ~D[2026-07-26],
        recorded_at: ~U[2026-07-26 08:09:10Z]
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
          "payment_status" => Atom.to_string(payment_status),
          "status" => "approved",
          "currency" => currency,
          "total_amount" => "100",
          "balance_due" => Decimal.to_string(balance_due),
          "amount_paid" => Decimal.to_string(amount_paid),
          "document_date" => "2026-07-26",
          "effective_date" => "2026-07-26",
          "issued_at" => "2026-07-26T08:09:10Z",
          "lines" => [
            %{
              "line_key" => "payment-application-line",
              "line_ref" => "payment-application-line",
              "amount" => "100",
              "description" => "Payment application test"
            }
          ]
        }
      )

    invoice
  end

  defp account_by_slot!(tenant_id, slot) do
    Account
    |> Ash.Query.for_read(:read, %{}, tenant: tenant_id)
    |> Ash.Query.filter(slot == ^slot)
    |> Ash.read_one!(tenant: tenant_id, authorize?: false)
  end

  defp payment_edges(tenant_id, payment_id) do
    Repo.with_tenant(tenant_id, fn ->
      DocumentEdge
      |> where(
        [edge],
        edge.tenant_id == ^tenant_id and edge.source_document_id == ^payment_id and
          edge.edge_type == :settles
      )
      |> order_by([edge], asc: edge.target_document_id)
      |> Repo.all()
    end)
  end

  defp assert_invoice_balance!(tenant_id, invoice_id, paid, balance, status) do
    invoice = Repo.with_tenant(tenant_id, fn -> Repo.get!(Invoice, invoice_id) end)
    assert invoice.tenant_id == tenant_id
    assert Decimal.eq?(invoice.amount_paid, Decimal.new(paid))
    assert Decimal.eq?(invoice.balance_due, Decimal.new(balance))
    assert invoice.payment_status == status
  end

  defp tenant_get!(tenant_id, resource, id) do
    Repo.with_tenant(tenant_id, fn -> Repo.get!(resource, id) end)
  end

  defp tenant_all(query, tenant_id) do
    Repo.with_tenant(tenant_id, fn -> Repo.all(query) end)
  end

  defp tenant_count(resource, tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      resource
      |> where([record], record.tenant_id == ^tenant_id)
      |> Repo.aggregate(:count, :id)
    end)
  end
end

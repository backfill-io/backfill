# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.CreditMemoApplicationTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger, Procurement}
  alias Backfill.Inbound.Finance.CreditMemoWorkflow
  alias Backfill.Provenance.Digest
  alias Backfill.Repo

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    DocumentEdge,
    LedgerMutationGroup
  }

  alias Backfill.Resources.Finance.{CreditMemo, Invoice}
  alias Backfill.TenantsFixtures
  alias Backfill.Testing.Audit
  alias Backfill.Workers.RunPoliciesWorker

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})

    customer = customer!(tenant, "credit-memo-application-customer")

    account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "credit-memo-application-revenue-#{System.unique_integer([:positive])}",
          name: "Credit Memo Application Revenue",
          type: "revenue",
          sub_type: "sales",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    %{
      actor: Actor.new(user, tenant, tenant_user),
      account: account,
      customer: customer,
      tenant: tenant,
      user: user
    }
  end

  test "application root authenticates sorted Invoice children and retry is exactly once",
       context do
    invoice1 = invoice!(context, "credit-memo-atomic-invoice-1")
    invoice2 = invoice!(context, "credit-memo-atomic-invoice-2")
    memo = credit_memo!(context, "credit-memo-atomic-root")
    key = "credit-memo-apply-#{Ecto.UUID.generate()}"
    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    allocations = %{invoice2.id => Decimal.new("40"), invoice1.id => Decimal.new("60")}

    assert {:ok, applied} =
             CreditMemoWorkflow.apply_credit(context.tenant, memo, allocations,
               actor: context.actor,
               actor_provenance: provenance(:apply, key, target_document_id: memo.id)
             )

    assert Decimal.eq?(applied.amount_applied, Decimal.new("100"))
    assert Decimal.eq?(applied.amount_remaining, Decimal.new("0"))
    assert applied.application_status == :applied

    root = application_root!(context.tenant.id, memo.id, key)
    group = tenant_get!(context.tenant.id, LedgerMutationGroup, root.mutation_group_id)

    assert group.group_kind == :ui
    assert group.initiator_id == context.user.id
    assert group.actor_id == context.user.id
    assert group.status == :committed
    assert root.group_ordinal == 1
    assert root.command["application_evidence"] == root.read_set["application_evidence"]
    assert root.command["application_evidence"]["kind"] == "credit_memo_application"

    children =
      Repo.with_tenant(context.tenant.id, fn ->
        CanonicalMutation
        |> where(
          [mutation],
          mutation.tenant_id == ^context.tenant.id and
            mutation.mutation_group_id == ^group.id and mutation.id != ^root.id
        )
        |> order_by([mutation], asc: mutation.group_ordinal)
        |> Repo.all()
      end)

    assert Enum.map(children, & &1.document_id) == Enum.sort([invoice1.id, invoice2.id])

    assert Enum.all?(children, fn child ->
             child.causation_mutation_id == root.id and child.root_mutation_id == root.id
           end)

    assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs + 3

    edges = credit_memo_edges(context.tenant.id, memo.id)
    assert Enum.map(edges, & &1.target_document_id) == Enum.sort([invoice1.id, invoice2.id])

    for edge <- edges do
      child = Enum.find(children, &(&1.document_id == edge.target_document_id))
      assert edge.metadata["application_status"] == "active"
      assert edge.metadata["credit_memo_mutation_id"] == root.id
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
    job_count = length(all_enqueued(worker: RunPoliciesWorker))

    assert {:ok, retried} =
             with_rls_role(fn ->
               Repo.clear_tenant()

               CreditMemoWorkflow.apply_credit(
                 context.tenant,
                 memo,
                 Map.new(Enum.reverse(Map.to_list(allocations))),
                 actor: context.actor,
                 actor_provenance:
                   provenance(:apply, key,
                     target_document_id: memo.id,
                     executor_version: "post-deploy-v2"
                   )
               )
             end)

    assert retried.id == memo.id
    assert tenant_count(CanonicalVersion, context.tenant.id) == version_count
    assert tenant_count(CanonicalMutation, context.tenant.id) == mutation_count
    assert tenant_count(DocumentEdge, context.tenant.id) == edge_count
    assert length(all_enqueued(worker: RunPoliciesWorker)) == job_count

    changed = Map.put(allocations, invoice2.id, Decimal.new("41"))

    assert {:error, reason} =
             CreditMemoWorkflow.apply_credit(context.tenant, memo, changed,
               actor: context.actor,
               actor_provenance: provenance(:apply, key, target_document_id: memo.id)
             )

    assert inspect(reason) =~ "group_idempotency_conflict"
  end

  test "unapply, reapply, and delete retain A-B-A history and reciprocal withdrawal evidence",
       context do
    invoice1 = invoice!(context, "credit-memo-reconcile-invoice-1")
    invoice2 = invoice!(context, "credit-memo-reconcile-invoice-2")
    memo = credit_memo!(context, "credit-memo-reconcile-root")

    assert {:ok, applied} =
             CreditMemoWorkflow.apply_credit(
               context.tenant,
               memo,
               %{invoice1.id => "60", invoice2.id => "40"},
               actor: context.actor,
               actor_provenance:
                 provenance(
                   :apply,
                   "credit-memo-reconcile-apply-#{Ecto.UUID.generate()}",
                   target_document_id: memo.id
                 )
             )

    [edge1, edge2] = credit_memo_edges(context.tenant.id, memo.id)
    removed_invoice_id = edge2.target_document_id
    removed_amount = if removed_invoice_id == invoice1.id, do: "60", else: "40"
    retained_amount = Decimal.sub(Decimal.new("100"), Decimal.new(removed_amount))

    assert {:ok, unapplied} =
             CreditMemoWorkflow.unapply_credit(
               context.tenant,
               applied,
               removed_invoice_id,
               actor: context.actor,
               actor_provenance:
                 provenance(
                   :unapply,
                   "credit-memo-reconcile-unapply-#{Ecto.UUID.generate()}",
                   target_document_id: memo.id
                 )
             )

    assert Decimal.eq?(unapplied.amount_applied, retained_amount)
    withdrawn = tenant_get!(context.tenant.id, DocumentEdge, edge2.id)
    assert withdrawn.metadata["application_status"] == "withdrawn"
    assert is_binary(withdrawn.metadata["withdrawal_mutation_id"])

    assert {:ok, reapplied} =
             CreditMemoWorkflow.apply_credit(
               context.tenant,
               unapplied,
               %{removed_invoice_id => removed_amount},
               actor: context.actor,
               actor_provenance:
                 provenance(
                   :apply,
                   "credit-memo-reconcile-reapply-#{Ecto.UUID.generate()}",
                   target_document_id: memo.id
                 )
             )

    assert tenant_get!(context.tenant.id, DocumentEdge, edge2.id).metadata["application_status"] ==
             "active"

    assert tenant_get!(context.tenant.id, DocumentEdge, edge1.id).metadata["application_status"] ==
             "active"

    assert Decimal.eq?(reapplied.amount_applied, Decimal.new("100"))

    audit = Audit.run(context.tenant, ["ledger.source_identities_unique"])

    assert [%{"status" => "passed", "actual" => %{"canonical_duplicates" => 0}}] =
             audit["checks"]

    delete_key = "credit-memo-reconcile-delete-#{Ecto.UUID.generate()}"

    assert {:ok, deleted} =
             CreditMemoWorkflow.perform_action(context.tenant, reapplied, :delete,
               actor: context.actor,
               actor_provenance: provenance(:delete, delete_key, target_document_id: memo.id)
             )

    assert deleted.id == memo.id
    assert deleted.approval_status == :void
    assert Decimal.eq?(deleted.amount_applied, Decimal.new("0"))
    assert Decimal.eq?(deleted.amount_remaining, Decimal.new("100"))

    delete_root =
      application_root!(
        context.tenant.id,
        memo.id,
        delete_key,
        "credit_memo:ui:delete"
      )

    assert tenant_get!(context.tenant.id, CanonicalVersion, delete_root.result_version_id).version_type ==
             :tombstone

    assert Enum.all?(
             credit_memo_edges(context.tenant.id, memo.id),
             &(&1.metadata["application_status"] == "withdrawn")
           )

    assert_invoice_balance!(context.tenant.id, invoice1.id, "0", "100", :unpaid)
    assert_invoice_balance!(context.tenant.id, invoice2.id, "0", "100", :unpaid)

    before_retry = tenant_count(CanonicalMutation, context.tenant.id)
    before_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    assert {:ok, retried_delete} =
             CreditMemoWorkflow.perform_action(context.tenant, reapplied, :delete,
               actor: context.actor,
               actor_provenance:
                 provenance(:delete, delete_key,
                   target_document_id: memo.id,
                   executor_version: "post-deploy-v2"
                 )
             )

    assert retried_delete.id == memo.id
    assert tenant_count(CanonicalMutation, context.tenant.id) == before_retry
    assert length(all_enqueued(worker: RunPoliciesWorker)) == before_jobs
  end

  test "faults after every companion stage roll back root, edge, Invoice child, and policy",
       context do
    invoice = invoice!(context, "credit-memo-rollback-invoice")
    memo = credit_memo!(context, "credit-memo-rollback-root")
    baseline_versions = tenant_count(CanonicalVersion, context.tenant.id)
    baseline_mutations = tenant_count(CanonicalMutation, context.tenant.id)
    baseline_edges = tenant_count(DocumentEdge, context.tenant.id)
    baseline_groups = tenant_count(LedgerMutationGroup, context.tenant.id)
    baseline_jobs = length(all_enqueued(worker: RunPoliciesWorker))

    for {label, stage} <- [
          {"after-credit-memo", :after_credit_memo},
          {"after-edge", {:after_edge, invoice.id}},
          {"after-invoice", {:after_invoice, invoice.id}}
        ] do
      result =
        CreditMemoWorkflow.apply_credit(
          context.tenant,
          memo,
          %{invoice.id => "100"},
          actor: context.actor,
          actor_provenance:
            provenance(
              :apply,
              "credit-memo-rollback-#{label}-#{Ecto.UUID.generate()}",
              target_document_id: memo.id
            ),
          credit_memo_application_fault: stage
        )

      assert {:error, {:processing_failed, detail}} = result
      assert inspect(detail) =~ "credit_memo_application_fault"
      assert tenant_count(CanonicalVersion, context.tenant.id) == baseline_versions
      assert tenant_count(CanonicalMutation, context.tenant.id) == baseline_mutations
      assert tenant_count(DocumentEdge, context.tenant.id) == baseline_edges
      assert tenant_count(LedgerMutationGroup, context.tenant.id) == baseline_groups
      assert length(all_enqueued(worker: RunPoliciesWorker)) == baseline_jobs
      assert_invoice_balance!(context.tenant.id, invoice.id, "0", "100", :unpaid)

      assert Decimal.eq?(
               tenant_get!(context.tenant.id, CreditMemo, memo.id).amount_applied,
               Decimal.new("0")
             )
    end
  end

  test "cross-customer, cross-currency, and missing Invoice dependencies fail closed", context do
    memo = credit_memo!(context, "credit-memo-authority-root")
    other_customer = customer!(context.tenant, "credit-memo-other-customer")

    other_customer_invoice =
      invoice!(
        %{context | customer: other_customer},
        "credit-memo-other-customer-invoice"
      )

    other_currency_invoice =
      invoice!(context, "credit-memo-other-currency-invoice", currency: "EUR")

    baseline_versions = tenant_count(CanonicalVersion, context.tenant.id)
    baseline_mutations = tenant_count(CanonicalMutation, context.tenant.id)
    baseline_edges = tenant_count(DocumentEdge, context.tenant.id)

    for {invoice_id, expected} <- [
          {other_customer_invoice.id, :credit_memo_invoice_customer_mismatch},
          {other_currency_invoice.id, :credit_memo_invoice_currency_mismatch},
          {Ecto.UUID.generate(), :credit_memo_invoice_dependency_missing}
        ] do
      result =
        CreditMemoWorkflow.apply_credit(
          context.tenant,
          memo,
          %{invoice_id => "100"},
          actor: context.actor,
          actor_provenance:
            provenance(
              :apply,
              "credit-memo-authority-#{expected}-#{Ecto.UUID.generate()}",
              target_document_id: memo.id
            )
        )

      assert {:error, _reason} = result
      assert inspect(result) =~ Atom.to_string(expected)
      assert tenant_count(CanonicalVersion, context.tenant.id) == baseline_versions
      assert tenant_count(CanonicalMutation, context.tenant.id) == baseline_mutations
      assert tenant_count(DocumentEdge, context.tenant.id) == baseline_edges
    end
  end

  defp credit_memo!(context, suffix) do
    key = "#{suffix}-#{Ecto.UUID.generate()}"

    payload = %{
      "document_number" => suffix,
      "customer_id" => context.customer.id,
      "status" => "open",
      "approval_status" => "approved",
      "currency" => "USD",
      "total_amount" => "100",
      "subtotal" => "100",
      "tax_amount" => "0",
      "discount_amount" => "0",
      "document_date" => "2026-07-26",
      "effective_date" => "2026-07-26",
      "issued_at" => "2026-07-26T08:09:10Z",
      "lines" => [
        %{
          "line_key" => "#{suffix}-line",
          "line_ref" => "#{suffix}-line",
          "line_type" => "product",
          "description" => "Credit memo application",
          "amount" => "100",
          "quantity" => "1",
          "unit_amount" => "100",
          "account_id" => context.account.id,
          "dimensions" => %{},
          "metadata" => %{}
        }
      ],
      "metadata" => %{}
    }

    assert {:ok, %{document_id: id}} =
             CreditMemoWorkflow.process(context.tenant, payload,
               actor: context.actor,
               actor_provenance: provenance(:create, key),
               quarantine?: false
             )

    Procurement.get_canonical_credit_memo!(id,
      tenant: context.tenant.id,
      actor: context.actor
    )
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

  defp invoice!(context, source_id, opts \\ []) do
    currency = Keyword.get(opts, :currency, "USD")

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
        payment_status: :unpaid,
        currency: currency,
        total_amount: Decimal.new("100"),
        balance_due: Decimal.new("100"),
        amount_paid: Decimal.new("0"),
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
          "payment_status" => "unpaid",
          "status" => "approved",
          "currency" => currency,
          "total_amount" => "100",
          "balance_due" => "100",
          "amount_paid" => "0",
          "document_date" => "2026-07-26",
          "effective_date" => "2026-07-26",
          "issued_at" => "2026-07-26T08:09:10Z",
          "lines" => [
            %{
              "line_key" => "#{source_id}-line",
              "line_ref" => "#{source_id}-line",
              "amount" => "100",
              "description" => "Credit memo application test"
            }
          ]
        }
      )

    invoice
  end

  defp provenance(action, key, opts \\ []) do
    Keyword.merge(
      [
        surface: :ui,
        action: action,
        idempotency_key: key,
        correlation_id: "correlation-#{key}",
        executor_id: "credit-memo-application-test",
        executor_version: "test-v1",
        executor_digest: String.duplicate("d", 64)
      ],
      opts
    )
  end

  defp application_root!(
         tenant_id,
         document_id,
         key,
         idempotency_scope \\ "credit_memo:ui:application"
       ) do
    {_scope, key_hash} =
      Digest.idempotency("#{idempotency_scope}:credit_memo", key)

    Repo.with_tenant(tenant_id, fn ->
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^tenant_id and mutation.document_id == ^document_id and
          mutation.event_idempotency_key_hash == ^key_hash
      )
      |> Repo.one!()
    end)
  end

  defp credit_memo_edges(tenant_id, credit_memo_id) do
    Repo.with_tenant(tenant_id, fn ->
      DocumentEdge
      |> where(
        [edge],
        edge.tenant_id == ^tenant_id and edge.source_document_id == ^credit_memo_id and
          edge.edge_type == :settles
      )
      |> order_by([edge], asc: edge.target_document_id)
      |> Repo.all()
    end)
  end

  defp assert_invoice_balance!(tenant_id, invoice_id, paid, balance, status) do
    invoice = tenant_get!(tenant_id, Invoice, invoice_id)
    assert invoice.tenant_id == tenant_id
    assert Decimal.eq?(invoice.amount_paid, Decimal.new(paid))
    assert Decimal.eq?(invoice.balance_due, Decimal.new(balance))
    assert invoice.payment_status == status
  end

  defp tenant_get!(tenant_id, resource, id),
    do: Repo.with_tenant(tenant_id, fn -> Repo.get!(resource, id) end)

  defp tenant_count(resource, tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      resource
      |> where([record], record.tenant_id == ^tenant_id)
      |> Repo.aggregate(:count, :id)
    end)
  end
end

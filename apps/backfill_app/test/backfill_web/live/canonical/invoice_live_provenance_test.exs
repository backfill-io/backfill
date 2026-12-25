# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceLiveProvenanceTest do
  use BackfillWeb.ConnCase
  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Provenance.HookExecutionEvidence
  alias Backfill.Repo

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    LedgerMutationGroup,
    TenantConnection
  }

  alias Backfill.TenantsFixtures
  alias Backfill.Workers.RunPoliciesWorker
  alias BackfillWeb.Api.Invoices.{Params, Payloads}
  alias BackfillWeb.ListConfigs.InvoiceListConfig

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    TenantsFixtures.create_default_chart(tenant.id)

    connection =
      Ash.create!(
        TenantConnection,
        %{
          connector: "test",
          connection_id: "invoice-live-provenance-#{Ecto.UUID.generate()}",
          label: "Invoice Live Provenance",
          enabled: true,
          config: %{}
        },
        tenant: tenant.id
      )

    %{connection: connection}
  end

  test "auto-post is one actor group with retry-stable ordered semantic occurrences", context do
    invoice = create_invoice!(context, "draft")
    other = create_invoice!(context, "draft")
    command_key = Ecto.UUID.generate()
    provenance = lifecycle_provenance(:post, command_key)

    assert {:error, :invoice_action_identity_mismatch} =
             InvoiceWorkflow.post(context.tenant, invoice,
               actor: context.conn.assigns.actor,
               actor_provenance: lifecycle_provenance(:submit, Ecto.UUID.generate())
             )

    assert {:ok, approved} =
             InvoiceWorkflow.post(context.tenant, invoice,
               actor: context.conn.assigns.actor,
               actor_provenance: provenance
             )

    assert approved.approval_status == :approved

    group =
      Repo.with_tenant(context.tenant.id, fn ->
        LedgerMutationGroup
        |> where(
          [group],
          group.tenant_id == ^context.tenant.id and
            group.correlation_id == ^command_key
        )
        |> Repo.one!()
      end)

    mutations = group_mutations(context.tenant.id, group.id)

    assert group.group_kind == :ui
    assert group.actor_id == context.user.id
    assert group.executor_id == "BackfillWeb.Canonical.InvoiceLive:post"
    assert group.status == :committed
    assert Enum.map(mutations, & &1.group_ordinal) == [1, 2]
    assert Enum.map(mutations, & &1.command["semantic_action"]) == ["submit", "approve"]
    assert Enum.all?(mutations, &(&1.document_id == invoice.id))

    assert Enum.all?(mutations, fn mutation ->
             evidence = mutation.command["hook_execution"]

             mutation.read_set["hook_execution"] == evidence and
               HookExecutionEvidence.valid_evidence?(evidence) and
               get_in(evidence, ["selection", "execution_surface"]) == "not_hook_capable" and
               evidence["executions"] == []
           end)

    version_count = document_count(CanonicalVersion, context.tenant.id, invoice.id)
    mutation_count = document_count(CanonicalMutation, context.tenant.id, invoice.id)
    policy_count = policy_job_count(context.tenant.id, invoice.id)

    # The caller retries with its original draft after the period closes.
    # Accepted events must replay even though a new write would now fail.
    Repo.with_tenant(context.tenant.id, fn ->
      query = from(t in Backfill.Resources.Tenant, where: t.id == ^context.tenant.id)
      {1, nil} = Repo.update_all(query, set: [books_closed_through: invoice.document_date])
    end)

    assert {:ok, retried} =
             InvoiceWorkflow.post(context.tenant, invoice,
               actor: context.conn.assigns.actor,
               actor_provenance: provenance
             )

    assert retried.id == approved.id
    assert document_count(CanonicalVersion, context.tenant.id, invoice.id) == version_count
    assert document_count(CanonicalMutation, context.tenant.id, invoice.id) == mutation_count
    assert policy_job_count(context.tenant.id, invoice.id) == policy_count

    assert {:error, :resource_update_target_mismatch} =
             InvoiceWorkflow.post(context.tenant, other,
               actor: context.conn.assigns.actor,
               actor_provenance: provenance
             )

    assert {:error, _identity_conflict} =
             InvoiceWorkflow.perform_action(context.tenant, approved, :delete,
               actor: context.conn.assigns.actor,
               actor_provenance: lifecycle_provenance(:delete, command_key)
             )

    assert group_mutations(context.tenant.id, group.id) == mutations
  end

  test "a post refuses a draft that changed after its caller read it", context do
    reviewed = create_invoice!(context, "draft")

    # An edit commits between the caller's read and the command.
    %{num_rows: 1} =
      Repo.with_tenant(context.tenant.id, fn ->
        Repo.query!(
          "UPDATE finance_invoices SET updated_at = updated_at + interval '1 second' WHERE id = $1",
          [Ecto.UUID.dump!(reviewed.id)]
        )
      end)

    post = fn invoice ->
      InvoiceWorkflow.post(context.tenant, invoice,
        actor: context.conn.assigns.actor,
        actor_provenance: lifecycle_provenance(:post, Ecto.UUID.generate())
      )
    end

    read = fn ->
      Finance.get_canonical_invoice!(reviewed.id,
        tenant: context.tenant.id,
        actor: context.conn.assigns.actor
      )
    end

    assert {:error, :stale_expected_base} = post.(reviewed)

    assert read.().approval_status == :draft
    assert {:ok, %{approval_status: :approved}} = post.(read.())
  end

  test "the invoice page explains a closed period and leaves the invoice unapproved", context do
    invoice = create_invoice!(context, "draft")
    date = invoice.effective_date || invoice.document_date

    close = fn cutoff ->
      %{num_rows: 1} =
        Repo.with_tenant(context.tenant.id, fn ->
          Repo.query!("UPDATE tenants SET books_closed_through = $1 WHERE id = $2", [
            cutoff,
            Ecto.UUID.dump!(context.tenant.id)
          ])
        end)
    end

    status = fn ->
      Finance.get_canonical_invoice!(invoice.id,
        tenant: context.tenant.id,
        actor: context.conn.assigns.actor
      ).approval_status
    end

    {:ok, view, _html} = live(context.conn, ~p"/invoices/#{invoice.id}")
    close.(date)
    assert render_hook(view, "submit_invoice", %{}) =~ "is closed through"
    assert status.() == :draft

    # Submitting separately stays available. Only approval reaches the ledger.
    assert {:ok, pending} =
             InvoiceWorkflow.perform_action(context.tenant, invoice, :submit,
               actor: context.conn.assigns.actor,
               actor_provenance: lifecycle_provenance(:submit, Ecto.UUID.generate())
             )

    assert pending.approval_status == :pending_approval
    {:ok, view, _html} = live(context.conn, ~p"/invoices/#{invoice.id}")
    assert render_hook(view, "approve_invoice", %{}) =~ "is closed through"
    assert status.() == :pending_approval
    assert Backfill.Quarantine.list(tenant_id: context.tenant.id) == []

    close.(Date.add(date, -1))
    render_hook(view, "approve_invoice", %{})
    assert status.() == :approved
  end

  test "auto-post refuses a draft edited after review", context do
    reviewed = create_invoice!(context, "draft")
    actor = context.conn.assigns.actor
    change_line!(context, reviewed, %{"amount" => "240.00"})
    before_post = invoice_effects(reviewed)

    assert {:error, :stale_expected_base} =
             InvoiceWorkflow.post(context.tenant, reviewed,
               actor: actor,
               actor_provenance: lifecycle_provenance(:post, Ecto.UUID.generate())
             )

    current = Finance.get_canonical_invoice!(reviewed.id, tenant: context.tenant.id, actor: actor)
    assert current.approval_status == :draft
    assert Decimal.equal?(current.total_amount, "240.00")
    assert invoice_effects(current) == before_post
  end

  test "resuming auto-post never approves an edit made after submission", context do
    reviewed = create_invoice!(context, "draft")
    actor = context.conn.assigns.actor
    command_key = Ecto.UUID.generate()
    provenance = lifecycle_provenance(:post, command_key)

    # Interrupt the combined command after its first committed event.
    assert {:ok, submitted} =
             InvoiceWorkflow.perform_action(context.tenant, reviewed, :submit,
               actor: actor,
               actor_provenance:
                 Keyword.put(provenance, :event_idempotency_key, command_key <> ":submit"),
               finalize_mutation_group?: false
             )

    assert submitted.approval_status == :pending_approval
    change_line!(context, submitted, %{"amount" => "240.00"})
    before_retry = invoice_effects(submitted)

    assert {:error, {:invoice_post_command_terminal, :partial, :stale_expected_base}} =
             InvoiceWorkflow.post(context.tenant, reviewed,
               actor: actor,
               actor_provenance: provenance
             )

    current = Finance.get_canonical_invoice!(reviewed.id, tenant: context.tenant.id, actor: actor)
    assert current.approval_status == :pending_approval
    assert Decimal.equal?(current.total_amount, "240.00")
    assert invoice_effects(current) == before_retry
  end

  test "resuming auto-post respects a new approval requirement after submission", context do
    draft = create_invoice!(context, "draft")
    actor = context.conn.assigns.actor
    key = Ecto.UUID.generate()
    provenance = lifecycle_provenance(:post, key)

    assert {:ok, submitted} =
             InvoiceWorkflow.perform_action(context.tenant, draft, :submit,
               actor: actor,
               actor_provenance:
                 Keyword.put(provenance, :event_idempotency_key, key <> ":submit"),
               finalize_mutation_group?: false
             )

    {:ok, _} =
      Backfill.Tenants.update_tenant(context.tenant, %{approval_settings: %{"invoice" => true}})

    before_retry = invoice_effects(submitted)

    assert {:error,
            {:invoice_post_command_terminal, :partial, :invoice_separate_approval_required}} =
             InvoiceWorkflow.post(context.tenant, draft,
               actor: actor,
               actor_provenance: provenance
             )

    current = Finance.get_canonical_invoice!(draft.id, tenant: context.tenant.id, actor: actor)
    assert current.approval_status == :pending_approval
    assert invoice_effects(current) == before_retry
  end

  test "posting and approving from a stale detail require review of the changed lines", context do
    for {status, event} <- [draft: "submit_invoice", pending_approval: "approve_invoice"] do
      invoice = create_invoice!(context, Atom.to_string(status))
      {:ok, view, _html} = live(context.conn, ~p"/invoices/#{invoice.id}")
      command_key = socket_assigns(view).invoice_action_command_key
      change_line!(context, invoice, %{"amount" => "240.00"})

      render_hook(view, event, %{})
      refreshed = socket_assigns(view)
      assert refreshed.selected_invoice.approval_status == status
      assert Decimal.equal?(refreshed.selected_invoice.total_amount, "240.00")
      assert [%{"amount" => amount}] = refreshed.invoice_line_items
      assert Decimal.equal?(amount, "240.00")
      assert refreshed.flash["error"] =~ "Invoice changed"
      refute refreshed.invoice_action_command_key == command_key

      render_hook(view, event, %{})
      assert socket_assigns(view).selected_invoice.approval_status == :approved
    end
  end

  test "a separate submission refreshes changed lines even when the total is unchanged",
       context do
    {:ok, _} =
      Backfill.Tenants.update_tenant(context.tenant, %{approval_settings: %{"invoice" => true}})

    invoice = create_invoice!(context, "draft")
    {:ok, view, html} = live(context.conn, ~p"/invoices/#{invoice.id}")
    assert html =~ "Submit Invoice"
    change_line!(context, invoice, %{"description" => "Revised service"})

    render_hook(view, "submit_invoice", %{})
    refreshed = socket_assigns(view)
    assert refreshed.selected_invoice.approval_status == :draft
    assert [%{"description" => "Revised service"}] = refreshed.invoice_line_items
    assert refreshed.flash["error"] =~ "Invoice changed"

    render_hook(view, "submit_invoice", %{})
    assert socket_assigns(view).selected_invoice.approval_status == :pending_approval
    render_hook(view, "approve_invoice", %{})
    assert socket_assigns(view).selected_invoice.approval_status == :approved
  end

  test "partial auto-post refreshes stale detail state and rotates into a usable approve command",
       context do
    invoice = create_invoice!(context, "draft")
    {:ok, view, _html} = live(context.conn, ~p"/invoices/#{invoice.id}")
    command_key = socket_assigns(view).invoice_action_command_key
    {:ok, enqueue_count} = Agent.start_link(fn -> 0 end)

    enqueue_fun = fn version, tenant_id ->
      case Agent.get_and_update(enqueue_count, fn count -> {count, count + 1} end) do
        0 -> RunPoliciesWorker.enqueue(version, tenant_id)
        _later -> {:error, :injected_approve_enqueue_failure}
      end
    end

    assert {:error, _approve_failure} =
             InvoiceWorkflow.post(context.tenant, invoice,
               actor: context.conn.assigns.actor,
               actor_provenance: lifecycle_provenance(:post, command_key),
               policy_enqueue_fun: enqueue_fun
             )

    group =
      Repo.with_tenant(context.tenant.id, fn ->
        LedgerMutationGroup
        |> where(
          [group],
          group.tenant_id == ^context.tenant.id and
            group.correlation_id == ^command_key
        )
        |> Repo.one!()
      end)

    assert group.status == :partial

    assert Finance.get_canonical_invoice!(
             invoice.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).approval_status == :pending_approval

    html = render_hook(view, "submit_invoice", %{})
    refreshed = socket_assigns(view)

    assert html =~ "Approve"
    assert refreshed.selected_invoice.approval_status == :pending_approval
    refute refreshed.invoice_action_command_key == command_key

    render_hook(view, "approve_invoice", %{})

    assert socket_assigns(view).selected_invoice.approval_status == :approved
  end

  test "bulk commands use one group, deterministic target identity, partial finalization, and conflicts",
       context do
    first = create_invoice!(context, "approved")
    second = create_invoice!(context, "approved")
    command_key = Ecto.UUID.generate()

    assert {:ok, summary} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [second, first],
               :mark_paid,
               actor: context.conn.assigns.actor,
               actor_provenance: bulk_provenance(:bulk_mark_paid, command_key)
             )

    expected_ids = Enum.sort([first.id, second.id])
    assert summary.success_count == 2
    assert summary.failure_count == 0
    assert summary.group_status == :committed
    assert Enum.map(summary.results, & &1.target_id) == expected_ids
    assert Enum.map(summary.results, & &1.target_ordinal) == [1, 2]

    group =
      Repo.with_tenant(context.tenant.id, fn ->
        Repo.get!(LedgerMutationGroup, summary.group_id)
      end)

    mutations = group_mutations(context.tenant.id, group.id)

    assert group.actor_id == context.user.id
    assert group.executor_id == "BackfillWeb.Canonical.InvoiceLive:bulk_mark_paid"
    assert group.status == :committed
    assert Enum.map(mutations, & &1.document_id) == expected_ids
    assert Enum.map(mutations, & &1.group_ordinal) == [1, 2]
    assert Enum.all?(mutations, &(&1.command["semantic_action"] == "mark_paid"))

    version_counts =
      Map.new(expected_ids, fn id ->
        {id, document_count(CanonicalVersion, context.tenant.id, id)}
      end)

    policy_count =
      Enum.sum(Enum.map(expected_ids, &policy_job_count(context.tenant.id, &1)))

    assert {:ok, retry} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [first, second],
               :mark_paid,
               actor: context.conn.assigns.actor,
               actor_provenance: bulk_provenance(:bulk_mark_paid, command_key)
             )

    assert retry.group_id == group.id
    assert group_mutations(context.tenant.id, group.id) == mutations

    for id <- expected_ids do
      assert document_count(CanonicalVersion, context.tenant.id, id) == version_counts[id]
    end

    assert Enum.sum(Enum.map(expected_ids, &policy_job_count(context.tenant.id, &1))) ==
             policy_count

    assert {:error, :invoice_bulk_command_identity_mismatch} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [first],
               :mark_paid,
               actor: context.conn.assigns.actor,
               actor_provenance: bulk_provenance(:bulk_mark_paid, command_key)
             )

    assert {:error, :invoice_bulk_command_identity_mismatch} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [first, second],
               :void,
               actor: context.conn.assigns.actor,
               actor_provenance: bulk_provenance(:bulk_void, command_key)
             )

    duplicate_key = Ecto.UUID.generate()

    assert {:error, :invoice_bulk_selection_duplicate} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [first, first],
               :void,
               actor: context.conn.assigns.actor,
               actor_provenance: bulk_provenance(:bulk_void, duplicate_key)
             )

    valid = create_invoice!(context, "approved")
    unauthorized = %{valid | id: Ecto.UUID.generate()}
    wrong_tenant = %{valid | id: Ecto.UUID.generate(), tenant_id: Ecto.UUID.generate()}
    partial_key = Ecto.UUID.generate()
    partial_provenance = bulk_provenance(:bulk_void, partial_key)

    assert {:ok, partial} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [wrong_tenant, unauthorized, valid],
               :void,
               actor: context.conn.assigns.actor,
               actor_provenance: partial_provenance
             )

    assert partial.success_count == 1
    assert partial.failure_count == 2
    assert partial.group_status == :partial

    assert Repo.with_tenant(context.tenant.id, fn ->
             Repo.get!(LedgerMutationGroup, partial.group_id)
           end).status == :partial

    assert length(group_mutations(context.tenant.id, partial.group_id)) == 1

    assert {:ok, partial_retry} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [valid, wrong_tenant, unauthorized],
               :void,
               actor: context.conn.assigns.actor,
               actor_provenance: partial_provenance
             )

    assert partial_retry.group_id == partial.group_id
    assert partial_retry.group_status == :partial
    assert length(group_mutations(context.tenant.id, partial.group_id)) == 1

    locator_target = create_invoice!(context, "approved")
    locator_selection = [%{locator_target | source_id: "forged-source"}]
    failed_key = Ecto.UUID.generate()
    failed_provenance = bulk_provenance(:bulk_void, failed_key)

    assert {:ok,
            %{
              success_count: 0,
              failure_count: 1,
              group_id: failed_group_id,
              group_status: :failed
            }} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               locator_selection,
               :void,
               actor: context.conn.assigns.actor,
               actor_provenance: failed_provenance
             )

    assert Repo.with_tenant(context.tenant.id, fn ->
             Repo.get!(LedgerMutationGroup, failed_group_id)
           end).status == :failed

    assert group_mutations(context.tenant.id, failed_group_id) == []

    assert {:ok, failed_retry} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               locator_selection,
               :void,
               actor: context.conn.assigns.actor,
               actor_provenance: failed_provenance
             )

    assert failed_retry.group_id == failed_group_id
    assert failed_retry.group_status == :failed
    assert failed_retry.success_count == 0
    assert group_mutations(context.tenant.id, failed_group_id) == []

    assert Finance.get_canonical_invoice!(
             locator_target.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).approval_status == :approved

    rollback_target = create_invoice!(context, "approved")

    rollback_version_count =
      document_count(CanonicalVersion, context.tenant.id, rollback_target.id)

    rollback_mutation_count =
      document_count(CanonicalMutation, context.tenant.id, rollback_target.id)

    assert {:ok, rollback} =
             InvoiceWorkflow.perform_bulk_action(
               context.tenant,
               [rollback_target],
               :mark_paid,
               actor: context.conn.assigns.actor,
               actor_provenance: bulk_provenance(:bulk_mark_paid, Ecto.UUID.generate()),
               policy_enqueue_fun: fn _version, _tenant_id -> {:error, :injected_failure} end
             )

    assert rollback.success_count == 0
    assert rollback.failure_count == 1
    assert rollback.group_status == :failed

    assert Repo.with_tenant(context.tenant.id, fn ->
             Repo.get!(LedgerMutationGroup, rollback.group_id)
           end).status == :failed

    assert group_mutations(context.tenant.id, rollback.group_id) == []

    rolled_back =
      Finance.get_canonical_invoice!(
        rollback_target.id,
        tenant: context.tenant.id,
        actor: context.conn.assigns.actor
      )

    refute rolled_back.payment_status == :paid

    assert document_count(CanonicalVersion, context.tenant.id, rollback_target.id) ==
             rollback_version_count

    assert document_count(CanonicalMutation, context.tenant.id, rollback_target.id) ==
             rollback_mutation_count
  end

  test "LiveView lifecycle ignores forged event authority and exposes only enabled bulk actions",
       context do
    selected = create_invoice!(context, "draft")
    decoy = create_invoice!(context, "draft")

    assert Enum.map(InvoiceListConfig.bulk_actions(), & &1.id) == ["mark_paid", "void"]

    {:ok, view, _html} = live(context.conn, ~p"/invoices/#{selected.id}")
    assigns = socket_assigns(view)

    assert {:ok, _uuid} = Ecto.UUID.cast(assigns.invoice_action_command_key)
    assert {:ok, _uuid} = Ecto.UUID.cast(assigns.invoice_bulk_command_key)

    command_key = assigns.invoice_action_command_key

    render_hook(view, "submit_invoice", %{
      "id" => decoy.id,
      "actor_id" => Ecto.UUID.generate(),
      "action" => "delete",
      "target_document_id" => decoy.id
    })

    group =
      Repo.with_tenant(context.tenant.id, fn ->
        LedgerMutationGroup
        |> where(
          [group],
          group.tenant_id == ^context.tenant.id and
            group.correlation_id == ^command_key
        )
        |> Repo.one!()
      end)

    mutations = group_mutations(context.tenant.id, group.id)

    assert group.actor_id == context.user.id

    assert group.executor_id in [
             "BackfillWeb.Canonical.InvoiceLive:submit",
             "BackfillWeb.Canonical.InvoiceLive:post"
           ]

    assert Enum.all?(mutations, &(&1.document_id == selected.id))

    refute Finance.get_canonical_invoice!(
             selected.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).approval_status == :draft

    assert Finance.get_canonical_invoice!(
             decoy.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).approval_status == :draft

    refute socket_assigns(view).invoice_action_command_key == command_key
  end

  test "LiveView bulk events report partial and failed outcomes, rotate cancel identity, and confirm void",
       context do
    valid = create_invoice!(context, "approved")
    unpaid = create_invoice!(context, "approved")

    missing_head =
      Backfill.FinanceFixtures.create_canonical_invoice!(
        %{
          tenant_id: context.tenant.id,
          connection_id: context.connection.id,
          source_system: "test",
          source_id: "invoice-live-missing-head-#{Ecto.UUID.generate()}",
          document_type: "finance.invoice",
          document_number: "INV-MISSING-HEAD",
          approval_status: :approved,
          payment_status: :unpaid,
          currency: "USD",
          total_amount: Decimal.new("100.00"),
          document_date: ~D[2026-07-24],
          effective_date: ~D[2026-07-24],
          recorded_at: ~U[2026-07-24 12:00:00Z]
        },
        tenant: context.tenant.id
      )

    {:ok, view, _html} = live(context.conn, ~p"/invoices/#{valid.id}")

    render_hook(view, "toggle_select", %{"id" => valid.id})
    render_hook(view, "toggle_select", %{"id" => missing_head.id})

    first_command_key = socket_assigns(view).invoice_bulk_command_key

    partial_html = render_hook(view, "bulk_action:mark_paid", %{})
    partial_assigns = socket_assigns(view)

    assert partial_html =~ "Marked 1 invoice(s) as paid; 1 failed"
    refute partial_assigns.invoice_bulk_command_key == first_command_key

    assert Finance.get_canonical_invoice!(
             valid.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).payment_status == :paid

    refute Finance.get_canonical_invoice!(
             missing_head.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).payment_status == :paid

    render_hook(view, "toggle_select", %{"id" => missing_head.id})
    failed_command_key = partial_assigns.invoice_bulk_command_key
    failed_html = render_hook(view, "bulk_action:mark_paid", %{})

    assert failed_html =~ "No selected invoices were updated"
    refute socket_assigns(view).invoice_bulk_command_key == failed_command_key

    render_hook(view, "toggle_select", %{"id" => unpaid.id})
    cancel_command_key = socket_assigns(view).invoice_bulk_command_key
    render_hook(view, "bulk_action:void", %{})

    assert socket_assigns(view).show_bulk_modal
    assert socket_assigns(view).invoice_bulk_command_key == cancel_command_key

    render_hook(view, "cancel_bulk_action", %{})

    refute socket_assigns(view).show_bulk_modal
    refute socket_assigns(view).invoice_bulk_command_key == cancel_command_key

    render_hook(view, "bulk_action:void", %{})
    void_html = render_hook(view, "confirm_bulk_action", %{})

    assert void_html =~ "Voided 1 invoice(s)"

    assert Finance.get_canonical_invoice!(
             unpaid.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).approval_status == :void

    assert Finance.get_canonical_invoice!(
             valid.id,
             tenant: context.tenant.id,
             actor: context.conn.assigns.actor
           ).payment_status == :paid

    assert Repo.with_tenant(context.tenant.id, fn ->
             LedgerMutationGroup
             |> where(
               [group],
               group.tenant_id == ^context.tenant.id and
                 group.executor_id == "BackfillWeb.Canonical.InvoiceLive:bulk_mark_paid" and
                 group.status == :partial
             )
             |> Repo.aggregate(:count, :id)
           end) == 1
  end

  defp create_invoice!(context, status) do
    source_id = "invoice-live-action-#{Ecto.UUID.generate()}"
    command_key = Ecto.UUID.generate()

    payload = %{
      "invoice_id" => source_id,
      "connection_id" => context.connection.id,
      "source_system" => "ui",
      "document_number" => source_id,
      "currency" => "USD",
      "total_amount" => "100.00",
      "document_date" => "2026-07-24",
      "status" => status,
      "lines" => [
        %{
          "line_key" => Ecto.UUID.generate(),
          "line_ref" => "service",
          "description" => "Provenance Invoice LiveView",
          "amount" => "100.00"
        }
      ]
    }

    assert {:ok, result} =
             InvoiceWorkflow.process(context.tenant, payload,
               actor: context.conn.assigns.actor,
               actor_provenance: [
                 surface: :ui,
                 action: :create,
                 idempotency_key: command_key,
                 correlation_id: command_key,
                 executor_id: "InvoiceLiveProvenanceTest:create"
               ]
             )

    Finance.get_canonical_invoice!(result.document_id,
      tenant: context.tenant.id,
      actor: context.conn.assigns.actor
    )
  end

  defp invoice_effects(invoice) do
    %{
      mutations: document_count(CanonicalMutation, invoice.tenant_id, invoice.id),
      versions: document_count(CanonicalVersion, invoice.tenant_id, invoice.id),
      policy_jobs: policy_job_count(invoice.tenant_id, invoice.id)
    }
  end

  defp change_line!(context, invoice, changes) do
    actor = context.conn.assigns.actor
    latest = Payloads.fetch_latest_payload(invoice.id, context.tenant.id, actor)
    [line] = latest["lines"]
    updated = Map.merge(line, changes)
    attrs = %{"total_amount" => updated["amount"], "lines" => [updated]}
    payload = Params.normalize_update_payload(invoice, latest, attrs)
    key = Ecto.UUID.generate()

    assert {:ok, _} =
             InvoiceWorkflow.process(context.tenant, payload,
               actor: actor,
               actor_provenance: [
                 surface: :ui,
                 action: :update,
                 target_document_id: invoice.id,
                 idempotency_key: key,
                 correlation_id: key,
                 executor_id: "InvoiceLiveProvenanceTest:update"
               ]
             )
  end

  defp lifecycle_provenance(action, command_key) do
    [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      idempotency_scope: "invoice:ui:lifecycle",
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.InvoiceLive:#{action}"
    ]
  end

  defp bulk_provenance(action, command_key) do
    [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      idempotency_scope: "invoice:ui:bulk",
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.InvoiceLive:#{action}"
    ]
  end

  defp group_mutations(tenant_id, group_id) do
    Repo.with_tenant(tenant_id, fn ->
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^tenant_id and mutation.mutation_group_id == ^group_id
      )
      |> order_by([mutation], asc: mutation.group_ordinal)
      |> Repo.all()
    end)
  end

  defp document_count(resource, tenant_id, document_id) do
    Repo.with_tenant(tenant_id, fn ->
      resource
      |> where(
        [record],
        record.tenant_id == ^tenant_id and record.document_id == ^document_id
      )
      |> Repo.aggregate(:count, :id)
    end)
  end

  defp policy_job_count(tenant_id, document_id) do
    version_ids =
      Repo.with_tenant(tenant_id, fn ->
        CanonicalVersion
        |> where(
          [version],
          version.tenant_id == ^tenant_id and version.document_id == ^document_id
        )
        |> select([version], version.id)
        |> Repo.all()
        |> MapSet.new()
      end)

    Enum.count(
      all_enqueued(worker: Backfill.Workers.RunPoliciesWorker),
      &MapSet.member?(version_ids, &1.args["version_id"])
    )
  end

  defp socket_assigns(view), do: :sys.get_state(view.pid).socket.assigns
end

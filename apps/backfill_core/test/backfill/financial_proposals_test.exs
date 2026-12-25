# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposalsTest do
  use Backfill.DataCase, async: false

  @moduletag sandbox_isolation: "REPEATABLE READ"

  alias Backfill.{AccountsFixtures, Actor, FinancialProposals, TenantsFixtures, UserManagement}
  alias Backfill.Domains.{Finance, Inbox, Ledger}
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Inbox.TaskResolution
  alias Backfill.Resources.Finance.Proposal

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {_, _, _, actor} = AccountsFixtures.member_fixture(%{tenant: tenant})
    opts = [tenant: tenant.id, actor: actor]
    [cash] = Ledger.get_account_by_slot!("cash", opts)
    invoice_id = open_invoice!(actor, opts)

    input = %{
      "invoice_id" => invoice_id,
      "amount" => "40",
      "currency" => "USD",
      "payment_date" => "2026-09-16",
      "deposit_account_id" => cash.id
    }

    %{actor: actor, input: input, opts: opts}
  end

  test "manual submission without chat creates one review and leaves the invoice unpaid", ctx do
    refute ctx.actor.tenant.assistant_enabled
    key = Ecto.UUID.generate()

    assert {:ok, %Proposal{origin: :manual, kind: :payment, status: :draft} = draft} =
             submit(ctx.actor, ctx.input, key)

    assert draft.proposed_by_id == ctx.actor.user.id
    assert is_nil(draft.approved_by_id)
    assert is_nil(draft.conversation_id)
    assert is_nil(draft.message_id)
    assert {:ok, retry} = submit(ctx.actor, ctx.input, key)
    assert retry.id == draft.id
    assert retry.result["task_id"] == draft.result["task_id"]

    assert {:error, :idempotency_conflict} =
             submit(ctx.actor, Map.put(ctx.input, "amount", "41"), key)

    assert [task] = Inbox.list_tasks_by_type!(:payment_review, ctx.opts)
    assert task.id == draft.result["task_id"]
    assert task.source_id == draft.id
    assert task.status == :open
    assert {:error, _} = Inbox.resolve_task(task, %{}, ctx.opts)
    assert [] == Finance.list_canonical_payments!(ctx.opts)
    invoice = Finance.get_canonical_invoice!(ctx.input["invoice_id"], ctx.opts)
    assert Decimal.equal?(invoice.balance_due, "100")
  end

  test "incomplete and invalid requests do not leave a task or a proposal", ctx do
    assert {:error, :idempotency_key_required} =
             FinancialProposals.submit(ctx.actor, :record_payment, ctx.input, [])

    for invalid <- [
          Map.delete(ctx.input, "invoice_id"),
          Map.put(ctx.input, "amount", 40),
          Map.put(ctx.input, "amount", "101"),
          Map.put(ctx.input, "status", "completed")
        ] do
      assert {:error, :invalid_payment} = submit(ctx.actor, invalid)
    end

    assert Finance.list_proposals!(ctx.opts) == []
    assert Inbox.list_tasks_by_type!(:payment_review, ctx.opts) == []
  end

  test "a second member can review and record the exact payment once", ctx do
    {:ok, draft} = submit(ctx.actor, ctx.input)
    {_, _, _, reviewer} = AccountsFixtures.member_fixture(%{tenant: ctx.actor.tenant})
    assert {:ok, review} = FinancialProposals.get(reviewer, draft.id)
    assert review.payload == ctx.input

    assert {:ok, recorded} = FinancialProposals.approve(reviewer, draft.id, review.digest)
    assert recorded.status == :complete
    assert recorded.proposed_by_id == ctx.actor.user.id
    assert recorded.approved_by_id == reviewer.user.id
    assert {:ok, retry} = FinancialProposals.approve(reviewer, draft.id, review.digest)
    assert retry.result == recorded.result

    assert [payment] = Finance.list_canonical_payments!(ctx.opts)
    assert payment.id == recorded.result["document_id"]
    assert payment.invoice_id == ctx.input["invoice_id"]
    assert payment.deposit_account_id == ctx.input["deposit_account_id"]
    assert Decimal.equal?(payment.amount, "40")
    invoice = Finance.get_canonical_invoice!(payment.invoice_id, ctx.opts)
    assert Decimal.equal?(invoice.balance_due, "60")
    task = Inbox.get_task!(draft.result["task_id"], ctx.opts)
    assert task.status == :resolved
    assert task.resolved_by_id == reviewer.user.id
    assert {:error, _} = FinancialProposals.dismiss(reviewer, draft.id)
  end

  test "a receipt predating the invoice cannot be staged or approved from a saved draft", ctx do
    early = %{ctx.input | "payment_date" => "2026-08-31"}
    assert {:error, :invalid_payment} = submit(ctx.actor, early)

    # Simulate a draft saved before intake enforced the invoice date.
    {:ok, draft} = submit(ctx.actor, ctx.input)
    digest = FinancialProposals.digest(early)
    Finance.update_proposal!(draft, %{payload: early, digest: digest}, ctx.opts)

    assert {:error, :invalid_payment} = FinancialProposals.approve(ctx.actor, draft.id, digest)
    assert Finance.list_canonical_payments!(ctx.opts) == []
    assert Inbox.get_task!(draft.result["task_id"], ctx.opts).status == :open
  end

  test "approval rejects a stale digest or a changed invoice balance", ctx do
    {:ok, draft} = submit(ctx.actor, ctx.input)
    assert {:error, :stale_proposal} = FinancialProposals.approve(ctx.actor, draft.id, "wrong")
    assert [] == Finance.list_canonical_payments!(ctx.opts)

    {:ok, other} = submit(ctx.actor, Map.put(ctx.input, "amount", "20"))
    assert {:ok, _} = FinancialProposals.approve(ctx.actor, other.id, other.digest)

    assert {:error, :stale_proposal} =
             FinancialProposals.approve(ctx.actor, draft.id, draft.digest)

    assert [payment] = Finance.list_canonical_payments!(ctx.opts)
    assert Decimal.equal?(payment.amount, "20")
    assert Inbox.get_task!(draft.result["task_id"], ctx.opts).status == :open
  end

  test "a changed stored payload cannot be approved with the original digest", ctx do
    {:ok, draft} = submit(ctx.actor, ctx.input)
    changed = Map.put(draft.payload, "amount", "60")
    Finance.update_proposal!(draft, %{payload: changed}, ctx.opts)

    assert {:error, :stale_proposal} =
             FinancialProposals.approve(ctx.actor, draft.id, draft.digest)

    assert Finance.list_canonical_payments!(ctx.opts) == []
    assert Inbox.get_task!(draft.result["task_id"], ctx.opts).status == :open
  end

  test "dismissing the proposal closes its task and prevents later approval", ctx do
    {:ok, draft} = submit(ctx.actor, ctx.input)
    assert {:ok, %{status: :dismissed}} = FinancialProposals.dismiss(ctx.actor, draft.id)
    assert Inbox.get_task!(draft.result["task_id"], ctx.opts).status == :dismissed
    assert {:error, _} = FinancialProposals.approve(ctx.actor, draft.id, draft.digest)
    assert [] == Finance.list_canonical_payments!(ctx.opts)
  end

  test "dismissing the Inbox task also dismisses the proposal", ctx do
    {:ok, draft} = submit(ctx.actor, ctx.input)
    task = Inbox.get_task!(draft.result["task_id"], ctx.opts)
    params = TaskResolution.params_for_actor(ctx.actor)

    assert {:ok, %{status: :dismissed}} = TaskResolution.dismiss(task, params, ctx.opts)
    assert {:ok, %{status: :dismissed}} = FinancialProposals.get(ctx.actor, draft.id)
    assert {:error, _} = FinancialProposals.approve(ctx.actor, draft.id, draft.digest)
    assert [] == Finance.list_canonical_payments!(ctx.opts)
  end

  test "bulk dismissal and reopening keep the same review and original command", ctx do
    key = Ecto.UUID.generate()
    {:ok, draft} = submit(ctx.actor, ctx.input, key)
    id = draft.result["task_id"]

    assert [{^id, :ok}] =
             TaskResolution.transition_selected(
               :dismiss,
               [id],
               TaskResolution.params_for_actor(ctx.actor),
               ctx.opts
             )

    assert {:ok, %{status: :dismissed}} = submit(ctx.actor, ctx.input, key)
    task = Inbox.get_task!(id, ctx.opts)
    assert {:ok, %{status: :open}} = Inbox.reopen_task(task, ctx.opts)
    assert {:ok, %{status: :draft}} = FinancialProposals.get(ctx.actor, draft.id)
    assert {:ok, recorded} = FinancialProposals.approve(ctx.actor, draft.id, draft.digest)
    assert recorded.status == :complete
    assert {:error, _} = Inbox.reopen_task(task, ctx.opts)
    assert {:ok, %{status: :complete}} = submit(ctx.actor, ctx.input, key)
  end

  test "the review checks current write permission even if the caller still has an old session",
       ctx do
    {:ok, draft} = submit(ctx.actor, ctx.input)

    {:ok, _} =
      UserManagement.update_user_role(ctx.actor.tenant_user, :viewer, actor: Actor.system())

    assert {:error, :forbidden} = FinancialProposals.approve(ctx.actor, draft.id, draft.digest)
    assert {:error, :forbidden} = FinancialProposals.dismiss(ctx.actor, draft.id)
    assert {:error, :forbidden} = submit(ctx.actor, ctx.input)
    assert Finance.list_canonical_payments!(ctx.opts) == []
  end

  test "only authenticated writers in the invoice tenant can submit or act on a proposal", ctx do
    {:ok, draft} = submit(ctx.actor, ctx.input)
    {_, _, _, outsider} = AccountsFixtures.admin_fixture()

    {_, _, _, viewer} =
      AccountsFixtures.user_with_role_fixture(:viewer, %{tenant: ctx.actor.tenant})

    client =
      Actor.for_api_client(ctx.actor.tenant,
        api_client_id: Ecto.UUID.generate(),
        scopes: ["finance:read", "finance:write"]
      )

    assert {:error, _} = FinancialProposals.get(outsider, draft.id)

    for actor <- [outsider, viewer, client] do
      assert {:error, _} = submit(actor, ctx.input)
      assert {:error, _} = FinancialProposals.approve(actor, draft.id, draft.digest)
      assert {:error, _} = FinancialProposals.dismiss(actor, draft.id)
    end

    assert {:ok, %{status: :draft}} = FinancialProposals.get(ctx.actor, draft.id)
    assert [] == Finance.list_canonical_payments!(ctx.opts)
  end

  defp submit(actor, input, key \\ Ecto.UUID.generate()) do
    FinancialProposals.submit(actor, :record_payment, input, idempotency_key: key)
  end

  defp open_invoice!(actor, opts) do
    [revenue] = Ledger.get_account_by_slot!("revenue", opts)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: actor.tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Payment customer"
          }
        },
        opts
      )

    payload = %{
      "invoice_id" => Ecto.UUID.generate(),
      "customer_id" => customer.id,
      "currency" => "USD",
      "status" => "open",
      "total_amount" => "100",
      "balance_due" => "100",
      "issued_at" => "2026-09-01T00:00:00Z",
      "lines" => [
        %{
          "line_key" => "consulting",
          "line_type" => "service",
          "description" => "Consulting",
          "amount" => "100",
          "account_id" => revenue.id
        }
      ]
    }

    {:ok, result} =
      InvoiceWorkflow.process(actor.tenant, payload,
        actor: actor,
        actor_provenance: [
          surface: :ui,
          action: :create,
          idempotency_key: Ecto.UUID.generate(),
          executor_id: "FinancialProposalsTest"
        ],
        reactor_async?: false,
        quarantine?: false,
        workflow_tracking?: false
      )

    result.document_id
  end
end

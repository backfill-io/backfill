# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.DocumentRejectionConcurrencyTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Backfill.Repo

  import Backfill.Test.LockContention, only: [blocked_task: 1]

  alias Backfill.{Actor, FinanceFixtures, Repo, TenantsFixtures}
  alias Backfill.Domains.Procurement
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.PurchaseOrder
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.AuditLogWorker
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = TenantsFixtures.tenant_fixture()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> TenantsFixtures.delete_committed_tenant!(tenant.id) end)
    end)

    actor = Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write"])
    opts = [tenant: tenant.id, actor: actor, authorize?: true]

    purchase_order =
      FinanceFixtures.create_purchase_order!(
        %{
          tenant_id: tenant.id,
          currency: "USD",
          total_amount: Decimal.new("50.00"),
          issued_at: ~U[2026-12-01 00:00:00Z]
        },
        opts
      )

    %{draft: purchase_order, opts: opts}
  end

  test "a stale submission waits for approval and preserves the decision and its effects", ctx do
    {:ok, {approved, retry}} =
      Repo.transaction(fn ->
        approved =
          Procurement.approve_purchase_order!(ctx.draft, %{approved_by: "reviewer"}, ctx.opts)

        retry = blocked_task(fn -> Procurement.submit_purchase_order(ctx.draft, ctx.opts) end)
        {approved, retry}
      end)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Task.await(retry, 10_000)

    saved = Procurement.get_canonical_purchase_order!(ctx.draft.id, ctx.opts)
    assert saved.approval_status == :approved
    assert saved.approved_by == "reviewer"
    assert saved.approved_at == approved.approved_at
    assert is_nil(saved.submitted_at)
    assert TenantRecords.count(saved.tenant_id, CanonicalVersion) == 1

    refute_enqueued(
      worker: AuditLogWorker,
      args: %{action: "purchase_order.submit_for_approval", resource_id: saved.id}
    )
  end

  test "a rejection waits for an approval and preserves the approved version", ctx do
    ctx = submit(ctx)

    {:ok, rejection} =
      Repo.transaction(fn ->
        assert {:ok, %{approval_status: :approved}} = approve(ctx)
        blocked_task(fn -> Procurement.reject_purchase_order(ctx.pending, ctx.opts) end)
      end)

    assert {:error, %Ash.Error.Invalid{errors: errors}} = Task.await(rejection, 10_000)

    assert [
             %{
               field: :approval_status,
               message: "can only reject pending purchase orders, got: approved"
             }
           ] = errors

    assert %{approval_status: :approved} = Ash.get!(PurchaseOrder, ctx.pending.id, ctx.opts)
    assert TenantRecords.count(ctx.pending.tenant_id, CanonicalVersion) == 1

    refute_enqueued(
      worker: AuditLogWorker,
      args: %{action: "purchase_order.reject", resource_id: ctx.pending.id}
    )
  end

  test "an approval waits for a rejection and leaves the rejected document unversioned", ctx do
    ctx = submit(ctx)

    {:ok, approval} =
      Repo.transaction(fn ->
        assert {:ok, %{approval_status: :rejected}} =
                 Procurement.reject_purchase_order(ctx.pending, ctx.opts)

        blocked_task(fn -> approve(ctx) end)
      end)

    assert {:error, %Ash.Error.Invalid{errors: errors}} = Task.await(approval, 10_000)
    assert Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

    assert %{approval_status: :rejected, approved_at: nil} =
             Ash.get!(PurchaseOrder, ctx.pending.id, ctx.opts)

    assert TenantRecords.count(ctx.pending.tenant_id, CanonicalVersion) == 0

    refute_enqueued(
      worker: AuditLogWorker,
      args: %{action: "purchase_order.approve", resource_id: ctx.pending.id}
    )
  end

  defp submit(ctx),
    do: Map.put(ctx, :pending, Procurement.submit_purchase_order!(ctx.draft, ctx.opts))

  defp approve(ctx),
    do: Procurement.approve_purchase_order(ctx.pending, %{approved_by: "reviewer"}, ctx.opts)
end

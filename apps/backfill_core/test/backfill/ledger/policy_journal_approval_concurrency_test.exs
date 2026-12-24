# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PolicyJournalApprovalConcurrencyTest do
  use ExUnit.Case, async: false

  alias Backfill.{AccountsFixtures, Repo, TenantsFixtures}
  alias Backfill.Ledger.PolicyJournalApproval, as: Approval
  alias Backfill.Policies.Transition
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Test.{LockContention, PolicyJournalFixtures, TenantRecords}
  alias Ecto.Adapters.SQL.Sandbox

  @tag :production_shaped
  test "two human reviewers cannot post the same receipt or overwrite its approval" do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    tenant =
      TenantsFixtures.tenant_fixture(with_default_chart: true, posting_mode: :require_approval)

    {first, _, _, reviewer} = AccountsFixtures.member_fixture(%{tenant: tenant})
    {second, _, _, other} = AccountsFixtures.admin_fixture(%{tenant: tenant})

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        TenantsFixtures.delete_committed_tenant!(tenant.id)
        Repo.delete!(first)
        Repo.delete!(second)
      end)
    end)

    draft = PolicyJournalFixtures.payment_draft!(tenant)
    assert {:ok, a} = Approval.review(reviewer, draft.id)
    assert {:ok, b} = Approval.review(other, draft.id)

    waiting =
      Transition.with_document_lock(tenant.id, draft.canonical_document_id, fn ->
        waiting =
          LockContention.blocked_task(fn -> Approval.approve(other, draft.id, b.digest) end)

        assert {:ok, _} = Approval.approve(reviewer, draft.id, a.digest)
        waiting
      end)

    assert {:error, :stale_review} = Task.await(waiting, 10_000)
    assert [posted] = TenantRecords.all(tenant.id, JournalEntry)
    assert posted.status == :posted
    assert posted.metadata["policy_approval"]["user_id"] == first.id
  end
end

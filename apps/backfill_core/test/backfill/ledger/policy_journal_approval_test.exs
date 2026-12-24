# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PolicyJournalApprovalTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, Actor, Tenants, TenantsFixtures}
  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.PolicyJournalApproval, as: Approval
  alias Backfill.Resources.Finance.{JournalEntry, JournalEntryLine}
  alias Backfill.Resources.PolicyRun
  alias Backfill.Test.{PolicyJournalFixtures, TenantRecords}

  @moduletag sandbox_isolation: "REPEATABLE READ"

  setup do
    tenant =
      TenantsFixtures.tenant_fixture(with_default_chart: true, posting_mode: :require_approval)

    {_, _, _, actor} = AccountsFixtures.user_with_role_fixture(:accountant, %{tenant: tenant})
    payload = PolicyJournalFixtures.payment_payload!(tenant)
    draft = PolicyJournalFixtures.generate!(payload, tenant)
    {:ok, review} = Approval.review(actor, draft.id)
    %{tenant: tenant, actor: actor, payload: payload, draft: draft, review: review}
  end

  test "approval records the reviewer, preserves the policy lines and cannot be replayed", ctx do
    assert {:ok, posted} = approve(ctx)
    assert posted.status == :posted
    assert posted.approval_status == :approved

    assert posted.metadata["policy_approval"] == %{
             "user_id" => ctx.actor.user.id,
             "review_digest" => ctx.review.digest
           }

    assert posted.lineage_key == "policy_run:#{ctx.draft.policy_id}"
    assert posted.canonical_document_version_id == ctx.draft.canonical_document_version_id
    assert Enum.map(posted.lines, & &1.id) == Enum.map(ctx.review.entry.lines, & &1.id)
    assert {:error, :stale_review} = approve(ctx)
    assert TenantRecords.count(ctx.tenant.id, JournalEntry) == 1
    assert TenantRecords.count(ctx.tenant.id, JournalEntryLine) == 2
  end

  test "a digest is specific to the active reviewer and company", ctx do
    {_, _, _, outsider} = AccountsFixtures.admin_fixture()
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    {_, _, _, viewer} = AccountsFixtures.user_with_role_fixture(:viewer, %{tenant: ctx.tenant})

    client =
      Actor.for_api_client(ctx.tenant,
        api_client_id: Ecto.UUID.generate(),
        scopes: ["finance:write", "ledger:write"]
      )

    for actor <- [
          nil,
          Actor.system(),
          client,
          viewer,
          %{ctx.actor | impersonator: other.user},
          %{ctx.actor | scopes: ["ledger:write"]}
        ] do
      assert {:error, :forbidden} = Approval.review(actor, ctx.draft.id)
      assert {:error, :forbidden} = Approval.approve(actor, ctx.draft.id, ctx.review.digest)
    end

    assert {:error, :not_found} = Approval.review(outsider, ctx.draft.id)
    assert {:error, :not_found} = Approval.approve(outsider, ctx.draft.id, ctx.review.digest)
    assert {:error, :stale_review} = Approval.approve(other, ctx.draft.id, ctx.review.digest)
    assert {:error, :stale_review} = Approval.approve(ctx.actor, ctx.draft.id, nil)
    assert entry(ctx, ctx.draft.id).status == :draft
  end

  test "manual journal shortcuts cannot post, edit or delete a generated draft", ctx do
    opts = [actor: ctx.actor, tenant: ctx.tenant.id, authorize?: true]
    assert {:error, _} = Ledger.post_journal_entry(ctx.draft, opts)
    assert {:error, _} = Ledger.update_draft_journal_entry(ctx.draft, %{memo: "new"}, opts)
    assert {:error, _} = Ledger.update_journal_entry_memo(ctx.draft, %{memo: "new"}, opts)
    assert {:error, _} = Ledger.delete_journal_entry(ctx.draft, opts)
    assert {:error, _} = Ash.update(ctx.draft, %{}, Keyword.put(opts, :action, :approve_policy))
    assert entry(ctx, ctx.draft.id).status == :draft
    assert TenantRecords.count(ctx.tenant.id, JournalEntryLine) == 2
  end

  test "a line-only change invalidates the review and unbalanced drafts cannot be approved",
       ctx do
    [first | _] = ctx.review.entry.lines
    modify(ctx, first, memo: "changed during review")
    assert {:error, :stale_review} = approve(ctx)
    assert {:ok, revised} = Approval.review(ctx.actor, ctx.draft.id)
    refute revised.digest == ctx.review.digest

    modify(ctx, first, debit_amount: Decimal.new("50"))
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, ctx.draft.id)
    assert {:error, :invalid_draft} = Approval.approve(ctx.actor, ctx.draft.id, revised.digest)
    assert entry(ctx, ctx.draft.id).status == :draft
  end

  test "a newer source version blocks posting before its policy worker runs", ctx do
    assert {:ok, _} =
             Reactor.run(
               Backfill.Inbound.Finance.PaymentReactor,
               %{tenant: ctx.tenant, payload: %{ctx.payload | "amount" => "80.00"}}
             )

    assert {:error, :stale_review} = approve(ctx)
    assert entry(ctx, ctx.draft.id).status == :draft
  end

  test "a correction and its exact reversal require one approval even after more revisions",
       ctx do
    assert {:ok, original} = approve(ctx)
    obsolete = generate(ctx, "90.00")
    assert {:ok, old} = Approval.review(ctx.actor, obsolete.id)
    latest = generate(ctx, "95.00")
    assert {:error, :stale_review} = Approval.approve(ctx.actor, old.reversal.id, old.digest)
    assert {:ok, pair} = Approval.review(ctx.actor, latest.id)
    assert pair.original.id == original.id
    assert pair.reversal.reverses_entry_id == original.id
    assert {:ok, from_reversal} = Approval.review(ctx.actor, pair.reversal.id)
    assert from_reversal.digest == pair.digest
    assert {:ok, posted} = Approval.approve(ctx.actor, pair.reversal.id, pair.digest)
    assert posted.id == latest.id
    assert posted.status == :posted
    assert entry(ctx, obsolete.id).status == :superseded
    assert entry(ctx, old.reversal.id).status == :superseded
    assert entry(ctx, original.id).status == :reversed
    reversal = entry(ctx, pair.reversal.id)
    assert reversal.status == :posted
    assert reversal.metadata["policy_approval"] == posted.metadata["policy_approval"]
    run = TenantRecords.get!(ctx.tenant.id, PolicyRun, original.policy_id)
    assert run.status == :reversed
    assert run.reversal_entry_id == reversal.id
    assert {:error, :stale_review} = Approval.approve(ctx.actor, latest.id, pair.digest)
  end

  test "a closed replacement rolls back the entire correction, including the original run", ctx do
    assert {:ok, original} = approve(ctx)

    earlier =
      PolicyJournalFixtures.generate!(
        %{ctx.payload | "amount" => "95.00", "occurred_at" => "2026-01-10T12:00:00Z"},
        ctx.tenant
      )

    assert {:ok, pair} = Approval.review(ctx.actor, earlier.id)
    assert pair.reversal.entry_date == ~D[2026-01-15]
    assert earlier.entry_date == ~D[2026-01-10]

    {:ok, _} =
      Tenants.set_closing_date(ctx.tenant, %{
        books_closed_through: earlier.entry_date,
        closing_date_enforcement: :hard_block
      })

    assert {:error, :period_closed} = Approval.approve(ctx.actor, earlier.id, pair.digest)
    assert entry(ctx, original.id).status == :pending_reversal
    assert entry(ctx, earlier.id).status == :draft
    assert entry(ctx, pair.reversal.id).status == :draft
    refute entry(ctx, pair.reversal.id).metadata["policy_approval"]

    assert TenantRecords.get!(ctx.tenant.id, PolicyRun, original.policy_id).status ==
             :pending_reversal
  end

  test "a balanced reversal must also offset the original reporting dimensions", ctx do
    assert {:ok, _} = approve(ctx)
    replacement = generate(ctx, "90.00")
    assert {:ok, pair} = Approval.review(ctx.actor, replacement.id)
    modify(ctx, hd(pair.reversal.lines), dimensions: %{"project" => "different"})

    assert {:error, :invalid_draft} = Approval.review(ctx.actor, replacement.id)
    assert {:error, :invalid_draft} = Approval.approve(ctx.actor, pair.reversal.id, pair.digest)
    assert entry(ctx, replacement.id).status == :draft
    assert entry(ctx, pair.reversal.id).status == :draft
  end

  test "an orphaned correction cannot be split or posted alone", ctx do
    assert {:ok, _} = approve(ctx)
    replacement = generate(ctx, "90.00")
    assert {:ok, pair} = Approval.review(ctx.actor, replacement.id)
    modify(ctx, pair.reversal, approval_set_id: nil)
    assert {:error, :invalid_draft} = Approval.approve(ctx.actor, replacement.id, pair.digest)
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, pair.reversal.id)
    modify(ctx, replacement, approval_set_id: nil)
    assert {:error, :invalid_draft} = Approval.review(ctx.actor, replacement.id)
    assert entry(ctx, replacement.id).status == :draft
    assert entry(ctx, pair.reversal.id).status == :draft
  end

  defp generate(ctx, amount),
    do: PolicyJournalFixtures.generate!(%{ctx.payload | "amount" => amount}, ctx.tenant)

  defp entry(ctx, id), do: TenantRecords.get!(ctx.tenant.id, JournalEntry, id)
  defp approve(ctx), do: Approval.approve(ctx.actor, ctx.draft.id, ctx.review.digest)

  defp modify(ctx, record, changes) do
    Repo.with_tenant(ctx.tenant.id, fn ->
      query =
        from(r in record.__struct__, where: r.id == ^record.id and r.tenant_id == ^ctx.tenant.id)

      assert {1, _} = Repo.update_all(query, set: changes)
    end)
  end
end

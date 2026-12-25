# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Privacy.ProposalDeletionTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Backfill.Test.LockContention, only: [blocked_task: 1]

  alias Backfill.{Accounts, AccountsFixtures, Repo, TenantsFixtures}
  alias Backfill.Accounts.User
  alias Backfill.FinancialProposals.Workspace
  alias Backfill.FinancialProposals.Workspace.Store.{Batch, Request}
  alias Backfill.Resources.Finance.Proposal
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    {admin, tenant, _, other} = AccountsFixtures.admin_fixture()
    {user, _, _, owner} = AccountsFixtures.member_fixture(%{tenant: tenant})

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        TenantsFixtures.delete_committed_tenant!(tenant.id)
        Repo.delete_all(from(u in User, where: u.id in ^[admin.id, user.id]))
      end)
    end)

    %{owner: owner, other: other, tenant: tenant}
  end

  test "a workspace request cannot create private records after deletion has swept the company",
       %{owner: owner, tenant: tenant} do
    creation =
      Repo.with_tenant(tenant.id, fn ->
        # Hold the deletion open after cleanup. A request on another connection
        # still sees the user and membership until this transaction commits.
        {:ok, _} = Accounts.delete_user_account(owner.user)
        blocked_task(fn -> Workspace.create(owner, %{"title" => "Late"}, "new") end)
      end)

    assert {:error, :forbidden} = Task.await(creation, 10_000)
    refute Accounts.get_user(owner.user.id)

    Repo.with_tenant(tenant.id, fn ->
      refute Repo.exists?(from(b in Batch, where: b.tenant_id == ^tenant.id))
      refute Repo.exists?(from(r in Request, where: r.tenant_id == ^tenant.id))
    end)
  end

  test "deletion waits for an in-flight draft and includes it in the private-data sweep", ctx do
    journal = %{
      "action" => "create_journal",
      "payload" => %{
        "entry_date" => "2026-01-20",
        "currency" => "USD",
        "lines" => [
          %{"account_id" => Ecto.UUID.generate(), "debit_amount" => "5.00"},
          %{"account_id" => Ecto.UUID.generate(), "credit_amount" => "5.00"}
        ]
      }
    }

    {draft_id, deletion} =
      Repo.with_tenant(ctx.tenant.id, fn ->
        {:ok, batch} = Workspace.create(ctx.owner, %{"title" => "In progress"}, "create")
        params = %{"revision" => batch.revision, "changes" => [journal]}
        {:ok, %{items: [draft]}} = Workspace.changes(ctx.owner, batch.id, params, "stage")
        {draft.id, blocked_task(fn -> Accounts.delete_user_account(ctx.owner.user) end)}
      end)

    assert {:ok, _} = Task.await(deletion, 10_000)
    Repo.with_tenant(ctx.tenant.id, fn -> refute Repo.get(Proposal, draft_id) end)
  end

  test "a request cannot change owners within the same company", ctx do
    {:ok, batch} = Workspace.create(ctx.owner, %{"title" => "Private"}, "new")

    assert_raise Ecto.ConstraintError, ~r/proposal_batch_requests_batch_id_fkey/, fn ->
      Repo.with_tenant(ctx.tenant.id, fn ->
        Repo.get_by!(Request, batch_id: batch.id)
        |> Ecto.Changeset.change(owner_id: ctx.other.user.id)
        |> Repo.update!()
      end)
    end
  end

  test "owner deletion cascades to their batches and requests only", ctx do
    {:ok, removed} = Workspace.create(ctx.owner, %{"title" => "Private"}, "new")
    {:ok, kept} = Workspace.create(ctx.other, %{"title" => "Separate"}, "new")
    Repo.delete!(ctx.owner.user)

    Repo.with_tenant(ctx.tenant.id, fn ->
      refute Repo.get(Batch, removed.id)
      refute Repo.get_by(Request, batch_id: removed.id)
      assert Repo.get(Batch, kept.id)
      assert Repo.get_by(Request, batch_id: kept.id)
    end)
  end
end

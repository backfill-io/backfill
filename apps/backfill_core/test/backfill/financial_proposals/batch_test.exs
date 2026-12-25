# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.BatchTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, Actor, FinancialProposals, UserManagement}
  alias Backfill.Domains.{Finance, Inbox}

  test "empty, malformed, duplicate and oversized selections cannot authorize a subset" do
    id = Ecto.UUID.generate()
    digest = FinancialProposals.digest(%{})
    over_limit = Enum.map(1..101, fn _ -> Ecto.UUID.generate() end)

    for ids <- [[], [id, nil], [id, "bad"], [id, id], over_limit] do
      pairs = Enum.map(ids, &{&1, digest})
      assert {:error, :invalid_selection} = FinancialProposals.preview_selected(nil, ids)
      assert {:error, :invalid_selection} = FinancialProposals.approve_selected(nil, pairs)
    end

    for pairs <- [nil, [id], [{id, ""}], [{id, digest}, :invalid]] do
      assert {:error, :invalid_selection} = FinancialProposals.approve_selected(nil, pairs)
    end
  end

  describe "review scope" do
    setup do
      {_, tenant, _, actor} = AccountsFixtures.member_fixture()

      client =
        Actor.for_api_client(tenant,
          api_client_id: Ecto.UUID.generate(),
          scopes: ["proposals:write"]
        )

      {proposal, task} = review_pair(client)

      %{
        actor: actor,
        client: client,
        task: task,
        proposal: proposal,
        opts: FinancialProposals.opts(actor)
      }
    end

    test "both steps require a current human writer in the same company", ctx do
      %{id: id, digest: digest} = ctx.proposal
      selection = [ctx.task.id]
      revisions = [{id, digest}]
      assert {:ok, [%{id: ^id}]} = FinancialProposals.preview_selected(ctx.actor, selection)

      {_, _, _, outsider} = AccountsFixtures.admin_fixture()

      assert {:error, :invalid_selection} =
               FinancialProposals.preview_selected(outsider, selection)

      assert [{^id, {:error, :invalid_proposal}}] =
               FinancialProposals.approve_selected(outsider, revisions)

      {:ok, _} =
        UserManagement.update_user_role(ctx.actor.tenant_user, :viewer, actor: Actor.system())

      for actor <- [ctx.client, ctx.actor] do
        assert {:error, :forbidden} = FinancialProposals.preview_selected(actor, selection)
        assert {:error, :forbidden} = FinancialProposals.approve_selected(actor, revisions)
      end

      assert Finance.get_proposal!(id, ctx.opts).status == :draft
      assert Inbox.get_task!(ctx.task.id, ctx.opts).status == :open
    end

    test "mismatched metadata or an outdated review digest prevents approval", ctx do
      %{id: id, digest: digest} = ctx.proposal
      stale = FinancialProposals.digest(:different_revision)

      assert [{^id, {:error, :stale_proposal}}] =
               FinancialProposals.approve_selected(ctx.actor, [{id, stale}])

      metadata = Map.put(ctx.task.metadata, "digest", stale)
      Inbox.update_task!(ctx.task, %{metadata: metadata}, ctx.opts)

      assert {:error, :invalid_selection} =
               FinancialProposals.preview_selected(ctx.actor, [ctx.task.id])

      assert [{^id, {:error, :invalid_proposal}}] =
               FinancialProposals.approve_selected(ctx.actor, [{id, digest}])

      assert Finance.get_proposal!(id, ctx.opts).status == :draft
      assert Inbox.get_task!(ctx.task.id, ctx.opts).status == :open
      assert Finance.list_canonical_payments!(ctx.opts) == []
    end
  end

  # These checks stop at the review boundary, before source file access.
  defp review_pair(client) do
    opts = FinancialProposals.opts(client)
    task_id = Ecto.UUID.generate()
    payload = %{"invoice_id" => Ecto.UUID.generate(), "amount" => "30.00", "currency" => "USD"}

    proposal =
      Finance.submit_external_proposal!(
        %{
          tenant_id: client.tenant.id,
          command_key: Ecto.UUID.generate(),
          kind: :payment,
          payload: payload,
          digest: FinancialProposals.digest(payload),
          result: %{"task_id" => task_id}
        },
        opts
      )

    task =
      Inbox.stage_proposal_task!(
        %{
          id: task_id,
          tenant_id: client.tenant.id,
          source_id: proposal.id,
          task_type: :payment_review,
          title: "Review deposit",
          metadata: %{
            "origin" => "api",
            "action" => "record_payment",
            "proposal_id" => proposal.id,
            "digest" => proposal.digest
          }
        },
        opts
      )

    {proposal, task}
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.PeriodLockConcurrencyTest do
  use ExUnit.Case, async: false

  import Backfill.Test.LockContention, only: [blocked_task: 1]

  alias Backfill.Actor
  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.PeriodLock
  alias Backfill.{Repo, Tenants, TenantsFixtures}
  alias Ecto.Adapters.SQL.Sandbox

  @cutoff ~D[2026-01-31]

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> TenantsFixtures.delete_committed_tenant!(tenant.id) end)
    end)

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    opts = [tenant: tenant.id, actor: actor]
    accounts = Ledger.list_canonical_accounts!(opts)
    cash = Enum.find(accounts, &(&1.slot == "cash"))
    revenue = Enum.find(accounts, &(&1.slot == "revenue"))

    draft =
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: @cutoff,
          memo: "Posting at the cutoff",
          lines: [
            %{tenant_id: tenant.id, line_number: 1, account_id: cash.id, debit_amount: 10},
            %{tenant_id: tenant.id, line_number: 2, account_id: revenue.id, credit_amount: 10}
          ]
        },
        opts
      )

    %{tenant: tenant, draft: draft, opts: opts}
  end

  test "a posting waits for a period close and respects the committed cutoff", ctx do
    {:ok, posting} =
      Repo.transaction(fn ->
        assert {:ok, _tenant} = close_period(ctx)
        blocked_task(fn -> Ledger.post_journal_entry(ctx.draft, ctx.opts) end)
      end)

    assert {:error, error} = Task.await(posting, 10_000)
    assert PeriodLock.period_closed?(error)
    assert %{status: :draft} = Ledger.read_one_journal_entry!(ctx.draft.id, ctx.opts)
  end

  test "a period close waits for a posting already in progress", ctx do
    {:ok, closing} =
      Repo.transaction(fn ->
        assert {:ok, %{status: :posted}} = Ledger.post_journal_entry(ctx.draft, ctx.opts)
        blocked_task(fn -> close_period(ctx) end)
      end)

    assert {:ok, %{books_closed_through: @cutoff}} = Task.await(closing, 10_000)
    assert %{status: :posted} = Ledger.read_one_journal_entry!(ctx.draft.id, ctx.opts)
  end

  defp close_period(ctx) do
    Tenants.set_closing_date(
      ctx.tenant,
      %{books_closed_through: @cutoff, closing_date_enforcement: :hard_block},
      actor: ctx.opts[:actor]
    )
  end
end

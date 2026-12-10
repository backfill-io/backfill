# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.AccountLinkTest do
  use ExUnit.Case, async: false

  alias Backfill.{Actor, Repo, TenantsFixtures}
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Stripe.FinancialConnections.AccountLink
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = TenantsFixtures.tenant_fixture()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> TenantsFixtures.delete_committed_tenant!(tenant.id) end)
    end)

    actor =
      Actor.for_api_client(tenant, scopes: ["banking:write", "banking:read", "finance:read"])

    provider = %{
      "id" => "fca_race",
      "institution_name" => "Bank",
      "display_name" => "Operating",
      "last4" => "4242",
      "subcategory" => "checking",
      "status" => "active",
      "balance" => %{"current" => %{"usd" => 100}}
    }

    callback = fn ->
      {:ok, [bank]} = AccountLink.link_accounts([provider], tenant.id, actor)
      bank
    end

    sync = fn ->
      {:ok, bank} = AccountLink.sync_account(provider, tenant.id)
      bank
    end

    %{callback: callback, sync: sync, opts: [tenant: tenant.id, actor: actor]}
  end

  for {first, second} <- [callback: :sync, sync: :callback] do
    test "#{first} followed by an overlapping #{second} persists one bank and one GL account",
         ctx do
      first = Map.fetch!(ctx, unquote(first))
      second = Map.fetch!(ctx, unquote(second))

      {:ok, {bank, contender}} =
        Repo.transaction(fn ->
          bank = first.()
          {bank, start_contender(second)}
        end)

      assert %{id: second_id, gl_account_id: second_gl} = Task.await(contender, 10_000)
      assert second_id == bank.id
      assert second_gl == bank.gl_account_id
      assert [%{id: ^second_id}] = Banking.list_bank_accounts!(ctx.opts)
      assert [%{id: ^second_gl}] = Ledger.list_canonical_accounts!(ctx.opts)
    end
  end

  defp start_contender(link) do
    parent = self()

    task =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:linking, backend})
          link.()
        end)
      end)

    assert_receive {:linking, backend}, 5_000
    assert_waiting_on_link_lock(backend, System.monotonic_time(:millisecond) + 5_000)
    task
  end

  defp assert_waiting_on_link_lock(backend, deadline) do
    query = """
    SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = $1 AND locktype = 'advisory' AND NOT granted)
      AND pg_backend_pid() = ANY(pg_blocking_pids($1))
    """

    case Repo.query!(query, [backend]).rows do
      [[true]] ->
        :ok

      [[false]] ->
        assert System.monotonic_time(:millisecond) < deadline, "linker did not wait for its peer"
        Process.sleep(10)
        assert_waiting_on_link_lock(backend, deadline)
    end
  end
end

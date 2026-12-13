# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.ExplorerAuthorizationTest do
  use ExUnit.Case, async: true

  alias Backfill.Actor
  alias Backfill.Ledger.Explorer
  alias Backfill.Search

  test "interactive reads reject unauthorized actors and skip wildcard-only searches before querying" do
    tenant_id = Ecto.UUID.generate()
    account_id = Ecto.UUID.generate()
    date = ~D[2026-12-01]
    parent = self()
    handler = make_ref()

    :telemetry.attach(
      handler,
      [:backfill, :repo, :query],
      fn _, _, _, pid ->
        if self() == pid, do: send(pid, :read_attempted)
      end,
      parent
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    actors = [
      nil,
      Actor.for_api_client(%{id: Ecto.UUID.generate()}, scopes: ["finance:read"]),
      Actor.for_api_client(%{id: tenant_id}, scopes: [])
    ]

    for actor <- actors,
        read <- [
          fn -> Explorer.entries(tenant_id, actor, %{}, 25) end,
          fn -> Explorer.with_entry_stream(tenant_id, actor, %{}, &Enum.to_list/1) end,
          fn -> Explorer.entry(tenant_id, actor, account_id, [:lines]) end,
          fn -> Explorer.trial_balance(tenant_id, actor, date, []) end,
          fn -> Explorer.transactions(tenant_id, actor, account_id, date, date, []) end,
          fn ->
            Explorer.with_transaction_stream(
              tenant_id,
              actor,
              account_id,
              date,
              date,
              [],
              &Enum.to_list/1
            )
          end,
          fn -> Explorer.balance(tenant_id, actor, account_id, date) end,
          fn -> Search.search(tenant_id, actor, "customer") end,
          fn -> Search.recent(tenant_id, actor, :customers) end,
          fn -> Search.recent(tenant_id, actor, :invoices) end
        ] do
      assert_raise Ash.Error.Forbidden, read
    end

    authorized = Actor.for_api_client(%{id: tenant_id}, scopes: ["finance:read"])

    for pattern <- ["%%", "__", ~S(\%_), "  "] do
      assert %{
               documents: [],
               entities: [],
               accounts: [],
               uploads: [],
               quarantine: [],
               policies: []
             } =
               Search.search(tenant_id, authorized, pattern)
    end

    refute_received :read_attempted
  end
end

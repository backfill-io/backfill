# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.ReconciliationLifecycleTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backfill.{AccountsFixtures, Actor}
  alias Backfill.Domains.{Banking, Ledger, Platform}
  alias Backfill.Ledger.{BalanceAdjustment, Explorer, ReconciliationOpening}
  alias Backfill.Repo
  alias Backfill.Resources.Finance.BankReconciliation
  alias Backfill.TenantsFixtures
  alias Ecto.Adapters.SQL.Sandbox

  setup tags do
    committed? = tags[:independent_connections] == true
    :ok = Sandbox.checkout(Repo, sandbox: not committed?)
    tenant = TenantsFixtures.tenant_fixture()

    if committed? do
      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn -> TenantsFixtures.delete_committed_tenant!(tenant.id) end)
      end)
    end

    actor =
      Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write", "ledger:write"])

    opts = [tenant: tenant.id, actor: actor]
    account = account!(tenant, "Cash", opts)
    %{tenant: tenant, actor: actor, opts: opts, account: account}
  end

  @tag :independent_connections
  test "concurrent Set Balance submissions and a later retry post one adjustment", ctx do
    date = ~D[2026-01-31]

    set_target = fn ->
      BalanceAdjustment.set_balance(ctx.tenant, ctx.account, "12.50", date, actor: ctx.actor)
    end

    {:ok, {entry, contender}} =
      Repo.transaction(fn ->
        {:ok, entry} = set_target.()
        {entry, blocked_task(set_target)}
      end)

    assert {:ok, :unchanged} = Task.await(contender, 10_000)
    assert {:ok, :unchanged} = set_target.()
    assert [posted] = Ledger.list_journal_entries!(Keyword.put(ctx.opts, :load, [:lines]))
    assert posted.id == entry.id
    assert posted.status == :posted
    assert [debit, credit] = Enum.sort_by(posted.lines, & &1.line_number)
    assert debit.account_id == ctx.account.id
    assert Decimal.equal?(debit.functional_debit_amount, "12.50")
    assert Decimal.equal?(credit.functional_credit_amount, "12.50")

    assert %{type: "equity", active: true} =
             Ledger.get_canonical_account!(credit.account_id, ctx.opts)

    for id <- [debit.account_id, credit.account_id] do
      assert Decimal.equal?(Explorer.balance(ctx.tenant.id, ctx.actor, id, date).balance, "12.50")
    end
  end

  @tag :independent_connections
  test "concurrent first adjustments on different accounts create one shared equity offset",
       ctx do
    other = account!(ctx.tenant, "Other cash", ctx.opts)
    date = ~D[2026-01-31]

    set_target = fn account, amount ->
      BalanceAdjustment.set_balance(ctx.tenant, account, amount, date, actor: ctx.actor)
    end

    # Keep the new offset uncommitted while the second connection tries to initialize it.
    {:ok, {first, contender}} =
      Repo.transaction(fn ->
        {:ok, first} = set_target.(ctx.account, 100)
        {first, blocked_task(fn -> set_target.(other, 25) end)}
      end)

    assert {:ok, second} = Task.await(contender, 10_000)
    assert {:ok, :unchanged} = set_target.(ctx.account, 100)
    assert {:ok, :unchanged} = set_target.(other, 25)

    accounts = Ledger.list_canonical_accounts!(ctx.opts)
    assert [offset] = Enum.reject(accounts, &(&1.id in [ctx.account.id, other.id]))
    assert %{type: "equity", active: true, slot: "opening_balance_equity"} = offset

    entries = Ledger.list_journal_entries!(Keyword.put(ctx.opts, :load, [:lines]))
    assert length(entries) == 2

    for {journal, account, amount} <- [{first, ctx.account, 100}, {second, other, 25}] do
      assert %{status: :posted, lines: lines} = Enum.find(entries, &(&1.id == journal.id))
      assert [debit, credit] = Enum.sort_by(lines, & &1.line_number)
      assert debit.account_id == account.id
      assert Decimal.equal?(debit.functional_debit_amount, amount)
      assert credit.account_id == offset.id
      assert Decimal.equal?(credit.functional_credit_amount, amount)

      assert Decimal.equal?(
               Explorer.balance(ctx.tenant.id, ctx.actor, account.id, date).balance,
               amount
             )
    end

    assert Decimal.equal?(
             Explorer.balance(ctx.tenant.id, ctx.actor, offset.id, date).balance,
             125
           )
  end

  @tag :independent_connections
  test "concurrent January starts on independent connections produce a single draft", ctx do
    attrs = statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31])
    # Keep the first successful start uncommitted while the other connection tries to start.
    {:ok, {first, contender}} =
      Repo.transaction(fn ->
        first = Banking.create_gl_reconciliation!(attrs, ctx.opts)

        contender = blocked_task(fn -> Banking.create_gl_reconciliation(attrs, ctx.opts) end)
        {first, contender}
      end)

    assert {:error, _} = Task.await(contender, 10_000)

    assert [%{id: id, status: "in_progress"}] =
             Banking.list_gl_reconciliations_for_account!(ctx.account.id, ctx.opts)

    assert id == first.id
    assert Ledger.list_journal_entries!(ctx.opts) == []
  end

  @tag :independent_connections
  test "a currency switch racing the first adjustment checks for postings after it gets the lock",
       ctx do
    attrs = statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31])
    statement = Banking.create_gl_reconciliation!(attrs, ctx.opts)
    admin = Actor.new(nil, ctx.tenant, %{role: :admin})

    {:ok, {completed, switch}} =
      Repo.transaction(fn ->
        {:ok, completed} = complete(ctx, statement)

        switch =
          blocked_task(fn ->
            Platform.update_tenant_functional_currency(ctx.tenant, %{functional_currency: "EUR"},
              actor: admin,
              tenant: ctx.tenant.id
            )
          end)

        {completed, switch}
      end)

    assert {:error, error} = Task.await(switch, 10_000)
    assert Exception.message(error) =~ "cannot change after the first posted journal entry"
    assert Platform.get_tenant!(ctx.tenant.id, ctx.opts).functional_currency == "USD"

    assert [%{id: journal_id, functional_currency: "USD"}] =
             Ledger.list_journal_entries!(ctx.opts)

    assert completed.adjustment_je_id == journal_id
  end

  test "a completed January cannot be discarded or adjusted again through a legacy duplicate",
       ctx do
    january =
      Banking.create_gl_reconciliation!(
        statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31]),
        ctx.opts
      )

    assert {:ok, completed} = complete(ctx, january)
    duplicate = legacy_draft!(ctx, ~D[2026-01-01], ~D[2026-01-31])

    assert {:error, _} = complete(ctx, duplicate)
    assert {:error, _} = Banking.complete_bank_reconciliation(duplicate, %{}, ctx.opts)
    assert {:error, _} = Banking.discard_gl_reconciliation(january, ctx.opts)
    assert {:error, _} = Banking.destroy_bank_reconciliation(january, ctx.opts)

    assert Banking.get_bank_reconciliation!(completed.id, ctx.opts).status == "completed"
    assert Banking.get_bank_reconciliation!(duplicate.id, ctx.opts).status == "in_progress"
    assert [%{id: entry_id}] = Ledger.list_journal_entries!(ctx.opts)
    assert entry_id == completed.adjustment_je_id
  end

  test "a balanced USD draft cannot complete in a EUR ledger, including through the Ash action",
       ctx do
    assert {:ok, statement} =
             ReconciliationOpening.start_statement(
               ctx.tenant,
               ctx.account,
               ctx.actor,
               ~D[2026-01-01],
               ~D[2026-01-31],
               Decimal.new(0)
             )

    assert statement.functional_currency == "USD"
    {user, membership} = AccountsFixtures.add_user_to_tenant(ctx.tenant, role: :admin)
    admin = Actor.new(user, ctx.tenant, membership)

    assert {:ok, %{functional_currency: "EUR"}} =
             Platform.update_tenant_functional_currency(ctx.tenant, %{functional_currency: "EUR"},
               tenant: ctx.tenant.id,
               actor: admin
             )

    assert {:error, reason} =
             BalanceAdjustment.complete_reconciliation(
               ctx.tenant,
               ctx.account,
               statement,
               :without_adjustment,
               actor: ctx.actor
             )

    assert Exception.message(reason) =~ "EUR"
    assert {:error, reason} = Banking.complete_bank_reconciliation(statement, %{}, ctx.opts)
    assert Exception.message(reason) =~ "EUR"

    assert %{status: "in_progress", completed_at: nil, adjustment_je_id: nil} =
             Banking.get_bank_reconciliation!(statement.id, ctx.opts)

    assert Ledger.list_journal_entries!(ctx.opts) == []
  end

  test "a direct completion checks the stored currency if its draft is stale", ctx do
    attrs = statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31])
    draft = Banking.create_gl_reconciliation!(attrs, ctx.opts)
    Banking.update_bank_reconciliation!(draft, %{statement_currency: "EUR"}, ctx.opts)

    assert {:error, _stale} = Banking.complete_bank_reconciliation(draft, %{}, ctx.opts)

    assert %{status: "in_progress", completed_at: nil, statement_currency: "EUR"} =
             Banking.get_bank_reconciliation!(draft.id, ctx.opts)
  end

  test "a prepared February opening cannot be saved after January finishes", ctx do
    january =
      Banking.create_gl_reconciliation!(
        statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31]),
        ctx.opts
      )

    assert {:ok, february} =
             ReconciliationOpening.snapshot(
               ctx.tenant,
               ctx.account,
               ctx.actor,
               ~D[2026-02-01],
               ~D[2026-02-28],
               Decimal.new(10)
             )

    assert is_nil(february.previous_statement_id)
    assert {:ok, _} = complete(ctx, january)
    assert {:error, reason} = Banking.create_gl_reconciliation(february, ctx.opts)
    assert Exception.message(reason) =~ "previous statement changed"
    assert [%{id: id}] = Banking.list_gl_reconciliations_for_account!(ctx.account.id, ctx.opts)
    assert id == january.id
  end

  test "direct GL completion verifies the actual cleared difference", ctx do
    draft =
      Banking.create_gl_reconciliation!(
        statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31]),
        ctx.opts
      )

    assert {:error, error} = Banking.complete_bank_reconciliation(draft, %{}, ctx.opts)
    assert Exception.message(error) =~ "cleared balance differs"

    assert %{status: "in_progress", completed_at: nil} =
             Banking.get_bank_reconciliation!(draft.id, ctx.opts)

    assert {:ok, entry} =
             BalanceAdjustment.create_balance_adjustment(
               ctx.tenant,
               ctx.account,
               Decimal.new(10),
               ~D[2026-02-01],
               actor: ctx.actor
             )

    assert {:error, error} =
             Banking.complete_bank_reconciliation(draft, %{adjustment_je_id: entry.id}, ctx.opts)

    assert Exception.message(error) =~ "journal for this account and statement period"

    assert %{status: "in_progress", adjustment_je_id: nil} =
             Banking.get_bank_reconciliation!(draft.id, ctx.opts)
  end

  test "a resumed draft rejects stale selection changes and edits after completion", ctx do
    draft =
      Banking.create_gl_reconciliation!(
        statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31]),
        ctx.opts
      )

    first_id = Ash.UUID.generate()
    second_id = Ash.UUID.generate()
    updated = Banking.add_reconciled_transaction!(draft, first_id, ctx.opts)

    assert {:error, _} = Banking.add_reconciled_transaction(draft, second_id, ctx.opts)

    assert [^first_id] =
             Banking.get_bank_reconciliation!(draft.id, ctx.opts).reconciled_transaction_ids

    assert {:error, _} =
             Banking.update_bank_reconciliation(
               draft,
               %{reconciled_transaction_ids: []},
               ctx.opts
             )

    assert {:ok, {:selections_changed, corrected}} = complete(ctx, updated)
    assert corrected.reconciled_transaction_ids == []
    assert {:ok, completed} = complete(ctx, corrected)
    edits = %{statement_ending_balance: 99, reconciled_transaction_ids: []}

    for copy <- [updated, completed] do
      assert {:error, _} = Banking.update_bank_reconciliation(copy, edits, ctx.opts)
    end

    assert Decimal.equal?(
             Banking.get_bank_reconciliation!(draft.id, ctx.opts).statement_ending_balance,
             10
           )

    assert {:error, _} = Banking.remove_reconciled_transaction(completed, first_id, ctx.opts)

    assert [] =
             Banking.get_bank_reconciliation!(draft.id, ctx.opts).reconciled_transaction_ids
  end

  test "February opened by an older release cannot post ahead of January or reuse its old opening",
       ctx do
    january =
      Banking.create_gl_reconciliation!(
        statement_attrs(ctx, ~D[2026-01-01], ~D[2026-01-31]),
        ctx.opts
      )

    february = legacy_draft!(ctx, ~D[2026-02-01], ~D[2026-02-28])

    assert {:error, _} = complete(ctx, february)
    assert Ledger.list_journal_entries!(ctx.opts) == []
    assert {:ok, completed} = complete(ctx, january)
    assert {:error, _} = complete(ctx, february)

    # Older completed records can be missing their completion timestamp.
    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.update_all(from(r in BankReconciliation, where: r.id == ^january.id),
        set: [completed_at: nil]
      )
    end)

    assert {:error, _} = complete(ctx, february)

    persisted = Banking.get_bank_reconciliation!(february.id, ctx.opts)
    assert persisted.status == "in_progress"
    assert is_nil(persisted.adjustment_je_id)
    assert [%{id: entry_id}] = Ledger.list_journal_entries!(ctx.opts)
    assert entry_id == completed.adjustment_je_id
  end

  defp complete(ctx, statement) do
    BalanceAdjustment.complete_reconciliation(
      ctx.tenant,
      ctx.account,
      statement,
      Decimal.new(10),
      actor: ctx.actor
    )
  end

  defp legacy_draft!(ctx, start_date, end_date) do
    # Write the draft on another account, then reproduce the historical row without running
    # the guard that now prevents it from being created for the target account.
    other = account!(ctx.tenant, "Other", ctx.opts)
    attrs = %{statement_attrs(ctx, start_date, end_date) | gl_account_id: other.id}
    draft = Banking.create_gl_reconciliation!(attrs, ctx.opts)

    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.update_all(from(r in BankReconciliation, where: r.id == ^draft.id),
        set: [gl_account_id: ctx.account.id]
      )
    end)

    Banking.get_bank_reconciliation!(draft.id, ctx.opts)
  end

  defp statement_attrs(ctx, start_date, end_date) do
    %{
      tenant_id: ctx.tenant.id,
      gl_account_id: ctx.account.id,
      statement_start_date: start_date,
      statement_end_date: end_date,
      statement_ending_balance: 10,
      beginning_balance: 0,
      ending_book_balance: 0,
      statement_currency: "USD",
      functional_currency: "USD",
      fx_rate: 1,
      functional_statement_ending_balance: 10,
      functional_ending_book_balance: 0
    }
  end

  defp account!(tenant, name, opts) do
    Ledger.create_canonical_account!(
      %{tenant_id: tenant.id, source_system: "test", source_id: name, name: name, type: "asset"},
      opts
    )
  end

  defp blocked_task(fun) do
    parent = self()

    task =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:starting, backend})
          fun.()
        after
          Sandbox.checkin(Repo)
        end
      end)

    assert_receive {:starting, backend}, 5_000
    assert_waiting_on_lock(backend, System.monotonic_time(:millisecond) + 5_000)
    task
  end

  defp assert_waiting_on_lock(backend, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [backend]).rows do
      [[true]] ->
        :ok

      [[false]] ->
        assert System.monotonic_time(:millisecond) < deadline,
               "second connection did not wait for the first"

        Process.sleep(10)
        assert_waiting_on_lock(backend, deadline)
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.EngineTransitionTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Domains.Finance
  alias Backfill.LedgerCI.{DriftAnalysis, ExecutionManifests, SnapshotTransaction}
  alias Backfill.LedgerCI.TransitionPlanner
  alias Backfill.LedgerCI.TransitionPlanner.Preparation
  alias Backfill.Money.CurrencyCapability
  alias Backfill.Policies.{AccountingPolicy, AppliedVoid, Config, Engine, Registry}
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, ExecutionManifest, PolicyRun, QuarantineRecord}
  alias Backfill.Resources.Finance.{JournalEntry, JournalEntryLine}
  alias Backfill.TenantContext
  alias Backfill.Tenants
  alias Backfill.Testing.LedgerCIPlannerEquivalence
  alias Backfill.Workers.RunPoliciesWorker
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = tenant_fixture(with_default_chart: true)

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)
      TenantContext.put(tenant.id)

      Repo.delete_all(
        from(job in Oban.Job,
          where: fragment("?->>'tenant_id' = ?", job.args, ^tenant.id)
        )
      )

      Repo.with_tenant(tenant.id, fn ->
        Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant.id)])
      end)

      Sandbox.checkin(Repo)
    end)

    {:ok, document} =
      create_canonical_invoice(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          document_type: "invoice",
          currency: "USD",
          total_amount: "100.00"
        },
        tenant: tenant.id
      )

    %{tenant: tenant, document: document}
  end

  @tag :production_shaped
  test "a rejected replacement leaves the committed original posting intact", context do
    first = version!(context, 1, "100.00")
    assert :ok = perform(first)
    original = primary_entry(first)
    assert original.status == :posted

    {:ok, _tenant} =
      Tenants.set_closing_date(context.tenant, %{
        books_closed_through: first.document_date,
        closing_date_enforcement: :hard_block
      })

    replacement = version!(context, 2, "125.00")
    assert {:error, {:policy_execution_failed, _reason}} = perform(replacement)

    observed =
      independently(context.tenant.id, fn ->
        {Repo.get!(JournalEntry, original.id),
         Repo.all(from(entry in JournalEntry, where: entry.reverses_entry_id == ^original.id)),
         Repo.all(
           from(run in PolicyRun,
             where: run.canonical_document_version_id == ^replacement.id
           )
         )}
      end)

    assert {%{status: :posted}, [], [%{status: :failed, journal_entry_id: nil} = failed]} =
             observed

    assert failed.error["type"] == "period_closed"

    {:ok, _tenant} =
      Tenants.set_closing_date(context.tenant, %{books_closed_through: ~D[2026-06-30]})

    assert :ok = perform(replacement)
    assert :ok = perform(replacement)
    assert primary_entry(replacement).status == :posted
    assert_complete_replacement(context, original, replacement)
  end

  for {mode, status} <- [auto_post: :posted, require_approval: :draft] do
    @tag :production_shaped
    test "an unchanged #{status} replacement leaves a closed period, but an edit cannot",
         context do
      first = version!(context, 1, "100.00")
      assert :ok = perform(first)
      close!(context, first.document_date)

      {:ok, _tenant} = Tenants.update_tenant(context.tenant, %{posting_mode: unquote(mode)})
      settled = version!(context, 2, "100.00")
      planned = planned_dates(settled)
      assert :ok = perform(settled)

      entry = primary_entry(settled)
      open_date = Date.add(first.document_date, 1)
      assert entry.status == unquote(status)
      assert entry.entry_date == open_date
      assert entry.posting_period == "2026-07"
      assert entry.metadata["deferred_from"] == Date.to_iso8601(first.document_date)
      assert planned == [replacement: open_date, reversal: open_date]
      assert entry_dates(settled) == planned
      assert_no_drift(context, settled)

      edited = version!(context, 3, "125.00")
      assert {:error, {:policy_execution_failed, _reason}} = perform(edited)
      assert primary_entry(settled).status == unquote(status)

      # Reopened books accept the edit on the document's own date.
      close!(context, ~D[2026-06-30])
      planned = planned_dates(edited)
      assert :ok = perform(edited)
      assert Keyword.get(planned, :replacement) == first.document_date
      assert primary_entry(edited).entry_date == first.document_date
      assert entry_dates(edited) == planned
      assert_no_drift(context, edited)
    end
  end

  @tag :production_shaped
  test "a late version is skipped only when its journal is already recorded", context do
    [same, different, newest] =
      for {amount, index} <- Enum.with_index(["150.00", "125.00", "150.00"], 1),
          do: version!(context, index, amount)

    assert :ok = perform(newest)
    assert {:ok, :skipped_superseded_version} = Engine.run_for_canonical(same)

    independently(context.tenant.id, fn -> refute Repo.exists?(QuarantineRecord) end)

    assert {:ok, :late_data_quarantined} = Engine.run_for_canonical(different)
    assert primary_entry(newest).status == :posted

    independently(context.tenant.id, fn ->
      assert Repo.one!(QuarantineRecord).details["incoming_version_id"] == different.id
      assert Repo.one!(PolicyRun).canonical_document_version_id == newest.id
    end)
  end

  @tag :production_shaped
  test "a late edit is quarantined when only an older journal matches it", context do
    for {amount, index} <- Enum.with_index(["100.00", "200.00"], 1),
        do: assert(:ok = perform(version!(context, index, amount)))

    late = version!(context, 3, "100.00")
    assert :ok = perform(version!(context, 4, "250.00"))
    assert_late!(context, late)
  end

  @tag :production_shaped
  test "a late version is quarantined when only a more distant later journal matches it",
       context do
    late = version!(context, 1, "100.00")

    for {amount, index} <- Enum.with_index(["200.00", "100.00"], 2),
        do: assert(:ok = perform(version!(context, index, amount)))

    assert_late!(context, late)
  end

  @tag :production_shaped
  test "a late settlement is skipped when it repeats the journal before a later edit",
       context do
    assert :ok = perform(version!(context, 1, "100.00"))
    late = version!(context, 2, "100.00")
    assert :ok = perform(version!(context, 3, "120.00"))

    assert {:ok, :skipped_superseded_version} = Engine.run_for_canonical(late)
    independently(context.tenant.id, fn -> refute Repo.exists?(QuarantineRecord) end)
  end

  for {gap, opts} <- [
        void: [version_type: :tombstone],
        empty: [payload: %{"currency" => "USD", "total_amount" => "0", "lines" => []}]
      ] do
    @tag :production_shaped
    test "a late version that restores a journal after a #{gap} version is quarantined",
         context do
      assert :ok = perform(version!(context, 1, "100.00"))
      amount = if unquote(gap) == :void, do: "100.00", else: "0"
      assert :ok = perform(version!(context, 2, amount, unquote(Macro.escape(opts))))

      late = version!(context, 3, "100.00")
      assert :ok = perform(version!(context, 4, "150.00"))
      assert_late!(context, late)
    end
  end

  @tag :production_shaped
  test "a late unapproved version is skipped after its approved successor posts", context do
    draft = version!(context, 1, "80.00", payload: %{"approval_status" => "draft"})
    approved = version!(context, 2, "100.00")
    assert :ok = perform(approved)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{posting_mode: :require_approval})

    assert {:ok, :skipped_unapproved} = Engine.run_for_canonical(draft)
    assert :ok = perform(draft)
    assert primary_entry(approved).status == :posted
    independently(context.tenant.id, fn -> refute Repo.exists?(QuarantineRecord) end)
  end

  @tag :production_shaped
  test "a closed period keeps an effective date that differs from the document date",
       context do
    first = version!(context, 1, "100.00", effective_date: ~D[2026-07-10])
    assert :ok = perform(first)
    close!(context, first.document_date)

    settled = version!(context, 2, "100.00", effective_date: ~D[2026-07-10])
    assert :ok = perform(settled)
    assert primary_entry(settled).entry_date == ~D[2026-07-02]
    assert_no_drift(context, settled)

    edited = version!(context, 3, "100.00", effective_date: ~D[2026-07-12])
    assert {:error, {:policy_execution_failed, _reason}} = perform(edited)
    assert primary_entry(settled).status == :posted
  end

  @tag :production_shaped
  test "a foreign-currency journal is unchanged only while its exchange rate is", context do
    {:ok, _} = CurrencyCapability.transition(context.tenant.id, :foreign_documents)
    {:ok, _} = CurrencyCapability.transition(context.tenant.id, :foreign_posting)
    record_rate!(context, "1.0837264519283746", ~U[2026-07-01 08:00:00Z])

    [first, late, settled] =
      for index <- 1..3, do: version!(context, index, "100.00", currency: "EUR")

    assert :ok = perform(first)
    close!(context, first.document_date)
    assert :ok = perform(settled)
    entry = primary_entry(settled)
    assert entry.entry_date == ~D[2026-07-02]
    assert_no_drift(context, settled)
    assert {:ok, :skipped_superseded_version} = Engine.run_for_canonical(late)

    # Both rates convert EUR 100.00 to USD 108.37.
    record_rate!(context, "1.0837", ~U[2026-07-01 09:00:00Z])
    corrected = version!(context, 4, "100.00", currency: "EUR")
    assert {:error, {:policy_execution_failed, _reason}} = perform(corrected)
    assert primary_entry(settled).status == :posted
  end

  for stage <- [
        :after_reversal,
        :after_original_transition,
        :after_replacement,
        :after_run_completion
      ] do
    @tag :production_shaped
    test "failure at #{stage} restores the prior posting and retry converges", context do
      first = version!(context, 1, "100.00")
      assert :ok = perform(first)
      original = primary_entry(first)
      replacement = version!(context, 2, "125.00")

      Process.put(
        :policy_transition_fault,
        {unquote(stage), fn -> {:error, :injected_failure} end}
      )

      try do
        assert {:error, {:policy_execution_failed, _reason}} = perform(replacement)
      after
        Process.delete(:policy_transition_fault)
      end

      independently(context.tenant.id, fn ->
        assert Repo.get!(JournalEntry, original.id).status == :posted

        refute Repo.exists?(
                 from(entry in JournalEntry, where: entry.reverses_entry_id == ^original.id)
               )

        assert Repo.exists?(from(run in PolicyRun, where: run.status == :failed)) or
                 Repo.exists?(QuarantineRecord)
      end)

      assert :ok = perform(replacement)
      assert :ok = perform(replacement)
      assert_complete_replacement(context, original, replacement)
    end
  end

  @tag :production_shaped
  test "a database exception rolls back ledger writes before failure evidence is retained",
       context do
    first = version!(context, 1, "100.00")
    assert :ok = perform(first)
    original = primary_entry(first)
    replacement = version!(context, 2, "125.00")

    Process.put(
      :policy_transition_fault,
      {:after_replacement, fn -> Repo.query!("SELECT 1 / 0") end}
    )

    try do
      assert {:error, {:policy_execution_failed, _reason}} = perform(replacement)
    after
      Process.delete(:policy_transition_fault)
    end

    independently(context.tenant.id, fn ->
      assert Repo.get!(JournalEntry, original.id).status == :posted

      refute Repo.exists?(
               from(entry in JournalEntry, where: entry.reverses_entry_id == ^original.id)
             )

      assert [%{status: :failed, journal_entry_id: nil, error: error}] =
               Repo.all(
                 from(run in PolicyRun,
                   where: run.canonical_document_version_id == ^replacement.id
                 )
               )

      assert error["message"] =~ "division by zero"
    end)

    assert :ok = perform(replacement)
    assert_complete_replacement(context, original, replacement)
  end

  @tag :production_shaped
  test "a concurrent period close invalidates the posting snapshot and retry respects the close",
       context do
    first = version!(context, 1, "100.00")
    assert :ok = perform(first)
    original = primary_entry(first)
    replacement = version!(context, 2, "125.00")
    parent = self()

    closing =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          Repo.transaction(fn ->
            {:ok, _tenant} =
              Tenants.set_closing_date(context.tenant, %{
                books_closed_through: first.document_date,
                closing_date_enforcement: :hard_block
              })

            send(parent, :closing_date_updated)

            receive do
              :commit_close -> :ok
            after
              10_000 -> raise "period close was never released"
            end
          end)
        after
          Sandbox.checkin(Repo)
        end
      end)

    assert_receive :closing_date_updated, 10_000

    posting = async_posting(replacement)
    assert_receive {:posting_backend, backend_id}, 10_000
    assert_waiting_on_lock(backend_id, System.monotonic_time(:millisecond) + 10_000)
    send(closing.pid, :commit_close)
    assert {:ok, :ok} = Task.await(closing, 30_000)
    assert {:error, {:policy_execution_failed, _reason}} = Task.await(posting, 30_000)
    assert {:error, {:policy_execution_failed, _reason}} = perform(replacement)

    independently(context.tenant.id, fn ->
      assert Repo.get!(JournalEntry, original.id).status == :posted

      refute Repo.exists?(
               from(entry in JournalEntry, where: entry.reverses_entry_id == ^original.id)
             )

      assert Repo.one!(
               from(run in PolicyRun,
                 where: run.canonical_document_version_id == ^replacement.id
               )
             ).error["type"] == "period_closed"
    end)
  end

  @tag :production_shaped
  test "two independent workers processing one replacement create one ledger effect", context do
    first = version!(context, 1, "100.00")
    assert :ok = perform(first)
    original = primary_entry(first)
    replacement = version!(context, 2, "125.00")

    assert [:ok, :ok] = concurrent_perform([replacement, replacement])
    assert_complete_replacement(context, original, replacement)
  end

  @tag :production_shaped
  test "a worker reuses a committed manifest while another connection holds a shared row lock",
       context do
    first = version!(context, 1, "100.00")
    assert :ok = perform(first)
    replacement = version!(context, 2, "125.00")

    Repo.with_tenant(context.tenant.id, fn ->
      Repo.one!(
        from(manifest in ExecutionManifest,
          where: manifest.tenant_id == ^context.tenant.id,
          select: manifest.id,
          lock: "FOR SHARE"
        )
      )

      assert [:ok] = concurrent_perform([replacement])
    end)

    assert primary_entry(replacement).status == :posted
  end

  @tag :production_shaped
  test "a first manifest insert race retries without recording a false policy failure", context do
    version = version!(context, 1, "100.00")

    posting =
      Repo.with_tenant(context.tenant.id, fn ->
        [policy] =
          version |> Registry.list_applicable_to_document() |> Registry.resolve_conflicts(version)

        mode = Config.get_posting_mode(policy, context.tenant, version.document_type)
        assert {:ok, _} = ExecutionManifests.capture(version, policy, context.tenant, mode)

        task = async_posting(version)
        assert_receive {:posting_backend, backend_id}, 10_000
        assert_waiting_on_lock(backend_id, System.monotonic_time(:millisecond) + 10_000)
        task
      end)

    assert {:error, {:policy_execution_failed, :execution_manifest_busy}} =
             Task.await(posting, 30_000)

    independently(context.tenant.id, fn ->
      refute Repo.exists?(from(run in PolicyRun, where: run.tenant_id == ^context.tenant.id))

      refute Repo.exists?(
               from(entry in JournalEntry, where: entry.tenant_id == ^context.tenant.id)
             )

      refute Repo.exists?(
               from(record in QuarantineRecord, where: record.tenant_id == ^context.tenant.id)
             )
    end)

    assert :ok = perform(version)
    assert primary_entry(version).status == :posted
  end

  @tag :production_shaped
  test "competing versions converge on the newest posting", context do
    first = version!(context, 1, "100.00")
    assert :ok = perform(first)
    second = version!(context, 2, "125.00")
    third = version!(context, 3, "150.00")

    assert [:ok, :ok] = concurrent_perform([second, third])

    independently(context.tenant.id, fn ->
      assert [%{canonical_document_version_id: latest_id}] =
               Repo.all(
                 from(entry in JournalEntry,
                   where: entry.status == :posted and is_nil(entry.reverses_entry_id)
                 )
               )

      assert latest_id == third.id
    end)
  end

  @tag :production_shaped
  test "planner scratch replay owns its snapshot and leaves committed postings unchanged",
       context do
    first = version!(context, 1, "100.00")
    assert :ok = perform(first)
    original = primary_entry(first)

    assert {:ok, %{independent_case_count: 1, cases: [evidence]}} =
             LedgerCIPlannerEquivalence.verify(context.tenant.id)

    assert evidence.planned_semantic_hash == evidence.actual_semantic_hash

    independently(context.tenant.id, fn ->
      assert Repo.one!(JournalEntry).id == original.id
      assert Repo.get!(JournalEntry, original.id).status == :posted
    end)
  end

  @tag :production_shaped
  test "posting, replay, planning and drift use the tenant policy without an ambient tenant",
       context do
    version = version!(context, 1, "100.00")
    tenant_id = context.tenant.id

    %{id: policy_id} = invoice_policy!(tenant_id, "Invoice posting", 25)

    TenantContext.clear()
    assert {:ok, [ok: %{policy_id: ^policy_id}]} = Engine.run_for_canonical(version)

    assert {:ok, %{results: [%{policy_results: [%{policy_id: ^policy_id}]}]}} =
             Engine.replay_policies(tenant_id, [version.id])

    outside_tenant = Ecto.UUID.generate()

    assert {:ok, :ok} =
             SnapshotTransaction.run(outside_tenant, fn ->
               assert {:ok, [%{policy_meta: %{id: ^policy_id}, execution_result: {:ok, _}}]} =
                        Preparation.prepare(version)

               assert Repo.current_tenant_id() == outside_tenant

               assert {:ok, %{body: body, status: :reported}} =
                        DriftAnalysis.run(tenant_id, [version.id])

               assert %{"no_drift" => [%{"policy_id" => ^policy_id}]} = Jason.decode!(body)
               assert Repo.current_tenant_id() == outside_tenant
               assert TenantContext.current() == outside_tenant
               :ok
             end)

    assert is_nil(TenantContext.current())
  end

  @tag :production_shaped
  test "an old version processed by only one of two policies remains late", context do
    version = version!(context, 1, "100.00")
    tenant_id = context.tenant.id
    first_policy = invoice_policy!(tenant_id, "First policy", 25)
    invoice_policy!(tenant_id, "Second policy", 50)

    assert {:ok, %{summary: %{success: 1}}} =
             Engine.replay_policies(tenant_id, [version.id], policy_ids: [first_policy.id])

    assert :ok = perform(version!(context, 2, "120.00"))
    assert {:ok, :late_data_quarantined} = Engine.run_for_canonical(version)

    independently(tenant_id, fn ->
      assert Repo.one!(from(q in QuarantineRecord, where: q.reason == "late_data")).details[
               "incoming_version_id"
             ] == version.id
    end)
  end

  @tag :production_shaped
  test "a late version cannot replace a posted successor when a newer version remains unposted",
       context do
    recorded_at = DateTime.utc_now()
    first = version!(context, 1, "100.00", recorded_at: recorded_at)
    second = version!(context, 2, "125.00", recorded_at: recorded_at)
    assert :ok = perform(second)
    _third = version!(context, 3, "150.00", recorded_at: recorded_at)

    assert :ok = perform(first)

    independently(context.tenant.id, fn ->
      assert Repo.one!(from(run in PolicyRun)).canonical_document_version_id == second.id
      assert Repo.one!(from(entry in JournalEntry)).canonical_document_version_id == second.id
      assert Repo.exists?(QuarantineRecord)
    end)
  end

  @tag :production_shaped
  test "a later draft wins by version sequence even when timestamps tie", context do
    {:ok, _} = Tenants.update_tenant(context.tenant, %{posting_mode: :require_approval})
    at = DateTime.utc_now()

    unapproved =
      version!(context, 1, "100.00",
        recorded_at: at,
        payload: %{"approval_status" => "pending_approval"}
      )

    older = version!(context, 2, "110.00", recorded_at: at)
    latest = version!(context, 3, "120.00", recorded_at: at)
    assert :ok = perform(latest)
    assert {:ok, [ok: :skipped_unapproved]} = Engine.run_for_canonical(unapproved)

    assert {:ok, %{results: [%{policy_results: [%{reason: :late_data_quarantined}]}]}} =
             Engine.replay_policies(context.tenant.id, [older.id], force: true)

    independently(context.tenant.id, fn ->
      assert [%{status: :draft, canonical_document_version_id: id}] = Repo.all(JournalEntry)
      assert id == latest.id

      assert Repo.one!(from(q in QuarantineRecord, where: q.reason == "late_data")).details[
               "incoming_version_id"
             ] == older.id
    end)
  end

  for order <- [:posting_first, :void_first] do
    @tag :tombstone_order
    test "committed journal lines net to zero after #{order} delivery and retry", context do
      original = version!(context, 1, "100.00")
      posting_first? = unquote(order) == :posting_first

      if posting_first? do
        assert :ok = perform(original)
        assert primary_entry(original).status == :posted
      end

      void = version!(context, 2, "100.00", version_type: :tombstone)
      assert :ok = perform(void)
      assert :ok = perform(original)

      independently(context.tenant.id, fn ->
        lines =
          Repo.all(
            from(line in JournalEntryLine,
              join: entry in JournalEntry,
              on: entry.id == line.journal_entry_id,
              where: entry.canonical_document_id == ^original.document_id,
              select: {entry, line.account_id, line.debit_amount, line.credit_amount}
            )
          )

        if posting_first? do
          original_entry = primary_entry(original)
          assert original_entry.status == :reversed

          {debits, reversals} =
            Enum.split_with(lines, fn {entry, _, _, _} -> entry.id == original_entry.id end)

          assert length(debits) == 2
          assert length(reversals) == 2

          for {_, account, debit, credit} <- debits do
            assert Enum.any?(reversals, fn {entry, id, reversal_debit, reversal_credit} ->
                     entry.status == :posted and entry.reverses_entry_id == original_entry.id and
                       id == account and reversal_debit == credit and reversal_credit == debit
                   end)
          end

          refute Repo.exists?(from(q in QuarantineRecord, where: q.reason == "late_data"))
        else
          assert lines == []
          assert Repo.exists?(from(q in QuarantineRecord, where: q.reason == "late_data"))
        end
      end)

      assert :ok = perform(void)
    end
  end

  for {mode, status} <- [auto_post: :posted, require_approval: :draft] do
    @tag :tombstone_order
    test "redelivering an old void preserves the newer #{status} version and its run", context do
      original = version!(context, 1, "100.00")
      assert :ok = perform(original)
      void = version!(context, 2, "100.00", version_type: :tombstone)
      assert :ok = perform(void)
      {:ok, _} = Tenants.update_tenant(context.tenant, %{posting_mode: unquote(mode)})
      corrected = version!(context, 3, "120.00")
      assert :ok = perform(corrected)
      entry = primary_entry(corrected)
      assert entry.status == unquote(status)

      run =
        from(r in PolicyRun,
          where: r.canonical_document_version_id == ^corrected.id,
          select: r.status
        )

      before_retry = independently(context.tenant.id, fn -> Repo.one!(run) end)
      assert :ok = perform(void)
      assert :ok = perform(original)
      assert primary_entry(corrected).status == unquote(status)
      assert independently(context.tenant.id, fn -> Repo.one!(run) end) == before_retry

      independently(context.tenant.id, fn ->
        refute Repo.exists?(from(q in QuarantineRecord, where: q.reason == "late_data"))
      end)
    end
  end

  @tag :tombstone_order
  test "a delayed void reverses the posted predecessor before the newer draft needs approval",
       context do
    original = version!(context, 1, "100.00")
    assert :ok = perform(original)
    void = version!(context, 2, "100.00", version_type: :tombstone)
    {:ok, _} = Tenants.update_tenant(context.tenant, %{posting_mode: :require_approval})
    corrected = version!(context, 3, "120.00")
    assert :ok = perform(corrected)

    for delivery <- [void, corrected, void] do
      assert :ok = perform(delivery)
      original_entry = primary_entry(original)
      assert original_entry.status == :reversed
      assert primary_entry(corrected).status == :draft

      independently(context.tenant.id, fn ->
        refute Repo.exists?(from(q in QuarantineRecord, where: q.reason == "late_data"))

        reversal =
          Repo.one!(from(e in JournalEntry, where: e.reverses_entry_id == ^original_entry.id))

        assert reversal.status == :posted
        assert reversal.canonical_document_version_id == void.id

        amounts =
          Repo.all(
            from(l in JournalEntryLine,
              where: l.journal_entry_id in ^[original_entry.id, reversal.id],
              group_by: l.account_id,
              select: {sum(l.debit_amount), sum(l.credit_amount)}
            )
          )

        assert length(amounts) == 2
        for {debit, credit} <- amounts, do: assert(Decimal.equal?(debit, credit))
      end)
    end
  end

  @tag :tombstone_order
  test "a correction still applies a historical migration receipt with an outstanding posting",
       context do
    original = version!(context, 1, "100.00")
    assert :ok = perform(original)
    void = version!(context, 2, "100.00", version_type: :tombstone)

    Repo.with_tenant(context.tenant.id, fn ->
      Repo.insert!(%AppliedVoid{
        tenant_id: void.tenant_id,
        document_id: void.document_id,
        version_id: void.id
      })
    end)

    corrected = version!(context, 3, "120.00")
    assert :ok = perform(corrected)
    assert :ok = perform(void)
    assert primary_entry(original).status == :reversed
    assert primary_entry(corrected).status == :posted

    independently(context.tenant.id, fn ->
      assert Repo.get!(AppliedVoid, void.id).confirmed

      assert Repo.one!(from(e in JournalEntry, where: not is_nil(e.reverses_entry_id))).canonical_document_version_id ==
               void.id

      refute Repo.exists?(from(q in QuarantineRecord, where: q.reason == "late_data"))
    end)
  end

  @tag :tombstone_order
  test "a historical void with an unversioned journal and a successor needs lineage review",
       context do
    void = version!(context, 1, "100.00", version_type: :tombstone)
    corrected = version!(context, 2, "120.00")
    tenant_id = void.tenant_id
    now = DateTime.utc_now()

    entry =
      Repo.with_tenant(tenant_id, fn ->
        Repo.insert!(%AppliedVoid{
          tenant_id: tenant_id,
          document_id: void.document_id,
          version_id: void.id
        })

        Repo.insert!(%JournalEntry{
          id: Ecto.UUID.generate(),
          tenant_id: tenant_id,
          canonical_document_id: void.document_id,
          entry_date: void.document_date,
          status: :draft,
          currency: "USD",
          inserted_at: now,
          updated_at: now
        })
      end)

    void_id = void.id
    assert {:error, {:ambiguous_void_lineage, ^void_id}} = perform(void)

    assert {:error, {:policy_execution_failed, {:ambiguous_void_lineage, ^void_id}}} =
             perform(corrected)

    independently(tenant_id, fn ->
      assert Repo.get!(JournalEntry, entry.id).status == :draft
      refute Repo.get!(AppliedVoid, void_id).confirmed

      assert Repo.exists?(
               from(q in QuarantineRecord, where: q.reason == "ambiguous_void_lineage")
             )

      # Supply the missing historical evidence, then retry the same void.
      Repo.update_all(from(e in JournalEntry, where: e.id == ^entry.id),
        set: [canonical_document_version_id: corrected.id]
      )
    end)

    assert :ok = perform(void)

    independently(tenant_id, fn ->
      assert Repo.get!(JournalEntry, entry.id).status == :draft
      assert Repo.get!(AppliedVoid, void_id).confirmed
    end)
  end

  @tag :tombstone_order
  test "a redelivered void preserves a later deposit run with no journal", context do
    void = version!(context, 1, "0", version_type: :tombstone, document_type: "deposit")
    assert :ok = perform(void)

    corrected =
      version!(context, 2, "0", document_type: "deposit", payload: %{"line_items" => []})

    assert :ok = perform(corrected)

    for delivery <- [void, corrected] do
      assert :ok = perform(delivery)

      independently(context.tenant.id, fn ->
        assert %{status: :completed, journal_entry_id: nil} =
                 Repo.one!(
                   from(r in PolicyRun, where: r.canonical_document_version_id == ^corrected.id)
                 )
      end)
    end
  end

  defp record_rate!(context, rate, observed_at) do
    Finance.create_exchange_rate!(
      %{
        tenant_id: context.tenant.id,
        rate_date: ~D[2026-07-01],
        from_currency: "EUR",
        to_currency: "USD",
        rate: Decimal.new(rate),
        source: "manual",
        source_reference: "rate-#{rate}",
        observed_at: observed_at
      },
      tenant: context.tenant.id,
      authorize?: false
    )
  end

  defp assert_late!(context, version) do
    assert {:ok, :late_data_quarantined} = Engine.run_for_canonical(version)

    independently(context.tenant.id, fn ->
      assert Repo.one!(QuarantineRecord).details["incoming_version_id"] == version.id
    end)
  end

  defp close!(context, through) do
    assert {:ok, _tenant} =
             Tenants.set_closing_date(context.tenant, %{
               books_closed_through: through,
               closing_date_enforcement: :hard_block
             })
  end

  defp planned_dates(version) do
    {:ok, dates} =
      SnapshotTransaction.run(version.tenant_id, fn ->
        runs = Repo.all(from(r in PolicyRun, where: r.tenant_id == ^version.tenant_id))

        entries =
          from(e in JournalEntry, where: e.tenant_id == ^version.tenant_id)
          |> Repo.all()
          |> Ash.load!(:lines, tenant: version.tenant_id, authorize?: false)

        {:ok, bundles} = Preparation.prepare(version)

        assert {:ok, %{status: :planned} = plan} =
                 TransitionPlanner.plan_transition(version, bundles, runs, entries, [])

        plan.entries_created |> Enum.map(&{&1.role, &1.entry_date}) |> Enum.sort()
      end)

    dates
  end

  defp entry_dates(version) do
    independently(version.tenant_id, fn ->
      from(e in JournalEntry, where: e.canonical_document_version_id == ^version.id)
      |> Repo.all()
      |> Enum.map(&{if(&1.reverses_entry_id, do: :reversal, else: :replacement), &1.entry_date})
      |> Enum.sort()
    end)
  end

  defp assert_no_drift(context, version) do
    assert {:ok, %{body: body, status: :reported}} =
             DriftAnalysis.run(context.tenant.id, [version.id])

    report = Jason.decode!(body)
    assert [%{"policy_id" => _}] = report["no_drift"], inspect(report, pretty: true)
  end

  defp invoice_policy!(tenant_id, name, priority) do
    Repo.with_tenant(tenant_id, fn ->
      Repo.insert!(%AccountingPolicy{
        tenant_id: tenant_id,
        name: name,
        priority: priority,
        status: "active",
        policy_type: "template",
        is_template: true,
        template_key: "invoice_to_journal"
      })
    end)
  end

  defp version!(context, sequence, amount, opts \\ []) do
    TenantContext.put(context.tenant.id)

    Repo.update_all(
      from(version in CanonicalVersion, where: version.document_id == ^context.document.id),
      set: [latest: false]
    )

    now = DateTime.utc_now()

    Repo.with_tenant(context.tenant.id, fn ->
      Repo.insert!(%CanonicalVersion{
        id: Ecto.UUID.generate(),
        tenant_id: context.tenant.id,
        document_id: context.document.id,
        document_type: Keyword.get(opts, :document_type, "invoice"),
        currency: Keyword.get(opts, :currency, "USD"),
        total_amount: Decimal.new(amount),
        payload:
          Keyword.get(opts, :payload, %{
            "invoice_id" => context.document.source_id,
            "currency" => Keyword.get(opts, :currency, "USD"),
            "total_amount" => amount,
            "lines" => [%{"description" => "Service", "amount" => amount}]
          }),
        payload_hash: Ecto.UUID.generate(),
        document_date: ~D[2026-07-01],
        effective_date: Keyword.get(opts, :effective_date),
        recorded_at: Keyword.get(opts, :recorded_at, DateTime.add(now, sequence, :second)),
        version_sequence: sequence,
        version_type: Keyword.get(opts, :version_type, :initial),
        latest: true,
        status: :pending,
        inserted_at: now,
        updated_at: now
      })
    end)
  end

  defp perform(version) do
    RunPoliciesWorker.perform(%Oban.Job{
      args: %{"tenant_id" => version.tenant_id, "version_id" => version.id}
    })
  end

  defp primary_entry(version) do
    Repo.with_tenant(version.tenant_id, fn ->
      Repo.one!(
        from(entry in JournalEntry,
          where:
            entry.canonical_document_version_id == ^version.id and is_nil(entry.reverses_entry_id)
        )
      )
    end)
  end

  defp independently(tenant_id, fun) do
    Task.async(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        Repo.with_tenant(tenant_id, fun)
      after
        Sandbox.checkin(Repo)
      end
    end)
    |> Task.await(30_000)
  end

  defp async_posting(version) do
    parent = self()

    Task.async(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      try do
        [[backend_id]] = Repo.query!("SELECT pg_backend_pid()").rows
        send(parent, {:posting_backend, backend_id})
        perform(version)
      after
        Sandbox.checkin(Repo)
      end
    end)
  end

  defp concurrent_perform(versions) do
    versions
    |> Enum.map(fn version ->
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          perform(version)
        after
          Sandbox.checkin(Repo)
        end
      end)
    end)
    |> Task.await_many(30_000)
  end

  defp assert_waiting_on_lock(backend_id, deadline) do
    case Repo.query!("SELECT cardinality(pg_blocking_pids($1))", [backend_id]).rows do
      [[count]] when count > 0 ->
        :ok

      _rows ->
        assert System.monotonic_time(:millisecond) < deadline,
               "posting did not wait for the concurrent database operation"

        Process.sleep(10)
        assert_waiting_on_lock(backend_id, deadline)
    end
  end

  defp assert_complete_replacement(context, original, replacement) do
    independently(context.tenant.id, fn ->
      assert Repo.get!(JournalEntry, original.id).status == :reversed

      assert Repo.aggregate(
               from(entry in JournalEntry, where: entry.reverses_entry_id == ^original.id),
               :count
             ) == 1

      assert [%{status: :completed}] =
               Repo.all(
                 from(run in PolicyRun,
                   where: run.canonical_document_version_id == ^replacement.id
                 )
               )
    end)
  end
end

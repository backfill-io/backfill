# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.PaymentLifecycleConcurrencyTest do
  use ExUnit.Case, async: false

  import Backfill.Test.LockContention, only: [blocked_task: 1]
  import Ecto.Query

  alias Backfill.Actor
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.Inbound.Finance.{BillPaymentWorkflow, PaymentWorkflow}
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, ExecutionManifest, PolicyRun}
  alias Backfill.Resources.Finance.{Account, BillPayment, JournalEntry, Payment}
  alias Backfill.TenantContext
  alias Backfill.Tenants
  alias Backfill.TenantsFixtures
  alias Backfill.Workers.RunPoliciesWorker
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    on_exit(fn -> Sandbox.checkin(Repo) end)
  end

  @tag :production_shaped
  test "a payment waits for a concurrent close and respects the committed cutoff" do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> TenantsFixtures.delete_committed_tenant!(tenant.id) end)
    end)

    {payload, actor} = payment_context(tenant, :payment)
    cutoff = ~D[2026-10-01]

    {:ok, payment} =
      Repo.transaction(fn ->
        assert {:ok, _} = Tenants.set_closing_date(tenant, %{books_closed_through: cutoff})

        blocked_task(fn ->
          PaymentWorkflow.process(tenant, payload,
            actor: actor,
            actor_provenance: [
              surface: :api,
              action: :create,
              idempotency_key: Ecto.UUID.generate(),
              executor_id: "payment-period-close"
            ],
            reactor_async?: false
          )
        end)
      end)

    assert {:error,
            {:processing_failed, %{detail: %{type: :period_closed, closed_through: ^cutoff}}}} =
             Task.await(payment, 10_000)

    Repo.with_tenant(tenant.id, fn ->
      refute Repo.exists?(from(p in Payment, where: p.tenant_id == ^tenant.id))
    end)
  end

  for {kind, resource, workflow} <- [
        {:payment, Payment, PaymentWorkflow},
        {:bill_payment, BillPayment, BillPaymentWorkflow}
      ],
      lock_mode <- [:version, :row] do
    @kind kind
    @resource resource
    @workflow workflow
    @lock_mode lock_mode

    @tag :production_shaped
    test "#{kind}: policy worker retries cleanly behind the #{lock_mode} lock" do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      TenantContext.put(tenant.id)

      try do
        {payload, actor} = payment_context(tenant, @kind)

        assert {:ok, result} =
                 @workflow.process(tenant, payload,
                   actor: actor,
                   actor_provenance: [
                     surface: :api,
                     action: :create,
                     idempotency_key: Ecto.UUID.generate(),
                     executor_id: "payment-policy-concurrency"
                   ],
                   quarantine?: false,
                   reactor_async?: false
                 )

        version =
          Repo.with_tenant(tenant.id, fn ->
            Repo.get!(CanonicalVersion, result.document_version_id)
          end)

        owner = self()

        holder =
          Task.async(fn ->
            hold_payment_lock(tenant.id, version.document_id, @resource, @lock_mode, owner)
          end)

        try do
          assert_receive {:payment_locked, holder_pid}, 5_000
          assert holder_pid == holder.pid
          assert {:error, :payment_policy_busy} = run_policy(version)
          assert Repo.query!("SELECT 1").rows == [[1]]
          assert payment_effects(tenant.id, version.document_id) == {[], []}

          send(holder.pid, :release)
          assert {:ok, :released} = Task.await(holder, 10_000)

          assert :ok = run_policy(version)
          assert {[journal], [run]} = payment_effects(tenant.id, version.document_id)
          assert journal.status == :posted
          assert run.status == :completed
          assert journal.canonical_document_version_id == version.id
          assert :ok = run_policy(version)
          assert payment_effects(tenant.id, version.document_id) == {[journal], [run]}
        after
          send(holder.pid, :release)
          Task.shutdown(holder, :brutal_kill)
        end
      after
        Repo.with_tenant(tenant.id, fn ->
          Repo.delete_all(
            from(job in Oban.Job, where: fragment("?->>'tenant_id' = ?", job.args, ^tenant.id))
          )

          Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant.id)])
        end)

        TenantContext.clear()
      end
    end
  end

  for {kind, resource, workflow} <- [
        {:payment, Payment, PaymentWorkflow},
        {:bill_payment, BillPayment, BillPaymentWorkflow}
      ],
      failure <- [:database_exception, :nested_rollback, :closed_period] do
    @kind kind
    @resource resource
    @workflow workflow
    @failure failure

    @tag :production_shaped
    @tag payment_failure: failure
    test "#{kind}: #{failure} preserves the original posting and durable retry evidence" do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
      TenantContext.put(tenant.id)

      try do
        {payload, actor} = payment_context(tenant, @kind)

        opts = [
          actor: actor,
          actor_provenance: [
            surface: :api,
            action: :create,
            idempotency_key: Ecto.UUID.generate(),
            executor_id: "payment-policy-transition"
          ],
          quarantine?: false,
          reactor_async?: false
        ]

        assert {:ok, result} = @workflow.process(tenant, payload, opts)

        {payment, first} =
          Repo.with_tenant(tenant.id, fn ->
            {Repo.get!(@resource, result.document_id),
             Repo.get!(CanonicalVersion, result.document_version_id)}
          end)

        assert :ok = run_policy(first)
        assert {[original], [original_run]} = payment_effects(tenant.id, payment.id)

        updated_payload =
          first.payload
          |> Map.put("payment_id", payment.source_id)
          |> Map.put("metadata", %{"memo" => "Updated payment"})

        updated_opts =
          Keyword.put(opts, :actor_provenance,
            surface: :api,
            action: :update,
            target_document_id: payment.id,
            idempotency_key: Ecto.UUID.generate(),
            executor_id: "payment-policy-transition"
          )

        assert {:ok, updated} = @workflow.process(tenant, updated_payload, updated_opts)

        replacement =
          Repo.with_tenant(tenant.id, fn ->
            Repo.get!(CanonicalVersion, updated.document_version_id)
          end)

        refute replacement.id == first.id

        case @failure do
          :closed_period ->
            assert {:ok, _tenant} =
                     Tenants.set_closing_date(tenant, %{
                       books_closed_through: first.document_date,
                       closing_date_enforcement: :hard_block
                     })

          :nested_rollback ->
            Process.put(
              :policy_transition_fault,
              {:after_replacement,
               fn ->
                 assert {:error, :nested_payment_failure} =
                          Repo.transaction(fn -> Repo.rollback(:nested_payment_failure) end)

                 raise "Nested payment transaction failed"
               end}
            )

          :database_exception ->
            Process.put(
              :policy_transition_fault,
              {:after_replacement, fn -> Repo.query!("SELECT 1 / 0") end}
            )
        end

        try do
          assert {:error, {:policy_execution_failed, _reason}} = run_policy(replacement)
        after
          Process.delete(:policy_transition_fault)
        end

        observer =
          Task.async(fn ->
            :ok = Sandbox.checkout(Repo, sandbox: false)

            try do
              Repo.with_tenant(tenant.id, fn ->
                assert Repo.get!(JournalEntry, original.id).status == :posted
                assert Repo.get!(PolicyRun, original_run.id).status == :completed
                assert Repo.aggregate(JournalEntry, :count) == 1

                failed =
                  Repo.one!(
                    from(run in PolicyRun,
                      where: run.canonical_document_version_id == ^replacement.id
                    )
                  )

                assert failed.status == :failed
                assert is_nil(failed.journal_entry_id)

                case @failure do
                  :closed_period ->
                    assert failed.error["type"] == "period_closed"

                  :nested_rollback ->
                    assert failed.error["message"] =~ "Nested payment transaction failed"

                  :database_exception ->
                    assert failed.error["message"] =~ "division by zero"
                end

                assert Repo.exists?(
                         from(manifest in ExecutionManifest,
                           where: manifest.composite_hash == ^failed.manifest_hash
                         )
                       )
              end)
            after
              Sandbox.checkin(Repo)
            end
          end)

        Task.await(observer, 10_000)

        if @failure == :closed_period do
          assert {:ok, _tenant} =
                   Tenants.set_closing_date(tenant, %{
                     books_closed_through: Date.add(first.document_date, -1)
                   })
        end

        assert :ok = run_policy(replacement)
        assert :ok = run_policy(replacement)
        {journals, runs} = payment_effects(tenant.id, payment.id)

        assert length(journals) == 3
        assert Enum.count(journals, &(&1.reverses_entry_id == original.id)) == 1
        assert Enum.count(runs, &(&1.status == :completed)) == 1

        assert Enum.any?(journals, fn journal ->
                 journal.canonical_document_version_id == replacement.id and
                   journal.status == :posted and is_nil(journal.reverses_entry_id)
               end)
      after
        Repo.with_tenant(tenant.id, fn ->
          Repo.delete_all(
            from(job in Oban.Job, where: fragment("?->>'tenant_id' = ?", job.args, ^tenant.id))
          )

          Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant.id)])
        end)

        TenantContext.clear()
      end
    end
  end

  defp hold_payment_lock(tenant_id, document_id, resource, lock_mode, owner) do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    TenantContext.put(tenant_id)

    try do
      Repo.transaction(fn ->
        Repo.put_tenant(tenant_id)
        lock_payment(lock_mode, tenant_id, document_id, resource)

        send(owner, {:payment_locked, self()})

        receive do
          :release -> :released
        after
          15_000 -> raise "Timed out waiting to release payment lock"
        end
      end)
    after
      TenantContext.clear()
      Sandbox.checkin(Repo)
    end
  end

  defp lock_payment(:version, tenant_id, document_id, _resource),
    do: Repo.document_version_xact_lock(tenant_id, document_id)

  defp lock_payment(:row, tenant_id, document_id, resource) do
    Repo.one!(
      from(payment in resource,
        where: payment.tenant_id == ^tenant_id and payment.id == ^document_id,
        lock: "FOR UPDATE"
      )
    )
  end

  defp payment_context(tenant, kind) do
    cash =
      Repo.with_tenant(tenant.id, fn ->
        Repo.one!(
          from(account in Account,
            where: account.tenant_id == ^tenant.id and account.slot == "cash"
          )
        )
      end)

    actor =
      Actor.for_api_client(tenant,
        api_client_id: Ecto.UUID.generate(),
        api_client_name: "Payment policy concurrency",
        scopes: ["finance:read", "finance:write"]
      )

    payload = %{
      "amount" => "100",
      "currency" => "USD",
      "status" => "completed",
      "approval_status" => "approved",
      "payment_method" => "ach",
      "allocations" => [],
      "metadata" => %{}
    }

    {Map.merge(payload, counterparty_payload(tenant, kind, cash)), actor}
  end

  defp counterparty_payload(tenant, :payment, cash) do
    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Payment policy customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    %{
      "customer_id" => customer.id,
      "deposit_to_account_id" => cash.id,
      "occurred_at" => "2026-10-01T08:00:00Z"
    }
  end

  defp counterparty_payload(tenant, :bill_payment, cash) do
    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Payment policy vendor",
          currency: "USD"
        },
        tenant: tenant.id,
        authorize?: false
      )

    %{
      "vendor_id" => vendor.id,
      "payment_account_id" => cash.id,
      "payment_date" => "2026-10-01"
    }
  end

  defp run_policy(version) do
    RunPoliciesWorker.perform(%Oban.Job{
      args: %{
        "tenant_id" => version.tenant_id,
        "version_id" => version.id,
        "mutation_id" => version.mutation_id
      }
    })
  end

  defp payment_effects(tenant_id, document_id) do
    Repo.with_tenant(tenant_id, fn ->
      journals =
        Repo.all(
          from(journal in JournalEntry,
            where:
              journal.tenant_id == ^tenant_id and journal.canonical_document_id == ^document_id,
            order_by: journal.id
          )
        )

      runs =
        Repo.all(
          from(run in PolicyRun,
            where: run.tenant_id == ^tenant_id and run.canonical_document_id == ^document_id,
            order_by: run.id
          )
        )

      {journals, runs}
    end)
  end
end

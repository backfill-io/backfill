# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.InvoiceVoidConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backfill.Actor
  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.{InvoiceWorkflow, PaymentWorkflow}
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, DocumentEdge}
  alias Backfill.Resources.Finance.{Account, Invoice, Payment}
  alias Backfill.TenantContext
  alias Backfill.TenantsFixtures
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    on_exit(fn -> Sandbox.checkin(Repo) end)
  end

  @tag :production_shaped
  test "two partial receipts on the same invoice serialize without a row lock upgrade" do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    TenantContext.put(tenant.id)

    try do
      context = invoice_context(tenant)
      owner = self()

      # A third reader lets both writers take SHARE but blocks their UPDATE.
      # They must queue for UPDATE directly or they deadlock after we release.
      {:ok, tasks} =
        Repo.transaction(fn ->
          TenantContext.put(tenant.id)

          Repo.one!(
            from(i in Invoice,
              where: i.tenant_id == ^tenant.id and i.id == ^context.invoice.id,
              lock: "FOR SHARE"
            )
          )

          for amount <- ["40", "60"] do
            task =
              Task.async(fn ->
                Sandbox.unboxed_run(Repo, fn ->
                  TenantContext.put(tenant.id)
                  [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
                  send(owner, {:settling, pid})
                  settle(context, amount)
                end)
              end)

            assert_receive {:settling, pid}, 5_000
            wait_for_lock(pid, System.monotonic_time(:millisecond) + 5_000)
            task
          end
        end)

      assert [{:ok, _}, {:ok, _}] = Task.await_many(tasks, 15_000)
      invoice = Repo.with_tenant(tenant.id, fn -> Repo.get!(Invoice, context.invoice.id) end)
      assert invoice.payment_status == :paid
      assert Decimal.eq?(invoice.amount_paid, 100)
      assert counts(tenant.id).payments == 2
    after
      cleanup(tenant)
    end
  end

  defp wait_for_lock(pid, deadline) do
    if Repo.query!("SELECT cardinality(pg_blocking_pids($1))", [pid]).rows == [[0]] do
      assert System.monotonic_time(:millisecond) < deadline, "payment did not block"
      Process.sleep(10)
      wait_for_lock(pid, deadline)
    end
  end

  @tag :production_shaped
  test "a settlement holding the invoice row makes void fail promptly and rolls back cleanly" do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    TenantContext.put(tenant.id)

    try do
      context = invoice_context(tenant)
      before_void = counts(tenant.id)
      owner = self()

      payment = Task.async(fn -> settle_after_release(context, owner) end)

      try do
        assert_receive {:invoice_locked, payment_pid}, 5_000
        assert payment_pid == payment.pid

        assert {:error, reason} =
                 InvoiceWorkflow.perform_action(
                   tenant,
                   context.invoice,
                   :void,
                   options(context.actor, :void, "void-with-settlement", context.invoice.id)
                 )

        assert inspect(reason) =~ "invoice_busy"
        assert counts(tenant.id) == before_void
        # The NOWAIT error aborts its transaction. The public workflow must have
        # rolled it back, leaving this same checked-out connection usable.
        assert Repo.query!("SELECT 1").rows == [[1]]

        send(payment.pid, :settle)
        assert {:ok, payment_result} = Task.await(payment, 15_000)

        Repo.with_tenant(tenant.id, fn ->
          assert Repo.get!(Payment, payment_result.document_id).status == :completed
          assert Repo.get!(Invoice, context.invoice.id).payment_status == :paid

          assert Repo.aggregate(
                   from(edge in DocumentEdge, where: edge.tenant_id == ^tenant.id),
                   :count
                 ) == 1
        end)

        after_payment = counts(tenant.id)

        assert {:error, reason} =
                 InvoiceWorkflow.perform_action(
                   tenant,
                   context.invoice,
                   :void,
                   options(context.actor, :void, "void-with-settlement", context.invoice.id)
                 )

        assert inspect(reason) =~ "invoice_has_settlements"
        assert counts(tenant.id) == after_payment

        Repo.with_tenant(tenant.id, fn ->
          bill = Repo.get!(Invoice, context.invoice.id)
          assert bill.approval_status == :approved
          assert Decimal.eq?(bill.amount_paid, 100)
        end)
      after
        send(payment.pid, :cancel)
        Task.shutdown(payment, :brutal_kill)
      end
    after
      cleanup(tenant)
    end
  end

  defp cleanup(tenant) do
    TenantsFixtures.delete_committed_tenant!(tenant.id)
    TenantContext.clear()
  end

  defp settle_after_release(context, owner) do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    TenantContext.put(context.tenant.id)

    try do
      Repo.transaction(fn ->
        # Keep the tenant selected through COMMIT, when reciprocal-link
        # constraints read the accepted versions and mutations under RLS.
        TenantContext.put(context.tenant.id)

        Repo.one!(
          from(invoice in Invoice,
            where: invoice.tenant_id == ^context.tenant.id and invoice.id == ^context.invoice.id,
            lock: "FOR UPDATE"
          )
        )

        send(owner, {:invoice_locked, self()})

        receive do
          :settle -> settle(context, "100")
          :cancel -> :cancelled
        after
          15_000 -> raise "Timed out waiting to finish settlement"
        end
      end)
      |> Repo.unwrap_transaction()
    after
      TenantContext.clear()
      Sandbox.checkin(Repo)
    end
  end

  defp settle(context, amount) do
    PaymentWorkflow.process(
      context.tenant,
      %{
        "customer_id" => context.customer.id,
        "amount" => amount,
        "currency" => "USD",
        "occurred_at" => "2026-07-30T08:00:00Z",
        "payment_method" => "ach",
        "deposit_to_account_id" => context.cash.id,
        "status" => "completed",
        "approval_status" => "approved",
        "allocations" => [
          %{
            "allocation_id" => Ecto.UUID.generate(),
            "invoice_id" => context.invoice.id,
            "amount" => amount,
            "allocated_at" => "2026-07-30T08:00:00Z"
          }
        ]
      },
      options(context.actor, :create, "settlement-#{amount}")
    )
  end

  defp invoice_context(tenant) do
    # Each workflow owns its transaction, as it does after authenticated ingress.
    TenantContext.with(tenant.id, fn ->
      customer =
        Finance.create_canonical_customer!(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "manual",
              "source_id" => Ecto.UUID.generate(),
              "name" => "Void Race Customer",
              "currency" => "USD"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      actor =
        Actor.for_api_client(tenant,
          api_client_id: Ecto.UUID.generate(),
          api_client_name: "Void Race Test",
          scopes: ["finance:read", "finance:write"]
        )

      accounts =
        Repo.all(from(account in Account, where: account.tenant_id == ^tenant.id))
        |> Map.new(&{&1.slot, &1})

      revenue = Map.fetch!(accounts, "revenue")
      cash = Map.fetch!(accounts, "cash")
      source_id = Ecto.UUID.generate()

      assert {:ok, created} =
               InvoiceWorkflow.process(
                 tenant,
                 %{
                   "invoice_id" => source_id,
                   "source_id" => source_id,
                   "source_system" => "api",
                   "customer_id" => customer.id,
                   "currency" => "USD",
                   "total_amount" => "100",
                   "issued_at" => "2026-07-30T08:00:00Z",
                   "balance_due" => "100",
                   "amount_paid" => "0",
                   "document_date" => "2026-07-30",
                   "effective_date" => "2026-07-30",
                   "approval_status" => "draft",
                   "status" => "draft",
                   "lines" => [
                     %{
                       "line_key" => "race-line",
                       "line_ref" => "race-line",
                       "account_id" => revenue.id,
                       "description" => "Race fixture",
                       "amount" => "100",
                       "quantity" => "1",
                       "unit_amount" => "100",
                       "line_type" => "product"
                     }
                   ]
                 },
                 options(actor, :create, "create-race-bill")
               )

      bill = Repo.with_tenant(tenant.id, fn -> Repo.get!(Invoice, created.document_id) end)

      assert {:ok, submitted} =
               InvoiceWorkflow.perform_action(
                 tenant,
                 bill,
                 :submit,
                 options(actor, :submit, "submit-race-bill", bill.id)
               )

      assert {:ok, approved} =
               InvoiceWorkflow.perform_action(
                 tenant,
                 submitted,
                 :approve,
                 options(actor, :approve, "approve-race-bill", bill.id)
               )

      %{tenant: tenant, actor: actor, customer: customer, invoice: approved, cash: cash}
    end)
  end

  defp options(actor, action, key, target_id \\ nil) do
    provenance = [
      surface: :api,
      action: action,
      idempotency_key: key,
      correlation_id: key,
      executor_id: "invoice-void-concurrency"
    ]

    provenance =
      if target_id, do: Keyword.put(provenance, :target_document_id, target_id), else: provenance

    [
      actor: actor,
      actor_provenance: provenance,
      reactor_async?: false,
      workflow_tracking?: false,
      quarantine?: false
    ]
  end

  defp counts(tenant_id) do
    Repo.with_tenant(tenant_id, fn ->
      %{
        versions:
          Repo.aggregate(
            from(version in CanonicalVersion, where: version.tenant_id == ^tenant_id),
            :count
          ),
        mutations:
          Repo.aggregate(
            from(mutation in CanonicalMutation, where: mutation.tenant_id == ^tenant_id),
            :count
          ),
        payments:
          Repo.aggregate(
            from(payment in Payment, where: payment.tenant_id == ^tenant_id),
            :count
          ),
        jobs:
          Repo.aggregate(
            from(job in Oban.Job,
              where: fragment("?->>'tenant_id' = ?", job.args, ^tenant_id)
            ),
            :count
          )
      }
    end)
  end
end

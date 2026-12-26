# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.SettlementPostingTest do
  @moduledoc """
  A settlement records a new invoice or bill version without changing what it
  posts. These tests cover its posting jobs after a period close and when they
  run out of order.
  """
  use Backfill.DataCase, async: false

  import Ecto.Query

  alias Backfill.{AccountsFixtures, Actor, Repo, TenantsFixtures}
  alias Backfill.Domains.{Finance, Ledger, Platform}
  alias Backfill.Ledger.Queries.{CustomerBalance, VendorBalance}

  alias Backfill.Inbound.Finance.{
    BillPaymentWorkflow,
    CreditMemoWorkflow,
    InvoiceWorkflow,
    PaymentWorkflow,
    VendorBillWorkflow,
    VendorCreditWorkflow
  }

  alias Backfill.Ledger.Reports.AgingHistory
  alias Backfill.Policies.Engine
  alias Backfill.Resources.{CanonicalVersion, QuarantineRecord}

  alias Backfill.Resources.Finance.{
    Account,
    BillPayment,
    CreditMemo,
    Invoice,
    JournalEntry,
    JournalEntryLine,
    Payment,
    VendorBill,
    VendorCredit
  }

  alias Backfill.Resources.Inbox.Task, as: InboxTask
  alias Backfill.Test.TenantRecords
  alias Backfill.Testing.{Audit, StepAdapter}

  @moduletag sandbox_isolation: "REPEATABLE READ"
  @cutoff ~D[2026-01-31]
  @audits Audit.default_checks() --
            ["operations.cursors_consistent", "operations.no_unexpected_egress"]

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    opts = [tenant: tenant.id, authorize?: false]

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Settlement Customer",
            "currency" => "USD"
          }
        },
        opts
      )

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Settlement Vendor",
          currency: "USD"
        },
        opts
      )

    connection =
      Platform.create_connection!(
        %{
          connector: "test",
          connection_id: Ecto.UUID.generate(),
          label: "Settlements",
          enabled: true,
          config: %{}
        },
        opts
      )

    account = fn slot ->
      TenantRecords.one!(tenant.id, from(a in Account, where: a.slot == ^slot)).id
    end

    %{
      tenant: tenant,
      actor: Actor.new(user, tenant, membership),
      customer: customer,
      vendor: vendor,
      connection: connection,
      cash: account.("cash"),
      offset: %{invoice: account.("revenue"), vendor_bill: account.("expense")}
    }
  end

  test "one backdated allocation rejects the whole receipt and preserves closing balances", ctx do
    first = document!(ctx, :invoice)
    second = document!(ctx, :invoice)
    close!(ctx)

    payload =
      february_receipt(ctx, "completed", "60", [
        %{"invoice_id" => first.id, "amount" => "20", "allocated_at" => "2026-02-10T00:00:00Z"},
        %{"invoice_id" => second.id, "amount" => "40", "allocated_at" => "2026-01-31T00:00:00Z"}
      ])

    opts = options(ctx, :create, ~D[2026-02-10])

    assert {:error, {:processing_failed, %{detail: %{type: :period_closed, entry_date: @cutoff}}}} =
             PaymentWorkflow.process(ctx.tenant, payload, opts)

    assert Finance.list_canonical_payments!(tenant: ctx.tenant.id, authorize?: false) == []
    assert [_] = versions(ctx, first)
    assert [_] = versions(ctx, second)

    Repo.with_tenant(ctx.tenant.id, fn ->
      {snapshots, _} = AgingHistory.open_documents(ctx.tenant.id, :invoice, @cutoff)
      assert length(snapshots) == 2
      assert Enum.all?(snapshots, &Decimal.equal?(&1.balance_due, "100"))
    end)
  end

  test "a pending allocation first affects aging when confirmed in an open period", ctx do
    invoice = document!(ctx, :invoice)
    close!(ctx)

    payload =
      february_receipt(ctx, "pending", "40", [
        %{"invoice_id" => invoice.id, "amount" => "40", "allocated_at" => "2026-01-31T00:00:00Z"}
      ])

    payment = submit!(ctx, PaymentWorkflow, Payment, payload, ~D[2026-02-10])
    assert [_] = versions(ctx, invoice)
    opts = options(ctx, :complete, ~D[2026-02-11], target_document_id: payment.id)
    assert {:ok, %{status: :completed}} = PaymentWorkflow.confirm(ctx.tenant, payment, opts)

    Repo.with_tenant(ctx.tenant.id, fn ->
      for {date, due} <- [{@cutoff, "100"}, {~D[2026-02-10], "100"}, {~D[2026-02-11], "60"}] do
        assert {[snapshot], _} = AgingHistory.open_documents(ctx.tenant.id, :invoice, date)
        assert Decimal.equal?(snapshot.balance_due, due)
      end
    end)
  end

  test "a withdrawal cannot change aging on its closed acceptance date", ctx do
    invoice = document!(ctx, :invoice)
    payment = payment!(ctx, :invoice, invoice, "40", ~D[2026-02-10])
    close!(ctx)
    opts = options(ctx, :void, @cutoff, target_document_id: payment.id)

    assert {:error, {:processing_failed, %{detail: %{type: :period_closed, entry_date: @cutoff}}}} =
             PaymentWorkflow.perform_action(ctx.tenant, payment, :void, opts)

    assert fetch!(ctx, Payment, payment.id).status == :completed
    assert Decimal.equal?(fetch!(ctx, Invoice, invoice.id).balance_due, "60")
  end

  for kind <- [:invoice, :vendor_bill] do
    test "a payment and its void after close post for a closed #{kind}", context do
      document = document!(context, unquote(kind))
      original = active_entry!(context, document)
      close!(context)

      payment = payment!(context, unquote(kind), document, "40", ~D[2026-02-10])
      assert_settled!(context, original, document)

      void_payment!(context, unquote(kind), payment, ~D[2026-02-12])
      assert_settled!(context, original, document)
    end

    test "a partial credit and its void after close post for a closed #{kind}", context do
      document = document!(context, unquote(kind))
      credit = credit!(context, unquote(kind), "30")
      original = active_entry!(context, document)
      close!(context)

      apply_credit!(context, unquote(kind), credit, document, "20", ~D[2026-02-10])
      assert_settled!(context, original, document)

      void_credit!(context, unquote(kind), credit, ~D[2026-02-12])
      assert_settled!(context, original, document)
    end

    test "another settlement posts after a second close for a #{kind}", context do
      document = document!(context, unquote(kind))
      original = active_entry!(context, document)
      close!(context)
      payment!(context, unquote(kind), document, "40", ~D[2026-02-10])
      close!(context, ~D[2026-02-28])

      payment!(context, unquote(kind), document, "20", ~D[2026-03-05])
      assert_settled!(context, original, document)
      assert active_entry!(context, document).entry_date == ~D[2026-03-01]
    end

    test "a settlement void in reopened books counts a #{kind} once", context do
      document = document!(context, unquote(kind))
      original = active_entry!(context, document)
      close!(context)
      payment = payment!(context, unquote(kind), document, "40", ~D[2026-02-10])
      assert active_entry!(context, document).entry_date == ~D[2026-02-01]
      close!(context, ~D[2025-12-31])

      void_payment!(context, unquote(kind), payment, ~D[2026-02-12])
      assert_settled!(context, original, document)
      assert active_entry!(context, document).entry_date == original.entry_date
    end

    test "settlement jobs that run newest first keep one #{kind} posting", context do
      document = document!(context, unquote(kind))
      original = active_entry!(context, document)
      settled = length(versions(context, document))

      for amount <- ["10", "20", "30"],
          do: submit_payment!(context, unquote(kind), document, amount, ~D[2026-02-10])

      [newest | older] = context |> versions(document) |> Enum.drop(settled) |> Enum.reverse()
      assert length(older) == 2

      assert {:ok, [ok: %{status: :completed}]} = Engine.run_for_canonical(newest)
      for version <- older, do: assert_skipped!(version)

      assert_settled!(context, original, document)
      assert active_entry!(context, document).canonical_document_version_id == newest.id

      Repo.with_tenant(context.tenant.id, fn ->
        refute Repo.exists?(QuarantineRecord)
        refute Repo.exists?(from(t in InboxTask, where: t.task_type == :import_error))
      end)
    end
  end

  test "empty canonical allocations keep a receipt unapplied despite legacy metadata", ctx do
    receipt = %{
      "customer_id" => ctx.customer.id,
      "deposit_to_account_id" => ctx.cash,
      "occurred_at" => "2026-02-10T00:00:00Z"
    }

    unapplied_payment!(ctx, PaymentWorkflow, Payment, receipt)
    balance = CustomerBalance.balance(ctx.tenant.id, ctx.customer.id)
    assert Decimal.eq?(balance.unapplied_payments, "40")
    assert Decimal.eq?(balance.net_balance, "-40")
  end

  test "empty canonical allocations keep a vendor payment unapplied despite legacy metadata",
       ctx do
    payment = %{
      "vendor_id" => ctx.vendor.id,
      "approval_status" => "approved",
      "payment_date" => "2026-02-10",
      "payment_method" => "ach"
    }

    unapplied_payment!(ctx, BillPaymentWorkflow, BillPayment, payment)
    balance = VendorBalance.balance(ctx.tenant.id, ctx.vendor.id)
    assert Decimal.eq?(balance.unapplied_payments, "40")
    assert Decimal.eq?(balance.net_balance, "-40")
  end

  defp unapplied_payment!(ctx, workflow, resource, fields) do
    payload =
      Map.merge(fields, %{
        "amount" => "40",
        "currency" => "USD",
        "status" => "completed",
        "allocations" => [],
        "metadata" => %{"allocations" => %{"legacy" => "40"}}
      })

    payment =
      submit!(ctx, workflow, resource, payload, ~D[2026-02-10], atomic_payment_application?: true)

    drain!(ctx)
    [version] = versions(ctx, payment)
    assert version.payload["allocations"] == []
    assert version.payload["metadata"]["allocations"] == %{"legacy" => "40"}
  end

  defp assert_skipped!(version) do
    assert {:ok, :skipped_superseded_version} = Engine.run_for_canonical(version)

    assert {:ok, %{results: [%{policy_results: [%{status: :skipped, reason: reason}]}]}} =
             Engine.replay_policies(version.tenant_id, [version.id])

    assert reason == :skipped_superseded_version
  end

  defp versions(context, document) do
    Repo.with_tenant(context.tenant.id, fn ->
      Repo.all(
        from(v in CanonicalVersion,
          where: v.document_id == ^document.id,
          order_by: v.version_sequence
        )
      )
    end)
  end

  # The invoice or bill still nets to one January posting, and the latest
  # version owns the entry that carries it.
  defp assert_settled!(context, original, document) do
    drain!(context)
    entry = active_entry!(context, document)
    head = TenantRecords.one!(context.tenant.id, head_query(document))
    assert entry.canonical_document_version_id == head.id

    posted = net(context, from(e in JournalEntry, where: e.id == ^original.id))
    assert map_size(posted) == 2

    for date <- [@cutoff, ~D[2026-12-31]] do
      assert posted ==
               net(
                 context,
                 from(e in JournalEntry,
                   where: e.canonical_document_id == ^document.id and e.entry_date <= ^date,
                   where: e.status in [:posted, :reversed]
                 )
               )
    end

    for date <- [@cutoff, ~D[2026-02-28]] do
      report = Audit.run(context.tenant, @audits, as_of: date)
      failed = Enum.reject(report["checks"], &(&1["status"] == "passed"))
      assert failed == [], inspect({date, failed}, pretty: true)
    end
  end

  defp head_query(document),
    do: from(v in CanonicalVersion, where: v.document_id == ^document.id and v.latest)

  defp active_entry!(context, document) do
    TenantRecords.one!(
      context.tenant.id,
      from(e in JournalEntry,
        where: e.canonical_document_id == ^document.id and e.status == :posted,
        where: is_nil(e.reverses_entry_id)
      )
    )
  end

  defp net(context, entries) do
    Repo.with_tenant(context.tenant.id, fn ->
      Repo.all(
        from(l in JournalEntryLine,
          join: e in subquery(entries),
          on: e.id == l.journal_entry_id,
          select: {l.account_id, l.debit_amount, l.credit_amount}
        )
      )
    end)
    |> Enum.group_by(&elem(&1, 0), fn {_, debit, credit} ->
      Decimal.sub(debit || 0, credit || 0)
    end)
    |> Map.new(fn {id, amounts} ->
      {id, amounts |> Enum.reduce(&Decimal.add/2) |> Decimal.round(2)}
    end)
  end

  defp close!(context, through \\ @cutoff) do
    assert {:ok, _} =
             StepAdapter.run(
               "period.close",
               %{"through" => Date.to_iso8601(through)},
               context
             )
  end

  defp drain!(context), do: assert({:ok, _} = StepAdapter.run("jobs.drain", %{}, context))

  defp document!(context, kind) do
    {workflow, resource, extra} =
      case kind do
        :invoice ->
          {InvoiceWorkflow, Invoice,
           %{
             "invoice_id" => Ecto.UUID.generate(),
             "customer_id" => context.customer.id,
             "balance_due" => "100",
             "issued_at" => "2026-01-05T00:00:00Z",
             "due_at" => "2026-02-15T00:00:00Z"
           }}

        :vendor_bill ->
          {VendorBillWorkflow, VendorBill,
           %{
             "bill_id" => Ecto.UUID.generate(),
             "vendor_id" => context.vendor.id,
             "amount_remaining" => "100",
             "bill_date" => "2026-01-05",
             "due_date" => "2026-02-15"
           }}
      end

    payload =
      context
      |> terms(kind, "100")
      |> Map.merge(%{"payment_status" => "unpaid", "amount_paid" => "0"})
      |> Map.merge(extra)

    document = process!(context, workflow, resource, payload, ~D[2026-01-05])
    if kind == :vendor_bill, do: approve_bill!(context, document), else: document
  end

  # A bill starts as a draft. Aging reports it once it is approved.
  defp approve_bill!(context, bill) do
    opts = options(context, :post, ~D[2026-01-05], target_document_id: bill.id)
    assert {:ok, _} = VendorBillWorkflow.process(context.tenant, bill, opts)
    drain!(context)
    fetch!(context, VendorBill, bill.id)
  end

  defp credit!(context, kind, amount) do
    {workflow, resource, extra} =
      case kind do
        :invoice ->
          {CreditMemoWorkflow, CreditMemo,
           %{
             "customer_id" => context.customer.id,
             "subtotal" => amount,
             "issued_at" => "2026-01-05T00:00:00Z"
           }}

        :vendor_bill ->
          {VendorCreditWorkflow, VendorCredit,
           %{
             "credit_id" => Ecto.UUID.generate(),
             "vendor_id" => context.vendor.id,
             "application_status" => "open",
             "credit_date" => "2026-01-05"
           }}
      end

    payload = context |> terms(kind, amount) |> Map.merge(extra)
    process!(context, workflow, resource, payload, ~D[2026-01-05])
  end

  defp terms(context, kind, amount) do
    %{
      "source_system" => "api",
      "connection_id" => context.connection.id,
      "document_number" => Ecto.UUID.generate(),
      "status" => "approved",
      "approval_status" => "approved",
      "currency" => "USD",
      "total_amount" => amount,
      "document_date" => "2026-01-05",
      "effective_date" => "2026-01-05",
      "lines" => [
        %{
          "line_key" => "service",
          "line_ref" => "service",
          "line_type" => "service",
          "description" => "Service",
          "account_id" => context.offset[kind],
          "quantity" => "1",
          "unit_amount" => amount,
          "amount" => amount,
          "taxable_amount" => amount
        }
      ]
    }
  end

  defp february_receipt(ctx, status, amount, allocations) do
    %{
      "amount" => amount,
      "currency" => "USD",
      "status" => status,
      "customer_id" => ctx.customer.id,
      "deposit_to_account_id" => ctx.cash,
      "occurred_at" => "2026-02-10T00:00:00Z",
      "allocations" => allocations
    }
  end

  defp payment!(context, kind, document, amount, date) do
    payment = submit_payment!(context, kind, document, amount, date)
    drain!(context)
    payment
  end

  defp submit_payment!(context, kind, document, amount, date) do
    day = Date.to_iso8601(date)

    {workflow, resource, payload} =
      case kind do
        :invoice ->
          {PaymentWorkflow, Payment,
           %{
             "customer_id" => context.customer.id,
             "deposit_to_account_id" => context.cash,
             "occurred_at" => day <> "T00:00:00Z",
             "allocations" => [
               %{
                 "invoice_id" => document.id,
                 "amount" => amount,
                 "allocated_at" => day <> "T00:00:00Z"
               }
             ]
           }}

        :vendor_bill ->
          {BillPaymentWorkflow, BillPayment,
           %{
             "vendor_id" => context.vendor.id,
             "approval_status" => "approved",
             "payment_date" => day,
             "payment_method" => "ach",
             "allocations" => [
               %{
                 "allocation_id" => Ecto.UUID.generate(),
                 "bill_id" => document.id,
                 "amount" => amount,
                 "allocated_on" => day
               }
             ]
           }}
      end

    payload =
      Map.merge(payload, %{"amount" => amount, "currency" => "USD", "status" => "completed"})

    submit!(context, workflow, resource, payload, date, atomic_payment_application?: true)
  end

  defp process!(context, workflow, resource, payload, date) do
    document = submit!(context, workflow, resource, payload, date)
    drain!(context)
    document
  end

  defp submit!(context, workflow, resource, payload, date, extra \\ []) do
    opts = options(context, :create, date) ++ extra
    assert {:ok, %{document_id: id}} = workflow.process(context.tenant, payload, opts)
    fetch!(context, resource, id)
  end

  defp void_payment!(context, :invoice, payment, date) do
    opts = options(context, :void, date, target_document_id: payment.id)
    assert {:ok, _} = PaymentWorkflow.perform_action(context.tenant, payment, :void, opts)
  end

  defp void_payment!(context, :vendor_bill, payment, date) do
    opts = options(context, :void, date, target_document_id: payment.id)
    assert {:ok, _} = BillPaymentWorkflow.delete(context.tenant, payment, :void, opts)
  end

  defp credit_modules(:invoice), do: {CreditMemoWorkflow, CreditMemo}
  defp credit_modules(:vendor_bill), do: {VendorCreditWorkflow, VendorCredit}

  defp apply_credit!(context, kind, credit, document, amount, date) do
    {workflow, resource} = credit_modules(kind)
    credit = fetch!(context, resource, credit.id)
    opts = options(context, :apply, date, target_document_id: credit.id)

    assert {:ok, _} =
             workflow.apply_credit(
               context.tenant,
               credit,
               %{document.id => Decimal.new(amount)},
               opts
             )
  end

  defp void_credit!(context, kind, credit, date) do
    {workflow, resource} = credit_modules(kind)
    credit = fetch!(context, resource, credit.id)
    opts = options(context, :void, date, target_document_id: credit.id)
    assert {:ok, _} = workflow.perform_action(context.tenant, credit, :void, opts)
  end

  defp fetch!(context, resource, id),
    do: Repo.with_tenant(context.tenant.id, fn -> Repo.get!(resource, id) end)

  defp options(context, action, date, extra \\ []) do
    [
      actor: context.actor,
      actor_provenance:
        [
          surface: :api,
          action: action,
          idempotency_key: Ecto.UUID.generate(),
          accepted_at: DateTime.new!(date, ~T[12:00:00.000000], "Etc/UTC"),
          executor_id: "settlement-posting-test",
          executor_version: "test-v1",
          executor_digest: String.duplicate("d", 64)
        ] ++ extra,
      quarantine?: false,
      reactor_async?: false
    ]
  end
end

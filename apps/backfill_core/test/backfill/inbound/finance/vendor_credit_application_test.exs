# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.VendorCreditApplicationTest do
  use Backfill.DataCase, async: false

  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Provenance.Specs.VendorBill, as: VendorBillSpec
  alias Backfill.Provenance.Specs.VendorCredit, as: VendorCreditSpec

  if GlMutationRegistry.registered_spec?(VendorBillSpec) and
       GlMutationRegistry.registered_spec?(VendorCreditSpec) do
    import Ecto.Query

    alias Backfill.{AccountsFixtures, TenantsFixtures}
    alias Backfill.Actor
    alias Backfill.Domains.{Ledger, Procurement}

    alias Backfill.Inbound.Finance.{
      BillPaymentWorkflow,
      VendorBillWorkflow,
      VendorCreditWorkflow
    }

    alias Backfill.Repo

    alias Backfill.Resources.{
      CanonicalMutation,
      CanonicalVersion,
      DocumentEdge,
      LedgerMutationGroup
    }

    alias Backfill.Resources.Finance.{Account, JournalEntryLine, VendorBill, VendorCredit}
    alias Backfill.Testing.Audit.Reports
    alias Backfill.Testing.StepAdapter

    setup do
      tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})

      account =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "vendor-credit-application-#{System.unique_integer([:positive])}",
            name: "Vendor Credit Application Expense",
            type: "expense",
            sub_type: "operating_expense",
            active: true
          },
          tenant: tenant.id,
          authorize?: false
        )

      vendor =
        Ledger.create_canonical_vendor!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "vendor-credit-application-vendor-#{System.unique_integer([:positive])}",
            name: "Application Vendor",
            currency: "USD"
          },
          tenant: tenant.id,
          authorize?: false
        )

      {user, _tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
      actor = Actor.new(user, tenant, tenant_user)

      %{account: account, actor: actor, tenant: tenant, vendor: vendor}
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "creating a credit on a posted bill settles exactly once and void restores the balance",
         context do
      bill = post_bill!(context)
      {payload, opts} = bill_credit(context, bill, "30")
      assert {:ok, result} = VendorCreditWorkflow.process(context.tenant, payload, opts)
      credit = tenant_get!(context.tenant.id, VendorCredit, result.document_id)
      assert credit.approval_status == :approved
      assert credit.application_status == :applied
      assert Decimal.equal?(credit.amount_applied, "30")
      assert Decimal.equal?(credit.amount_remaining, "0")

      assert_bill_balance(bill, "70")

      edge = application_edge!(context.tenant.id, credit.id, bill.id)
      assert edge.metadata["vendor_credit_mutation_id"] == result.mutation_id

      child_id = edge.metadata["vendor_bill_mutation_id"]
      child = tenant_get!(context.tenant.id, CanonicalMutation, child_id)

      assert child.root_mutation_id == result.mutation_id
      assert child.mutation_group_id == result.mutation_group_id

      counts = mutation_counts(context.tenant.id)
      assert {:ok, retry} = VendorCreditWorkflow.process(context.tenant, payload, opts)
      assert retry.document_id == credit.id
      assert retry.mutation_id == result.mutation_id

      changed = Map.put(payload, "description", "Different reason")
      assert {:error, _} = VendorCreditWorkflow.process(context.tenant, changed, opts)

      assert mutation_counts(context.tenant.id) == counts

      drain!(context)
      check = ap_check(context, ~D[2026-08-01])
      assert check["status"] == "passed"
      assert Decimal.equal?(check["actual"]["aging_total"], "70")
      assert Decimal.equal?(check["actual"]["unapplied_vendor_credits"], "0")

      assert {:ok, _} =
               VendorCreditWorkflow.perform_action(
                 context.tenant,
                 credit,
                 :void,
                 dated_opts(context, credit, :void, ~U[2026-08-02 12:00:00.000000Z])
               )

      assert_bill_balance(bill, "100")
      withdrawn = application_edge!(context.tenant.id, credit.id, bill.id)
      assert withdrawn.metadata["application_status"] == "withdrawn"

      drain!(context)
      check = ap_check(context, ~D[2026-08-01])
      assert Decimal.equal?(check["actual"]["aging_total"], "100")
      assert check["status"] == "passed", inspect(check)
    end

    for {period, expected} <- [{:open, 0}, {:closed, 30}] do
      @tag sandbox_isolation: "REPEATABLE READ"
      test "late vendor credit approval and reversal respect the #{period} posting period",
           context do
        payload = credit_payload(context, "late", "30") |> Map.put("approval_status", "draft")

        opts = [
          actor: context.actor,
          actor_provenance: command_provenance(:vendor_credit, :create, nil, Ecto.UUID.generate())
        ]

        assert {:ok, %{document_id: id}} =
                 VendorCreditWorkflow.process(context.tenant, payload, opts)

        for action <- [:submit, :approve] do
          credit = tenant_get!(context.tenant.id, VendorCredit, id)
          opts = dated_opts(context, credit, action, ~U[2026-08-04 12:00:00.000000Z])

          assert {:ok, _} =
                   VendorCreditWorkflow.perform_action(context.tenant, credit, action, opts)
        end

        drain!(context)
        cutoff = ~D[2026-07-31]
        check = ap_check(context, cutoff)
        assert Decimal.equal?(check["actual"]["unapplied_vendor_credits"], "30")
        assert check["status"] == "passed", inspect(check)

        if unquote(period) == :closed do
          Repo.with_tenant(context.tenant.id, fn ->
            Repo.update_all(
              from(t in Backfill.Resources.Tenant, where: t.id == ^context.tenant.id),
              set: [books_closed_through: cutoff]
            )
          end)
        end

        credit = tenant_get!(context.tenant.id, VendorCredit, id)
        opts = dated_opts(context, credit, :void, ~U[2026-08-05 12:00:00.000000Z])
        assert {:ok, _} = VendorCreditWorkflow.perform_action(context.tenant, credit, :void, opts)
        drain!(context)

        for {date, expected} <- [{cutoff, unquote(expected)}, {Date.add(cutoff, 1), 0}] do
          check = ap_check(context, date)
          assert Decimal.equal?(check["actual"]["unapplied_vendor_credits"], expected)
          assert check["status"] == "passed", inspect({date, check})
        end
      end
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "only a matching server-owned UI create can settle a vendor bill", context do
      bill = post_bill!(context)
      {payload, opts} = bill_credit(context, bill, "30")

      for invalid <- [
            %{"vendor_id" => Ecto.UUID.generate()},
            %{"bill_id" => Ecto.UUID.generate()},
            %{"currency" => "EUR"},
            %{"approval_status" => "draft"},
            %{"total_amount" => "NaN"},
            %{"total_amount" => "0"},
            %{"total_amount" => "0.001"}
          ] do
        assert {:error, _} =
                 VendorCreditWorkflow.process(context.tenant, Map.merge(payload, invalid), opts)
      end

      manual = %{context.tenant | posting_mode: :require_approval}

      assert {:error, :vendor_credit_approval_required} =
               VendorCreditWorkflow.process(manual, payload, opts)

      for untrusted <- [
            Keyword.delete(opts, :actor_provenance),
            put_in(opts, [:actor_provenance, :surface], :api),
            Keyword.put(opts, :apply_to_bill, %{bill | tenant_id: Ecto.UUID.generate()})
          ] do
        assert {:error, _} = VendorCreditWorkflow.process(context.tenant, payload, untrusted)
      end

      standalone = Keyword.delete(opts, :apply_to_bill)
      spoofed = Map.put(payload, "apply_to_bill", bill.id)
      assert {:ok, result} = VendorCreditWorkflow.process(context.tenant, spoofed, standalone)
      credit = tenant_get!(context.tenant.id, VendorCredit, result.document_id)
      assert credit.application_status == :open
      assert_bill_balance(bill, "100")
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "a direct application cannot settle a bill using a draft credit", context do
      bill = post_bill!(context)
      {payload, opts} = bill_credit(context, bill, "30")
      draft = Map.put(payload, "approval_status", "draft")
      standalone = Keyword.delete(opts, :apply_to_bill)
      assert {:ok, result} = VendorCreditWorkflow.process(context.tenant, draft, standalone)
      credit = tenant_get!(context.tenant.id, VendorCredit, result.document_id)
      assert credit.approval_status == :draft
      counts = mutation_counts(context.tenant.id)
      apply_opts = actor_opts(context.actor, credit.id, :apply, Ecto.UUID.generate())

      assert {:error, {:processing_failed, %{detail: %{message: message}}}} =
               VendorCreditWorkflow.apply_credit(
                 context.tenant,
                 credit,
                 %{bill.id => "30"},
                 apply_opts
               )

      assert message =~ "vendor_credit_approval_required"
      assert mutation_counts(context.tenant.id) == counts
      assert_bill_balance(bill, "100")
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "a stale, overdrawn or failed settlement leaves no new credit, mutation or edge",
         context do
      draft = create_bill!(context, "draft", "100")
      {draft_payload, draft_opts} = bill_credit(context, draft, "30")

      assert_failed_credit(context, draft_payload, draft_opts, :vendor_credit_bill_changed)

      bill = post_bill!(context)
      {payload, opts} = bill_credit(context, bill, "30")
      {excess, excess_opts} = bill_credit(context, bill, "101")
      counts = mutation_counts(context.tenant.id)
      stale = %{bill | updated_at: DateTime.add(bill.updated_at, -1, :second)}

      assert_failed_credit(
        context,
        excess,
        excess_opts,
        :vendor_credit_allocation_exceeds_vendor_bill_balance
      )

      assert_failed_credit(
        context,
        payload,
        Keyword.put(opts, :apply_to_bill, stale),
        :vendor_credit_bill_changed
      )

      fault = {:after_vendor_bill, bill.id}

      assert_failed_credit(
        context,
        payload,
        opts ++ [vendor_credit_application_fault: fault],
        :vendor_credit_application_fault
      )

      assert mutation_counts(context.tenant.id) == counts

      refute Repo.with_tenant(context.tenant.id, fn ->
               Repo.exists?(
                 from(credit in VendorCredit, where: credit.tenant_id == ^context.tenant.id)
               )
             end)

      assert_bill_balance(bill, "100")
    end

    test "apply, retry, and unapply project reciprocal edges and causal VendorBill children",
         context do
      bill = create_bill!(context, "bill-a", "100")
      credit = create_credit!(context, "credit-a", "100")

      apply_key = Ecto.UUID.generate()
      apply_opts = actor_opts(context.actor, credit.id, :apply, apply_key)

      assert {:ok, applied} =
               VendorCreditWorkflow.apply_credit(
                 context.tenant,
                 credit,
                 %{bill.id => Decimal.new("60")},
                 apply_opts
               )

      assert Decimal.equal?(applied.amount_applied, Decimal.new("60"))
      assert Decimal.equal?(applied.amount_remaining, Decimal.new("40"))
      assert applied.application_status == :partially_applied

      edge = application_edge!(context.tenant.id, applied.id, bill.id)
      assert edge.metadata["application_status"] == "active"
      assert edge.metadata["amount"] == "60"

      root =
        tenant_get!(
          context.tenant.id,
          CanonicalMutation,
          edge.metadata["vendor_credit_mutation_id"]
        )

      child =
        tenant_get!(
          context.tenant.id,
          CanonicalMutation,
          edge.metadata["vendor_bill_mutation_id"]
        )

      group = tenant_get!(context.tenant.id, LedgerMutationGroup, root.mutation_group_id)
      assert group.actor_id == context.actor.user.id
      assert group.initiator_id == context.actor.user.id
      assert child.causation_mutation_id == root.id
      assert child.root_mutation_id == root.id
      assert child.mutation_group_id == root.mutation_group_id
      assert child.command["semantic_action"] == "update_payment_balance"
      assert child.command["payment_evidence"]["state"]["source_document_id"] == applied.id
      assert child.command["payment_evidence"]["state"]["application_id"] == edge.source_ref

      settled_bill = tenant_get!(context.tenant.id, VendorBill, bill.id)
      assert Decimal.equal?(settled_bill.amount_paid, Decimal.new("60"))
      assert Decimal.equal?(settled_bill.amount_remaining, Decimal.new("40"))
      assert settled_bill.payment_status == :partially_paid

      counts = mutation_counts(context.tenant.id)

      assert {:ok, retried} =
               with_rls_role(fn ->
                 Repo.clear_tenant()

                 VendorCreditWorkflow.apply_credit(
                   context.tenant,
                   credit,
                   %{bill.id => Decimal.new("60")},
                   apply_opts
                 )
               end)

      assert retried.id == applied.id

      assert mutation_counts(context.tenant.id) == counts

      unapply_key = Ecto.UUID.generate()

      assert {:ok, unapplied} =
               VendorCreditWorkflow.unapply_credit(
                 context.tenant,
                 applied,
                 bill.id,
                 actor_opts(context.actor, applied.id, :unapply, unapply_key)
               )

      assert Decimal.equal?(unapplied.amount_applied, Decimal.new("0"))
      assert Decimal.equal?(unapplied.amount_remaining, Decimal.new("100"))
      assert unapplied.application_status == :open

      withdrawn = application_edge!(context.tenant.id, unapplied.id, bill.id)
      assert withdrawn.metadata["application_status"] == "withdrawn"

      reopened_bill = tenant_get!(context.tenant.id, VendorBill, bill.id)
      assert Decimal.equal?(reopened_bill.amount_paid, Decimal.new("0"))
      assert Decimal.equal?(reopened_bill.amount_remaining, Decimal.new("100"))
      assert reopened_bill.payment_status == :unpaid
    end

    test "cross-tenant and injected application faults roll back root, edge, and bill balance",
         context do
      bill = create_bill!(context, "bill-rollback", "100")
      credit = create_credit!(context, "credit-rollback", "100")
      other_tenant = TenantsFixtures.tenant_fixture()

      assert {:error, :tenant_mismatch} =
               VendorCreditWorkflow.apply_credit(
                 other_tenant,
                 credit,
                 %{bill.id => Decimal.new("25")},
                 actor_opts(context.actor, credit.id, :apply, Ecto.UUID.generate())
               )

      before_credit = tenant_get!(context.tenant.id, VendorCredit, credit.id)
      before_bill = tenant_get!(context.tenant.id, VendorBill, bill.id)

      assert {:error, _reason} =
               VendorCreditWorkflow.apply_credit(
                 context.tenant,
                 credit,
                 %{bill.id => Decimal.new("25")},
                 actor_opts(context.actor, credit.id, :apply, Ecto.UUID.generate()) ++
                   [vendor_credit_application_fault: {:after_edge, bill.id}]
               )

      Repo.with_tenant(context.tenant.id, fn ->
        refute Repo.exists?(
                 from(edge in DocumentEdge,
                   where:
                     edge.tenant_id == ^context.tenant.id and
                       edge.source_document_id == ^credit.id and
                       edge.target_document_id == ^bill.id
                 )
               )
      end)

      after_credit = tenant_get!(context.tenant.id, VendorCredit, credit.id)
      after_bill = tenant_get!(context.tenant.id, VendorBill, bill.id)
      assert after_credit.amount_applied == before_credit.amount_applied
      assert after_credit.amount_remaining == before_credit.amount_remaining
      assert after_bill.amount_paid == before_bill.amount_paid
      assert after_bill.amount_remaining == before_bill.amount_remaining
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "AP reconciles unused vendor credit at each application and withdrawal cutoff",
         context do
      bill = post_bill!(context)
      credit = create_credit!(context, "audit", "30")
      drain!(context)

      partial = apply_credit!(context, credit, bill, "12.50", ~U[2026-08-01 12:00:00.000000Z])

      assert {:ok, withdrawn} =
               VendorCreditWorkflow.unapply_credit(
                 context.tenant,
                 partial,
                 bill.id,
                 dated_opts(context, credit, :unapply, ~U[2026-08-03 12:00:00.000000Z])
               )

      drain!(context)
      apply_credit!(context, withdrawn, bill, "30", ~U[2026-08-05 12:00:00.000000Z])

      # Read every cutoff after full allocation. Today's remaining credit is zero.
      assert ap_check(context, ~D[2026-07-29])["status"] == "passed"

      for {date, gross, control, unused} <- [
            {~D[2026-07-30], "100", "70", "30"},
            {~D[2026-08-01], "87.50", "70", "17.50"},
            {~D[2026-08-03], "100", "70", "30"},
            {~D[2026-08-05], "70", "70", "0"}
          ] do
        check = ap_check(context, date)
        assert Decimal.equal?(check["actual"]["aging_total"], gross)
        assert Decimal.equal?(check["expected"]["ap_control"], control)
        assert check["status"] == "passed", inspect({date, check})
        assert Decimal.equal?(check["actual"]["unapplied_vendor_credits"], unused)
        assert Decimal.equal?(check["actual"]["net_payables"], control)
      end
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "a credit can exceed open bills and an unposted draft is excluded", context do
      tenant_id = context.tenant.id

      draft =
        Procurement.create_vendor_credit!(
          %{
            tenant_id: tenant_id,
            vendor_id: context.vendor.id,
            credit_date: ~D[2026-07-30],
            currency: "EUR",
            total_amount: Decimal.new("50")
          },
          tenant: tenant_id,
          authorize?: false
        )

      assert draft.approval_status == :draft
      create_credit!(context, "standalone", "30")
      drain!(context)

      check = ap_check(context, ~D[2026-07-30])
      assert Decimal.equal?(check["actual"]["aging_total"], "0")
      assert Decimal.equal?(check["expected"]["ap_control"], "-30")
      assert check["status"] == "passed"
      assert Decimal.equal?(check["actual"]["net_payables"], "-30")
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "AP separates unapplied bill payments from unused vendor credit at each cutoff",
         context do
      bill = post_bill!(context)
      credit = create_credit!(context, "combined", "30")
      drain!(context)
      apply_credit!(context, credit, bill, "12.50", ~U[2026-08-01 12:00:00.000000Z])

      payload = %{
        "payment_id" => "BP-audit",
        "vendor_id" => context.vendor.id,
        "payment_date" => "2026-08-02",
        "payment_method" => "ach",
        "status" => "completed",
        "currency" => "USD",
        "amount" => "20",
        "allocations" => [
          %{"bill_id" => bill.id, "amount" => "20", "allocated_on" => "2026-08-02"}
        ]
      }

      payment = pay!(context, payload, ~U[2026-08-02 12:00:00.000000Z], nil)
      version = tenant_get!(context.tenant.id, CanonicalVersion, payment.document_version_id)

      edit =
        version.payload
        |> Map.put("payment_id", payload["payment_id"])
        |> put_in(["allocations", Access.at(0), "amount"], "14.99")

      pay!(context, edit, ~U[2026-08-04 12:00:00.000000Z], payment.document_id)

      # The edit releases $5.01 from the bill without changing the cash payment.
      for {date, gross, control, unapplied} <- [
            {~D[2026-08-04], "72.51", "50", "5.01"},
            {~D[2026-08-02], "67.50", "50", "0"},
            {~D[2026-08-01], "87.50", "70", "0"}
          ] do
        check = ap_check(context, date)
        assert Decimal.equal?(check["actual"]["aging_total"], gross)
        assert Decimal.equal?(check["expected"]["ap_control"], control)
        assert check["status"] == "passed", inspect({date, check})
        assert Decimal.equal?(check["actual"]["unapplied_vendor_credits"], "17.50")
        assert Decimal.equal?(check["actual"]["unapplied_bill_payments"], unapplied)
        assert Decimal.equal?(check["actual"]["net_payables"], control)
      end

      increase_bill_posting_by_cent!(context.tenant.id)
      check = ap_check(context, ~D[2026-08-04])
      assert check["status"] == "failed"
      assert Decimal.equal?(check["expected"]["ap_control"], "50.01")
      assert Decimal.equal?(check["actual"]["net_payables"], "50")
    end

    @tag sandbox_isolation: "REPEATABLE READ"
    test "unused vendor credit cannot hide a one-cent AP control error", context do
      bill = post_bill!(context)
      credit = create_credit!(context, "mismatch", "30")
      drain!(context)
      apply_credit!(context, credit, bill, "12.50", ~U[2026-08-01 12:00:00.000000Z])

      increase_bill_posting_by_cent!(context.tenant.id)
      check = ap_check(context, ~D[2026-08-01])
      assert check["status"] == "failed"
      assert Decimal.equal?(check["expected"]["ap_control"], "70.01")
      assert Decimal.equal?(check["actual"]["aging_total"], "87.50")
    end

    defp pay!(context, payload, accepted_at, target_id) do
      action = if target_id, do: :update, else: :create
      provenance = command_provenance(:bill_payment, action, target_id, Ecto.UUID.generate())

      assert {:ok, result} =
               BillPaymentWorkflow.process(context.tenant, payload,
                 actor: context.actor,
                 actor_provenance: Keyword.put(provenance, :accepted_at, accepted_at),
                 quarantine?: false
               )

      drain!(context)
      result
    end

    defp increase_bill_posting_by_cent!(tenant_id) do
      Repo.with_tenant(tenant_id, fn ->
        line_id =
          Repo.one!(
            from(line in JournalEntryLine,
              join: account in Account,
              on: account.id == line.account_id and account.tenant_id == ^tenant_id,
              join: entry in assoc(line, :journal_entry),
              where: line.tenant_id == ^tenant_id and account.slot == "ap",
              where: entry.status == :posted and line.functional_credit_amount == 100,
              select: line.id
            )
          )

        assert {1, nil} =
                 Repo.update_all(
                   from(line in JournalEntryLine, where: line.id == ^line_id),
                   inc: [functional_credit_amount: Decimal.new("0.01")]
                 )
      end)
    end

    defp post_bill!(context) do
      draft = create_bill!(context, "audit", "100")
      drain!(context)
      provenance = command_provenance(:vendor_bill, :post, draft.id, Ecto.UUID.generate())

      assert {:ok, posted} =
               VendorBillWorkflow.process(context.tenant, draft,
                 actor: context.actor,
                 actor_provenance:
                   Keyword.put(provenance, :accepted_at, ~U[2026-07-30 12:00:00.000000Z])
               )

      drain!(context)
      posted
    end

    defp ap_check(context, date) do
      id = context.tenant.id
      Repo.with_tenant(id, fn -> Reports.ap_reconciles(id, date) end)
    end

    defp drain!(context) do
      assert {:ok, _} = StepAdapter.run("jobs.drain", %{}, context)
    end

    defp dated_opts(context, credit, action, accepted_at) do
      context.actor
      |> actor_opts(credit.id, action, Ecto.UUID.generate())
      |> put_in([:actor_provenance, :accepted_at], accepted_at)
    end

    defp apply_credit!(context, credit, bill, amount, accepted_at) do
      assert {:ok, applied} =
               VendorCreditWorkflow.apply_credit(
                 context.tenant,
                 credit,
                 %{bill.id => Decimal.new(amount)},
                 dated_opts(context, credit, :apply, accepted_at)
               )

      drain!(context)
      applied
    end

    defp create_bill!(context, suffix, amount) do
      payload = %{
        "vendor_id" => context.vendor.id,
        "document_number" => "VB-#{suffix}",
        "currency" => "USD",
        "total_amount" => amount,
        "amount_paid" => "0",
        "amount_remaining" => amount,
        "status" => "approved",
        "approval_status" => "approved",
        "payment_status" => "unpaid",
        "document_date" => "2026-07-30",
        "effective_date" => "2026-07-30",
        "bill_date" => "2026-07-30",
        "lines" => [line("bill-#{suffix}", context.account.id, amount)]
      }

      key = Ecto.UUID.generate()

      assert {:ok, %{document_id: id}} =
               VendorBillWorkflow.process(
                 context.tenant,
                 payload,
                 actor: context.actor,
                 actor_provenance: command_provenance(:vendor_bill, :create, nil, key),
                 quarantine?: false
               )

      tenant_get!(context.tenant.id, VendorBill, id)
    end

    defp assert_bill_balance(bill, expected) do
      updated = tenant_get!(bill.tenant_id, VendorBill, bill.id)
      assert Decimal.equal?(updated.amount_remaining, expected)
    end

    defp assert_failed_credit(context, payload, opts, reason) do
      assert {:error, {:processing_failed, %{detail: %{message: message}}}} =
               VendorCreditWorkflow.process(context.tenant, payload, opts)

      assert message =~ to_string(reason)
    end

    defp bill_credit(context, bill, amount) do
      payload =
        credit_payload(context, "bill", amount)
        |> Map.put("bill_id", bill.id)
        |> Map.put("applied_document_currency", bill.currency)

      provenance =
        command_provenance(:vendor_credit, :create, nil, Ecto.UUID.generate())
        |> Keyword.merge(surface: :ui, accepted_at: ~U[2026-08-01 12:00:00.000000Z])

      {payload, [actor: context.actor, actor_provenance: provenance, apply_to_bill: bill]}
    end

    defp credit_payload(context, suffix, amount) do
      %{
        "credit_id" => "VC-#{suffix}",
        "vendor_id" => context.vendor.id,
        "document_number" => "VC-#{suffix}",
        "currency" => "USD",
        "total_amount" => amount,
        "status" => "approved",
        "approval_status" => "approved",
        "application_status" => "open",
        "document_date" => "2026-07-30",
        "effective_date" => "2026-07-30",
        "credit_date" => "2026-07-30",
        "lines" => [line("credit-#{suffix}", context.account.id, amount)]
      }
    end

    defp create_credit!(context, suffix, amount) do
      payload = credit_payload(context, suffix, amount)
      key = Ecto.UUID.generate()

      assert {:ok, %{document_id: id}} =
               VendorCreditWorkflow.process(
                 context.tenant,
                 payload,
                 actor: context.actor,
                 actor_provenance: command_provenance(:vendor_credit, :create, nil, key),
                 quarantine?: false
               )

      tenant_get!(context.tenant.id, VendorCredit, id)
    end

    defp actor_opts(actor, target_id, action, key) do
      [
        actor: actor,
        actor_provenance: command_provenance(:vendor_credit, action, target_id, key)
      ]
    end

    defp command_provenance(resource, action, target_id, key) do
      provenance = [
        surface: :api,
        action: action,
        idempotency_scope: "#{resource}:api:application-test",
        idempotency_key: key,
        correlation_id: key,
        executor_id: "#{__MODULE__}:#{action}"
      ]

      if target_id,
        do: Keyword.put(provenance, :target_document_id, target_id),
        else: provenance
    end

    defp line(key, account_id, amount) do
      %{
        "line_key" => key,
        "line_ref" => key,
        "line_type" => "product",
        "description" => "Vendor credit application",
        "amount" => amount,
        "currency" => "USD",
        "quantity" => "1",
        "unit_amount" => amount,
        "account_id" => account_id,
        "account_code" => nil,
        "tax_amount" => "0",
        "taxable_amount" => amount,
        "tax_rate" => "0",
        "discount_amount" => "0",
        "dimensions" => %{},
        "metadata" => %{}
      }
    end

    defp tenant_get!(tenant_id, resource, id),
      do: Repo.with_tenant(tenant_id, fn -> Repo.get!(resource, id) end)

    defp mutation_counts(tenant_id) do
      Repo.with_tenant(tenant_id, fn ->
        {Repo.aggregate(where(CanonicalMutation, tenant_id: ^tenant_id), :count),
         Repo.aggregate(where(DocumentEdge, tenant_id: ^tenant_id), :count)}
      end)
    end

    defp application_edge!(tenant_id, credit_id, bill_id) do
      Repo.with_tenant(tenant_id, fn ->
        DocumentEdge
        |> where(
          [edge],
          edge.tenant_id == ^tenant_id and edge.source_document_id == ^credit_id and
            edge.target_document_id == ^bill_id and edge.edge_type == :settles
        )
        |> Repo.one!()
      end)
    end
  else
    test "the vendor credit spec requires the vendor bill spec to be registered" do
      refute GlMutationRegistry.registered_spec?(VendorCreditSpec)
    end
  end
end

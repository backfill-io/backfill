# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Provenance.SettlementInvariantsTest do
  use Backfill.DataCase, async: true

  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Domains.{Finance, Inbox, Ledger, Workflow}

  alias Backfill.Inbound.Finance.{
    BillPaymentWorkflow,
    CreditMemoWorkflow,
    InvoiceWorkflow,
    PaymentWorkflow,
    VendorBillWorkflow
  }

  alias Backfill.Inbox.{PolicyFailureRetry, TaskGenerator}
  alias Backfill.LedgerCI.ExecutionManifests
  alias Backfill.Policies.{Config, Registry}
  alias Backfill.Repo

  alias Backfill.Resources.{
    CanonicalMutation,
    CanonicalVersion,
    DocumentEdge,
    LedgerMutationGroup,
    PolicyRun
  }

  alias Backfill.Resources.Finance.{
    Account,
    BillPayment,
    CreditMemo,
    Invoice,
    JournalEntry,
    JournalEntryLine,
    Payment,
    VendorBill
  }

  alias Backfill.TenantContext
  alias Backfill.TenantsFixtures
  alias Backfill.Testing.Audit.Reports
  alias Backfill.Workers.{PolicyFailureRetryWorker, RunPoliciesWorker}

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    TenantContext.put(tenant.id)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Settlement customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Settlement vendor",
          currency: "USD"
        },
        tenant: tenant.id,
        authorize?: false
      )

    accounts =
      Repo.with_tenant(tenant.id, fn ->
        Repo.all(from(a in Account, where: a.tenant_id == ^tenant.id)) |> Map.new(&{&1.slot, &1})
      end)

    %{
      tenant: tenant,
      actor: Actor.new(user, tenant, membership),
      customer: customer,
      vendor: vendor,
      cash: Map.fetch!(accounts, "cash"),
      revenue: Map.fetch!(accounts, "revenue"),
      expense: Map.fetch!(accounts, "expense")
    }
  end

  for kind <- [:invoice, :vendor_bill] do
    @kind kind

    test "#{kind}: pending, completion, withdrawal and replay preserve exact settlement effects",
         c do
      document = create_document(c, @kind)
      payload = payment_payload(c, @kind, document, "40") |> Map.put("status", "pending")
      opts = options(c, :create)
      assert {:ok, pending} = payment_workflow(@kind).process(c.tenant, payload, opts)
      assert_balance(c, @kind, document.id, "0", "100")
      assert edges(c, pending.document_id) == []
      baseline = counts(c)
      assert {:ok, replay} = payment_workflow(@kind).process(c.tenant, payload, opts)
      assert replay.mutation_id == pending.mutation_id
      assert counts(c) == baseline

      payment = get(c, payment_resource(@kind), pending.document_id)
      assert {:ok, _} = complete_payment(c, @kind, payment)
      assert_balance(c, @kind, document.id, "40", "60")
      assert [edge] = edges(c, payment.id)
      assert edge.metadata["application_status"] == "active"

      # A status update away from completed withdraws rather than silently
      # leaving the previous completed allocation active.
      assert {:ok, _} = update_payment(c, @kind, payment, %{"status" => "pending"})
      assert_balance(c, @kind, document.id, "0", "100")
      assert [edge] = edges(c, payment.id)
      assert edge.metadata["application_status"] == "withdrawn"
      assert {:ok, _} = complete_payment(c, @kind, get(c, payment_resource(@kind), payment.id))
      assert_balance(c, @kind, document.id, "40", "60")

      void_opts = options(c, :delete, payment.id)
      assert {:ok, _} = remove_payment(c, @kind, payment, :delete, void_opts)
      assert_balance(c, @kind, document.id, "0", "100")
      after_delete = counts(c)
      assert {:ok, _} = remove_payment(c, @kind, payment, :delete, void_opts)
      assert counts(c) == after_delete
    end

    test "#{kind}: currency and allocation units fail before any accepted side effects", c do
      usd = create_document(c, @kind)
      eur = create_document(c, @kind, "EUR")

      scenarios = [
        {payment_payload(c, @kind, eur, "100"), "allocation_currency_mismatch"},
        {payment_payload(c, @kind, usd, "100") |> Map.put("currency", "EUR"),
         "allocation_currency_mismatch"},
        {payment_payload(c, @kind, usd, "100")
         |> update_in(["allocations", Access.at(0)], &Map.put(&1, "document_amount", "50")),
         "allocation_amount_mismatch"},
        {payment_payload(c, @kind, usd, "100")
         |> update_in(["allocations", Access.at(0)], &Map.put(&1, "historical_rate", "1")),
         "allocation_valuation_unsupported"}
      ]

      for {payload, error} <- scenarios do
        before = counts(c)

        assert {:error, reason} =
                 payment_workflow(@kind).process(c.tenant, payload, options(c, :create))

        assert inspect(reason) =~ error
        assert counts(c) == before
        assert_balance(c, @kind, usd.id, "0", "100")
        assert_balance(c, @kind, eur.id, "0", "100")
      end
    end

    test "#{kind}: imported paid amounts must be reconciled before native allocations", c do
      payload =
        document_payload(c, @kind, "USD")
        |> Map.merge(%{
          "status" => "approved",
          "approval_status" => "approved",
          "payment_status" => "partially_paid",
          "amount_paid" => "40",
          "balance_due" => "60",
          "amount_remaining" => "60"
        })

      assert {:ok, imported} =
               document_workflow(@kind).process(c.tenant, payload,
                 reactor_async?: false,
                 quarantine?: false
               )

      document = get(c, document_resource(@kind), imported.document_id)
      assert_balance(c, @kind, document.id, "40", "60")
      before = counts(c)

      assert {:error, reason} =
               payment_workflow(@kind).process(
                 c.tenant,
                 payment_payload(c, @kind, document, "20"),
                 options(c, :create)
               )

      assert inspect(reason) =~ "settlement_projection_unreconciled"
      assert counts(c) == before
      assert_balance(c, @kind, document.id, "40", "60")
    end

    test "#{kind}: void and delete reject partial settlements and work after withdrawal", c do
      document = create_document(c, @kind)

      assert {:ok, payment} =
               payment_workflow(@kind).process(
                 c.tenant,
                 payment_payload(c, @kind, document, "40"),
                 options(c, :create)
               )

      before = counts(c)

      for action <- [:void, :delete] do
        assert {:error, reason} = document_action(c, @kind, document, action)
        assert inspect(reason) =~ "has_settlements"
        assert counts(c) == before
        assert_balance(c, @kind, document.id, "40", "60")
      end

      assert {:ok, _} =
               remove_payment(
                 c,
                 @kind,
                 get(c, payment_resource(@kind), payment.document_id),
                 :void,
                 options(c, :void, payment.document_id)
               )

      assert {:ok, _} = document_action(c, @kind, document, :void)
      assert get(c, document_resource(@kind), document.id).approval_status == :void
      assert head(c, document.id).version_type == :tombstone
    end

    test "#{kind}: payments cannot settle a voided document, including pending completion", c do
      document = create_document(c, @kind)

      assert {:ok, pending} =
               payment_workflow(@kind).process(
                 c.tenant,
                 payment_payload(c, @kind, document, "40") |> Map.put("status", "pending"),
                 options(c, :create)
               )

      assert {:ok, _} = document_action(c, @kind, document, :void)
      before = counts(c)

      assert {:error, reason} =
               payment_workflow(@kind).process(
                 c.tenant,
                 payment_payload(c, @kind, document, "40"),
                 options(c, :create)
               )

      assert inspect(reason) =~ "voided_payment_forbidden"
      assert counts(c) == before
      payment = get(c, payment_resource(@kind), pending.document_id)
      assert {:error, reason} = complete_payment(c, @kind, payment)
      assert inspect(reason) =~ "voided_payment_forbidden"
      assert counts(c) == before
      assert get(c, payment_resource(@kind), pending.document_id).status == :pending
      assert_balance(c, @kind, document.id, "0", "100")
    end

    test "#{kind}: replacement edits preserve live paid amounts and cannot bypass void guard",
         c do
      document = create_document(c, @kind)

      old_payload =
        head(c, document.id).payload
        |> Map.put(if(@kind == :invoice, do: "invoice_id", else: "bill_id"), document.source_id)

      assert {:ok, _} =
               payment_workflow(@kind).process(
                 c.tenant,
                 payment_payload(c, @kind, document, "40"),
                 options(c, :create)
               )

      assert {:ok, _} =
               document_workflow(@kind).process(
                 c.tenant,
                 Map.put(old_payload, "document_number", "EDITED"),
                 options(c, :update, document.id)
               )

      assert_balance(c, @kind, document.id, "40", "60")

      for attrs <- [%{"approval_status" => "void", "status" => "void"}, %{"currency" => "EUR"}] do
        before = counts(c)

        assert {:error, reason} =
                 document_workflow(@kind).process(
                   c.tenant,
                   Map.merge(head(c, document.id).payload, attrs)
                   |> Map.put(
                     if(@kind == :invoice, do: "invoice_id", else: "bill_id"),
                     document.source_id
                   ),
                   options(c, :update, document.id)
                 )

        assert inspect(reason) =~ "has_settlements"
        assert counts(c) == before
        assert get(c, document_resource(@kind), document.id).approval_status == :approved
      end
    end

    @tag sandbox_isolation: "repeatable read"
    test "#{kind}: queued policy work follows payment lifecycle and ignores stale versions", c do
      document = create_document(c, @kind)
      payload = payment_payload(c, @kind, document, "40") |> Map.put("status", "pending")

      assert {:ok, created} =
               payment_workflow(@kind).process(c.tenant, payload, options(c, :create))

      payment = get(c, payment_resource(@kind), created.document_id)
      pending = head(c, payment.id)
      assert :ok = run_policy(pending)
      assert payment_journals(c, payment.id) == []

      assert {:ok, _} = complete_payment(c, @kind, payment)
      completed = head(c, payment.id)
      assert :ok = run_policy(pending)
      assert payment_journals(c, payment.id) == []
      assert :ok = run_policy(completed)
      assert [first] = active_payment_journals(c, payment.id)
      assert first.status == :posted
      assert first.canonical_document_version_id == completed.id
      assert :ok = run_policy(completed)
      assert active_payment_journals(c, payment.id) == [first]

      update_payload =
        completed.payload
        |> Map.put("payment_id", payment.source_id)
        |> Map.put("metadata", %{"memo" => "Reviewed payment"})

      update_opts = options(c, :update, payment.id)

      assert {:ok, edited} =
               payment_workflow(@kind).process(c.tenant, update_payload, update_opts)

      accepted = counts(c)

      assert {:ok, replay} =
               payment_workflow(@kind).process(c.tenant, update_payload, update_opts)

      assert replay.mutation_id == edited.mutation_id
      assert counts(c) == accepted
      edited_version = head(c, payment.id)
      assert :ok = run_policy(completed)
      assert active_payment_journals(c, payment.id) == [first]
      assert :ok = run_policy(edited_version)
      assert [replacement] = active_payment_journals(c, payment.id)
      assert replacement.canonical_document_version_id == edited_version.id

      assert {:ok, _} = update_payment(c, @kind, payment, %{"status" => "pending"})
      assert :ok = run_policy(head(c, payment.id))
      assert active_payment_journals(c, payment.id) == []
      assert :ok = run_policy(edited_version)
      assert active_payment_journals(c, payment.id) == []

      assert {:ok, _} = complete_payment(c, @kind, get(c, payment_resource(@kind), payment.id))
      latest_completed = head(c, payment.id)
      assert :ok = run_policy(latest_completed)
      assert [_] = active_payment_journals(c, payment.id)

      assert {:ok, _} =
               remove_payment(
                 c,
                 @kind,
                 get(c, payment_resource(@kind), payment.id),
                 :void,
                 options(c, :void, payment.id)
               )

      tombstone = head(c, payment.id)
      assert :ok = run_policy(tombstone)
      assert active_payment_journals(c, payment.id) == []
      assert :ok = run_policy(latest_completed)
      assert :ok = run_policy(pending)
      assert :ok = run_policy(tombstone)
      assert active_payment_journals(c, payment.id) == []
    end

    @tag sandbox_isolation: "repeatable read"
    test "#{kind}: exact failed policy retry posts a current completed payment only once", c do
      document = create_document(c, @kind)

      assert {:ok, result} =
               payment_workflow(@kind).process(
                 c.tenant,
                 payment_payload(c, @kind, document, "40"),
                 options(c, :create)
               )

      version = head(c, result.document_id)
      {failed_run, task} = failed_policy_task(c, version)

      assert {:ok, job} =
               PolicyFailureRetry.enqueue(c.tenant, task.id, c.actor, %{
                 request_id: Ecto.UUID.generate(),
                 session_digest: String.duplicate("d", 64)
               })

      assert :ok = PolicyFailureRetryWorker.perform(%Oban.Job{args: job.args})
      assert [journal] = active_payment_journals(c, result.document_id)
      assert journal.status == :posted
      assert journal.canonical_document_version_id == version.id
      refute Repo.get(PolicyRun, failed_run.id)
      assert Inbox.get_task!(task.id, tenant: c.tenant.id, actor: c.actor).status == :resolved

      assert :ok = PolicyFailureRetryWorker.perform(%Oban.Job{args: job.args})
      assert :ok = run_policy(version)
      assert active_payment_journals(c, result.document_id) == [journal]
      assert_balance(c, @kind, document.id, "40", "60")
    end

    test "#{kind}: historical voided documents retain legitimate settlement withdrawal", c do
      document = create_document(c, @kind)

      assert {:ok, result} =
               payment_workflow(@kind).process(
                 c.tenant,
                 payment_payload(c, @kind, document, "40"),
                 options(c, :create)
               )

      # Reproduce persisted state from the old lifecycle bug; do not rewrite the
      # immutable accepted versions or re-execute their historical side effects.
      resource = document_resource(@kind)

      Repo.with_tenant(c.tenant.id, fn ->
        Repo.update_all(
          from(d in resource, where: d.tenant_id == ^c.tenant.id and d.id == ^document.id),
          set: [approval_status: :void]
        )
      end)

      payment = get(c, payment_resource(@kind), result.document_id)

      assert {:ok, _} =
               update_payment(c, @kind, payment, %{
                 "amount" => "20",
                 "allocations" => [%{"amount" => "20"}]
               })

      assert_balance(c, @kind, document.id, "20", "80")

      assert {:ok, _} =
               remove_payment(
                 c,
                 @kind,
                 get(c, payment_resource(@kind), payment.id),
                 :void,
                 options(c, :void, payment.id)
               )

      assert_balance(c, @kind, document.id, "0", "100")
      assert get(c, document_resource(@kind), document.id).approval_status == :void
    end
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "AR deducts only the unallocated receipt at the reporting cutoff", c do
    invoice = create_document(c, :invoice)
    assert :ok = run_policy(head(c, invoice.id))
    receipt_date = Enum.max([~D[2026-10-01], Date.utc_today()], Date)
    allocation_date = Date.add(receipt_date, 1)

    payload =
      payment_payload(c, :invoice, invoice, "40")
      |> Map.put("amount", "45.01")
      |> Map.put("occurred_at", Date.to_iso8601(receipt_date) <> "T08:00:00Z")
      |> put_in(
        ["allocations", Access.at(0), "allocated_at"],
        Date.to_iso8601(allocation_date) <> "T08:00:00Z"
      )

    assert {:ok, receipt} = PaymentWorkflow.process(c.tenant, payload, options(c, :create))
    assert :ok = run_policy(head(c, receipt.document_id))

    for {date, gross, unapplied} <- [
          {allocation_date, "60", "5.01"},
          {receipt_date, "100", "45.01"}
        ] do
      check = ar_check(c, date)
      assert Decimal.eq?(check["actual"]["aging_total"], gross)
      assert Decimal.eq?(check["expected"]["ar_control"], "54.99")
      assert check["status"] == "passed", inspect({date, check})
      assert Decimal.eq?(check["actual"]["unapplied_payments"], unapplied)
      assert Decimal.eq?(check["actual"]["net_receivables"], "54.99")
    end

    # The unused amount comes from the payment, independently of the control line.
    [entry] = active_payment_journals(c, receipt.document_id)

    Repo.with_tenant(c.tenant.id, fn ->
      assert {1, nil} =
               Repo.update_all(
                 from(line in JournalEntryLine,
                   where: line.tenant_id == ^c.tenant.id and line.journal_entry_id == ^entry.id,
                   where: line.functional_credit_amount > 0
                 ),
                 inc: [functional_credit_amount: Decimal.new("0.01")]
               )
    end)

    check = ar_check(c, allocation_date)
    assert check["status"] == "failed"
    assert Decimal.eq?(check["expected"]["ar_control"], "54.98")
    assert Decimal.eq?(check["actual"]["net_receivables"], "54.99")
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "a standalone receipt can leave negative AR until it is voided", c do
    payload = payment_payload(c, :invoice, %{id: nil}, "25") |> Map.put("allocations", [])
    opts = Keyword.put(options(c, :create), :atomic_payment_application?, true)
    assert {:ok, receipt} = PaymentWorkflow.process(c.tenant, payload, opts)
    assert :ok = run_policy(head(c, receipt.document_id))
    cutoff = Enum.max([~D[2026-10-01], Date.utc_today()], Date)
    check = ar_check(c, cutoff)
    assert check["status"] == "passed", inspect(check)
    assert Decimal.eq?(check["actual"]["net_receivables"], "-25")

    payment = get(c, Payment, receipt.document_id)
    assert {:ok, _} = remove_payment(c, :invoice, payment, :void, options(c, :void, payment.id))
    assert :ok = run_policy(head(c, payment.id))
    check = ar_check(c, cutoff)
    assert check["status"] == "passed"
    assert Decimal.eq?(check["actual"]["unapplied_payments"], "0")
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "AR offsets only the unused approved memo at each application and withdrawal cutoff", c do
    invoice = create_document(c, :invoice)
    assert :ok = run_policy(head(c, invoice.id))
    date = Enum.max([~D[2026-10-01], Date.utc_today()], Date)

    memo = issue_credit_memo(c, date, "USD")
    id = memo.id
    # A missing posting must still fail even when aging agrees with the invoice.
    assert ar_check(c, date)["status"] == "failed"
    assert :ok = run_policy(head(c, id))

    dated = fn action, days ->
      at = DateTime.new!(Date.add(date, days), ~T[12:00:00.000000])
      put_in(options(c, action, id), [:actor_provenance, :accepted_at], at)
    end

    assert {:ok, applied} =
             CreditMemoWorkflow.apply_credit(
               c.tenant,
               memo,
               %{invoice.id => "20"},
               dated.(:apply, 1)
             )

    assert {:ok, withdrawn} =
             CreditMemoWorkflow.unapply_credit(c.tenant, applied, invoice.id, dated.(:unapply, 2))

    assert {:ok, _} =
             CreditMemoWorkflow.apply_credit(
               c.tenant,
               withdrawn,
               %{invoice.id => "30"},
               dated.(:apply, 3)
             )

    for {days, gross, unused} <- [{0, 100, 30}, {1, 80, 10}, {2, 100, 30}, {3, 70, 0}] do
      check = ar_check(c, Date.add(date, days))
      assert check["status"] == "passed", inspect({days, check})
      assert Decimal.eq?(check["actual"]["aging_total"], gross)
      assert Decimal.eq?(check["actual"]["unapplied_credit_memos"], unused)
      assert Decimal.eq?(check["actual"]["net_receivables"], 70)
    end
  end

  for {period, expected} <- [{:open, 0}, {:closed, 30}] do
    @tag sandbox_isolation: "REPEATABLE READ"
    test "a credit memo reversal respects the #{period} period at the original cutoff", c do
      date = Date.utc_today()
      memo = issue_credit_memo(c, date, "USD")
      assert :ok = run_policy(head(c, memo.id))
      assert ar_check(c, date)["status"] == "passed"

      if unquote(period) == :closed do
        Repo.with_tenant(c.tenant.id, fn ->
          Repo.update_all(from(t in Backfill.Resources.Tenant, where: t.id == ^c.tenant.id),
            set: [books_closed_through: date]
          )
        end)
      end

      tomorrow = Date.add(date, 1)

      opts =
        put_in(
          options(c, :void, memo.id),
          [:actor_provenance, :accepted_at],
          DateTime.new!(tomorrow, ~T[12:00:00.000000])
        )

      assert {:ok, _} = CreditMemoWorkflow.perform_action(c.tenant, memo, :void, opts)
      assert :ok = run_policy(head(c, memo.id))
      earlier = ar_check(c, date)
      assert Decimal.eq?(earlier["actual"]["unapplied_credit_memos"], unquote(expected))
      assert earlier["status"] == "passed", inspect(earlier)
      check = ar_check(c, tomorrow)
      assert check["status"] == "passed", inspect(check)
      assert Decimal.eq?(check["actual"]["unapplied_credit_memos"], 0)
    end
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "an unvalued foreign credit cannot offset functional AR", c do
    date = Date.utc_today()
    issue_credit_memo(c, date, "EUR")
    assert ar_check(c, Date.add(date, -1))["status"] == "passed"
    check = ar_check(c, date)
    assert check["status"] == "failed"
    refute check["actual"]["functional_totals_complete"]
    assert is_nil(check["actual"]["net_receivables"])
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "approved memos without retained versions make the AR offset unknown", c do
    for status <- ~w(draft pending_approval rejected approved) do
      Backfill.FinanceFixtures.create_canonical_credit_memo!(
        %{
          tenant_id: c.tenant.id,
          customer_id: c.customer.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          status: status,
          currency: "USD",
          total_amount: Decimal.new(30)
        },
        tenant: c.tenant.id,
        authorize?: false
      )

      check = ar_check(c, Date.utc_today())

      if status == "approved" do
        assert check["status"] == "failed"
        refute check["actual"]["functional_totals_complete"]
        assert is_nil(check["actual"]["net_receivables"])
      else
        assert check["status"] == "passed"
      end
    end
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "a later approval credits AR on the accounting date, not the review date", c do
    date = Date.utc_today()
    draft = issue_credit_memo(c, date, "USD", "draft")
    assert ar_check(c, date)["status"] == "passed"
    approve_memo(c, draft, Date.add(date, 1))

    assert ar_check(c, date)["status"] == "failed"
    assert :ok = run_policy(head(c, draft.id))
    check = ar_check(c, date)
    assert check["status"] == "passed", inspect(check)
    assert Decimal.eq?(check["actual"]["unapplied_credit_memos"], 30)
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "a backdated approval uses the edited memo date and amount", c do
    draft = issue_credit_memo(c, ~D[2026-02-02], "USD", "draft")
    approve_edited_memo(c, draft, ~D[2026-01-10])
    check = ar_check(c, ~D[2026-01-31])
    assert Decimal.eq?(check["expected"]["ar_control"], -45)
    assert Decimal.eq?(check["actual"]["unapplied_credit_memos"], 45)
    assert check["status"] == "passed", inspect(check)
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "reversing a memo dated after the cutoff cannot promote an earlier draft", c do
    draft = issue_credit_memo(c, ~D[2026-01-10], "USD", "draft")
    memo = approve_edited_memo(c, draft, ~D[2026-02-02])
    assert ar_check(c, ~D[2026-01-31])["status"] == "passed"

    opts = dated_options(c, :void, memo.id, ~D[2026-02-05])
    assert {:ok, _} = CreditMemoWorkflow.perform_action(c.tenant, memo, :void, opts)

    assert :ok = run_policy(head(c, memo.id))
    check = ar_check(c, ~D[2026-01-31])
    assert Decimal.eq?(check["actual"]["unapplied_credit_memos"], 0)
    assert check["status"] == "passed", inspect(check)
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "a backdated reversal cancels the application without an early withdrawal", c do
    invoice = create_document(c, :invoice)
    assert :ok = run_policy(head(c, invoice.id))
    date = Enum.max([~D[2026-10-01], Date.utc_today()], Date)
    applied_date = Date.add(date, 2)
    void_date = Date.add(date, 4)
    memo = issue_credit_memo(c, date, "USD")
    assert :ok = run_policy(head(c, memo.id))
    apply_opts = dated_options(c, :apply, memo.id, applied_date)

    assert {:ok, applied} =
             CreditMemoWorkflow.apply_credit(c.tenant, memo, %{invoice.id => "20"}, apply_opts)

    assert Decimal.eq?(ar_check(c, applied_date)["actual"]["aging_total"], 80)
    void_opts = dated_options(c, :void, memo.id, void_date)
    assert {:ok, _} = CreditMemoWorkflow.perform_action(c.tenant, applied, :void, void_opts)
    assert :ok = run_policy(head(c, memo.id))

    for cutoff <- [date, applied_date, void_date] do
      check = ar_check(c, cutoff)
      assert Decimal.eq?(check["actual"]["aging_total"], 100)
      assert Decimal.eq?(check["actual"]["unapplied_credit_memos"], 0)
      assert check["status"] == "passed", inspect({cutoff, check})
    end
  end

  defp dated_options(c, action, id, date) do
    put_in(
      options(c, action, id),
      [:actor_provenance, :accepted_at],
      DateTime.new!(date, ~T[12:00:00.000000])
    )
  end

  defp approve_edited_memo(c, draft, date) do
    iso = Date.to_iso8601(date)
    [line] = head(c, draft.id).payload["lines"]

    changes = %{
      "total_amount" => "45",
      "subtotal" => "45",
      "document_date" => iso,
      "effective_date" => iso,
      "issued_at" => iso <> "T08:00:00Z",
      "lines" => [
        Map.merge(line, %{"amount" => "45", "unit_amount" => "45", "taxable_amount" => "45"})
      ]
    }

    opts = dated_options(c, :update, draft.id, ~D[2026-02-03])
    assert {:ok, _} = CreditMemoWorkflow.process(c.tenant, changes, opts)

    approve_memo(c, draft, ~D[2026-02-03])
    assert :ok = run_policy(head(c, draft.id))
    get(c, CreditMemo, draft.id)
  end

  defp approve_memo(c, draft, date) do
    for action <- [:submit, :approve] do
      memo = get(c, CreditMemo, draft.id)
      opts = dated_options(c, action, memo.id, date)
      assert {:ok, _} = CreditMemoWorkflow.perform_action(c.tenant, memo, action, opts)
    end
  end

  defp issue_credit_memo(c, date, currency, approval \\ "approved") do
    payload = %{
      "document_number" => "AR-MEMO",
      "customer_id" => c.customer.id,
      "status" => if(approval == "approved", do: "open", else: approval),
      "approval_status" => approval,
      "currency" => currency,
      "total_amount" => "30",
      "subtotal" => "30",
      "document_date" => Date.to_iso8601(date),
      "effective_date" => Date.to_iso8601(date),
      "issued_at" => Date.to_iso8601(date) <> "T08:00:00Z",
      "lines" => [
        %{
          "line_key" => "credit",
          "line_ref" => "credit",
          "line_type" => "product",
          "account_id" => c.revenue.id,
          "amount" => "30",
          "quantity" => "1",
          "unit_amount" => "30",
          "description" => "Customer credit"
        }
      ]
    }

    assert {:ok, %{document_id: id}} =
             CreditMemoWorkflow.process(c.tenant, payload, options(c, :create))

    get(c, CreditMemo, id)
  end

  defp ar_check(c, date) do
    id = c.tenant.id
    Repo.with_tenant(id, fn -> Reports.ar_reconciles(id, date) end)
  end

  defp create_document(c, kind, currency \\ "USD") do
    assert {:ok, result} =
             document_workflow(kind).process(
               c.tenant,
               document_payload(c, kind, currency),
               options(c, :create)
             )

    document = get(c, document_resource(kind), result.document_id)
    assert {:ok, _} = document_action(c, kind, document, :submit)

    assert {:ok, _} =
             document_action(c, kind, get(c, document_resource(kind), document.id), :approve)

    get(c, document_resource(kind), document.id)
  end

  defp document_payload(c, kind, currency) do
    id = Ecto.UUID.generate()
    account = if kind == :invoice, do: c.revenue, else: c.expense

    common = %{
      "source_id" => id,
      "source_system" => "api",
      "document_number" => id,
      "status" => "draft",
      "approval_status" => "draft",
      "payment_status" => "unpaid",
      "currency" => currency,
      "total_amount" => "100",
      "amount_paid" => "0",
      "document_date" => "2026-10-01",
      "effective_date" => "2026-10-01",
      "billing_address" => %{},
      "shipping_address" => %{},
      "dimensions" => %{},
      "metadata" => %{},
      "lines" => [
        %{
          "line_key" => "line",
          "line_ref" => "line",
          "line_type" => "product",
          "description" => "Settlement service",
          "amount" => "100",
          "quantity" => "1",
          "unit_amount" => "100",
          "account_id" => account.id,
          "tax_amount" => "0",
          "taxable_amount" => "100",
          "tax_rate" => "0",
          "discount_amount" => "0",
          "dimensions" => %{},
          "metadata" => %{}
        }
      ]
    }

    if kind == :invoice do
      Map.merge(common, %{
        "invoice_id" => id,
        "customer_id" => c.customer.id,
        "balance_due" => "100",
        "issued_at" => "2026-10-01T00:00:00Z",
        "due_at" => "2026-10-15T00:00:00Z"
      })
    else
      Map.merge(common, %{
        "bill_id" => id,
        "vendor_id" => c.vendor.id,
        "amount_remaining" => "100",
        "bill_date" => "2026-10-01",
        "due_date" => "2026-10-15"
      })
    end
  end

  defp payment_payload(c, :invoice, document, amount) do
    %{
      "amount" => amount,
      "currency" => "USD",
      "status" => "completed",
      "customer_id" => c.customer.id,
      "deposit_to_account_id" => c.cash.id,
      "occurred_at" => "2026-10-01T08:00:00Z",
      "allocations" => [
        %{
          "invoice_id" => document.id,
          "amount" => amount,
          "allocated_at" => "2026-10-01T08:00:00Z"
        }
      ],
      "metadata" => %{}
    }
  end

  defp payment_payload(c, :vendor_bill, document, amount) do
    %{
      "vendor_id" => c.vendor.id,
      "amount" => amount,
      "currency" => "USD",
      "payment_date" => "2026-10-01",
      "payment_method" => "ach",
      "status" => "completed",
      "approval_status" => "approved",
      "payment_account_id" => c.cash.id,
      "allocations" => [
        %{
          "allocation_id" => Ecto.UUID.generate(),
          "bill_id" => document.id,
          "amount" => amount,
          "allocated_on" => "2026-10-01"
        }
      ],
      "metadata" => %{}
    }
  end

  defp complete_payment(c, :invoice, payment),
    do: PaymentWorkflow.confirm(c.tenant, payment, options(c, :complete, payment.id))

  defp complete_payment(c, :vendor_bill, payment),
    do: update_payment(c, :vendor_bill, payment, %{"status" => "completed"})

  defp update_payment(c, kind, payment, attrs) do
    payload = head(c, payment.id).payload |> Map.put("payment_id", payment.source_id)
    # Preserve the immutable allocation identity when changing only its amount.
    attrs =
      case attrs do
        %{"allocations" => [change]} ->
          Map.put(attrs, "allocations", [Map.merge(hd(payload["allocations"]), change)])

        _ ->
          attrs
      end

    payment_workflow(kind).process(
      c.tenant,
      Map.merge(payload, attrs),
      options(c, :update, payment.id)
    )
  end

  defp document_action(c, :invoice, document, action),
    do:
      InvoiceWorkflow.perform_action(c.tenant, document, action, options(c, action, document.id))

  defp document_action(c, :vendor_bill, document, action),
    do: VendorBillWorkflow.process(c.tenant, document, options(c, action, document.id))

  defp remove_payment(c, :invoice, payment, action, opts),
    do: PaymentWorkflow.perform_action(c.tenant, payment, action, opts)

  defp remove_payment(c, :vendor_bill, payment, action, opts),
    do: BillPaymentWorkflow.delete(c.tenant, payment, action, opts)

  defp document_workflow(:invoice), do: InvoiceWorkflow
  defp document_workflow(:vendor_bill), do: VendorBillWorkflow
  defp payment_workflow(:invoice), do: PaymentWorkflow
  defp payment_workflow(:vendor_bill), do: BillPaymentWorkflow
  defp document_resource(:invoice), do: Invoice
  defp document_resource(:vendor_bill), do: VendorBill
  defp payment_resource(:invoice), do: Payment
  defp payment_resource(:vendor_bill), do: BillPayment

  defp options(c, action, id \\ nil) do
    provenance = [
      surface: :api,
      action: action,
      idempotency_key: Ecto.UUID.generate(),
      executor_id: "settlement-invariants-test"
    ]

    provenance = if id, do: Keyword.put(provenance, :target_document_id, id), else: provenance
    [actor: c.actor, actor_provenance: provenance, quarantine?: false, reactor_async?: false]
  end

  defp get(c, resource, id), do: Repo.with_tenant(c.tenant.id, fn -> Repo.get!(resource, id) end)

  defp head(c, id),
    do:
      Repo.with_tenant(c.tenant.id, fn ->
        Repo.one!(
          from(v in CanonicalVersion,
            where: v.tenant_id == ^c.tenant.id and v.document_id == ^id and v.latest
          )
        )
      end)

  defp edges(c, id),
    do:
      Repo.with_tenant(c.tenant.id, fn ->
        Repo.all(
          from(e in DocumentEdge,
            where:
              e.tenant_id == ^c.tenant.id and e.source_document_id == ^id and
                e.edge_type == :settles
          )
        )
      end)

  defp assert_balance(c, kind, id, paid, remaining) do
    document = get(c, document_resource(kind), id)
    assert Decimal.eq?(document.amount_paid, paid)

    assert Decimal.eq?(
             Map.fetch!(
               document,
               if(kind == :invoice, do: :balance_due, else: :amount_remaining)
             ),
             remaining
           )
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

  defp failed_policy_task(c, version) do
    [policy] =
      version
      |> Registry.list_applicable_to_document()
      |> Registry.resolve_conflicts(version)

    posting_mode = Config.get_posting_mode(policy, c.tenant, version.document_type)
    resolved = ExecutionManifests.resolve(version, policy, c.tenant, posting_mode)

    assert {:ok, %{manifest: manifest}} =
             ExecutionManifests.capture_resolved(
               c.tenant,
               resolved.components,
               resolved.execution_config
             )

    run =
      Workflow.create_policy_run!(
        %{
          tenant_id: c.tenant.id,
          policy_id: policy.id,
          canonical_document_version_id: version.id,
          canonical_document_id: version.document_id,
          manifest_hash: manifest.composite_hash,
          posting_mode: posting_mode
        },
        tenant: c.tenant.id,
        authorize?: false
      )

    assert {:ok, running} = Workflow.run_policy_run(run, tenant: c.tenant.id, authorize?: false)

    assert {:ok, failed} =
             Workflow.fail_policy_run(
               running,
               %{error: %{"message" => "transient policy failure"}},
               tenant: c.tenant.id,
               authorize?: false
             )

    assert {:ok, task} = TaskGenerator.create_from_policy_run(failed, tenant_id: c.tenant.id)
    {failed, task}
  end

  defp payment_journals(c, id) do
    Repo.with_tenant(c.tenant.id, fn ->
      Repo.all(
        from(j in JournalEntry,
          where: j.tenant_id == ^c.tenant.id and j.canonical_document_id == ^id
        )
      )
    end)
  end

  defp active_payment_journals(c, id) do
    Enum.filter(
      payment_journals(c, id),
      &(is_nil(&1.reverses_entry_id) and &1.status in [:draft, :posted, :pending_reversal])
    )
  end

  defp counts(c) do
    Repo.with_tenant(c.tenant.id, fn ->
      %{
        payments: tenant_count(Payment, c.tenant.id),
        bill_payments: tenant_count(BillPayment, c.tenant.id),
        mutations: tenant_count(CanonicalMutation, c.tenant.id),
        versions: tenant_count(CanonicalVersion, c.tenant.id),
        edges: tenant_count(DocumentEdge, c.tenant.id),
        mutation_groups: tenant_count(LedgerMutationGroup, c.tenant.id),
        jobs:
          Repo.aggregate(
            from(j in Oban.Job, where: fragment("?->>'tenant_id' = ?", j.args, ^c.tenant.id)),
            :count
          )
      }
    end)
  end

  defp tenant_count(resource, tenant_id),
    do: Repo.aggregate(from(record in resource, where: record.tenant_id == ^tenant_id), :count)
end

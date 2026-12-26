# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.PostingTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Accounts.User
  alias Backfill.{AccountsFixtures, Actor, FinancialProposals, Repo, TenantsFixtures}
  alias Backfill.Domains.{Banking, Finance, Ledger}
  alias Backfill.FinancialProposals.{Posting, Workspace}
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, DocumentEdge}
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.{InvoiceEmailWorker, RunPoliciesWorker}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag production_shaped: true, tmp_dir: true

  setup %{tmp_dir: dir} = tags do
    for {key, value} <- [storage_backend: :local, local_storage_path: dir] do
      previous = Application.fetch_env(:backfill_core, key)
      Application.put_env(:backfill_core, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:backfill_core, key, old)
          :error -> Application.delete_env(:backfill_core, key)
        end
      end)
    end

    :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    settings = Map.get(tags, :tenant_settings, %{})
    tenant = TenantsFixtures.tenant_fixture(Map.put(settings, :with_default_chart, true))
    {user, _, _, actor} = AccountsFixtures.member_fixture(%{tenant: tenant})

    on_exit(fn ->
      TenantsFixtures.delete_committed_tenant!(tenant.id)
      Repo.delete!(user)
    end)

    client =
      Actor.for_api_client(tenant,
        api_client_id: Ecto.UUID.generate(),
        scopes: ["proposals:write"]
      )

    opts = FinancialProposals.opts(actor)
    [ar] = Ledger.get_account_by_slot!("ar", opts)
    # Both selected accounts differ from the policy defaults for sales and cash.
    [bank] = Ledger.get_account_by_slot!("bank", opts)
    [income] = Ledger.get_account_by_slot!("shipping_income", opts)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Parcel customer",
            "email" => "customer@example.com"
          }
        },
        opts
      )

    %{
      actor: actor,
      client: client,
      tenant_id: tenant.id,
      opts: opts,
      ar: ar.id,
      bank: bank.id,
      income: income.id,
      customer: customer.id
    }
  end

  test "concurrent Inbox and batch approvals of one PDF create a single invoice", ctx do
    original = invoice_request(ctx)
    corrected = put_in(original, ["payload", "document_number"], "F-102")
    {batch, request, incoming} = competing_reviews(ctx, original, corrected)

    # Start the Inbox approval on a separate connection once the batch has
    # reserved its preview and is about to recheck the item.
    inbox =
      Task.async(fn ->
        assert_receive :approve, 5_000
        FinancialProposals.approve(ctx.actor, incoming.id, incoming.digest)
      end)

    assert {:ok, %{items: [review]}} =
             Workspace.execute(ctx.actor, batch.id, request, "approve", fn ->
               send(inbox.pid, :approve)
               :ok
             end)

    case Task.await(inbox) do
      {:ok, _} -> assert review.status == "held"
      {:error, :duplicate_invoice} -> assert review.status == "applied"
    end

    assert [_] = Finance.list_canonical_invoices!(ctx.opts)
    assert [_] = jobs(ctx)
  end

  for source <- [:screenshot, :bank], first <- [:batch, :inbox] do
    test "a #{source} deposit targeting different invoices posts once with #{first} approving first",
         ctx do
      {user, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.actor.tenant})
      on_exit(fn -> Repo.delete!(user) end)
      # Avoid serializing the first payment on creation of the company's API connection.
      ConnectionDefaults.ensure_api_connection_id!(ctx.tenant_id)

      [original, corrected] = competing_receipts(ctx)

      issued_jobs = jobs(ctx)
      for job <- issued_jobs, do: assert(:ok = RunPoliciesWorker.perform(job))

      {batch, request, incoming} =
        competing_payments(unquote(source), ctx, original, corrected)

      execute = fn -> Workspace.execute(ctx.actor, batch.id, request, "approve") end
      approve = fn -> FinancialProposals.approve(other, incoming.id, incoming.digest) end

      assert_overlapping_approvals(unquote(first), execute, approve)

      assert [%{status: :completed, invoice_id: paid}] =
               Finance.list_canonical_payments!(ctx.opts)

      invoices = Finance.list_canonical_invoices!(ctx.opts)

      assert [%{id: ^paid, payment_status: :paid}, %{payment_status: :unpaid}] =
               Enum.sort_by(invoices, & &1.payment_status)

      for job <- jobs(ctx) -- issued_jobs, do: assert(:ok = RunPoliciesWorker.perform(job))
      entries = Ledger.list_journal_entries!(ctx.opts ++ [load: [:lines]])

      assert [entry] =
               Enum.filter(entries, fn e ->
                 e.status == :posted and Enum.any?(e.lines, &(&1.account_id == ctx.bank))
               end)

      assert_pair(entry, ctx.bank, ctx.ar)
    end
  end

  test "equal receipts into separate accounts can be previewed and applied together", ctx do
    [bank, second] = competing_receipts(ctx)
    [cash] = Ledger.get_account_by_slot!("cash", ctx.opts)
    other = put_in(second, ["payload", "deposit_account_id"], cash.id)
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Separate deposits"}, "new")
    changes = Enum.map([bank, other], &Map.delete(&1, "batch_id"))
    assert {:ok, batch} = edit(ctx, batch, changes)
    selection = %{"revision" => batch.revision, "ids" => Enum.map(batch.items, & &1.id)}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    command = Map.put(selection, "fingerprint", preview.fingerprint)
    assert {:ok, result} = Workspace.execute(ctx.actor, batch.id, command, "approve")
    assert [%{status: "applied"}, %{status: "applied"}] = result.items
    accounts = Enum.map(Finance.list_canonical_payments!(ctx.opts), & &1.deposit_account_id)
    assert Enum.sort(accounts) == Enum.sort([ctx.bank, cash.id])
  end

  test "a direct payment racing a Workspace receipt cannot pay a second invoice", ctx do
    ConnectionDefaults.ensure_api_connection_id!(ctx.tenant_id)
    [first, second] = competing_receipts(ctx)
    {batch, request} = private_review(ctx, first)
    target = second["payload"]["invoice_id"]
    execute = fn -> Workspace.execute(ctx.actor, batch.id, request, "approve") end

    direct = fn ->
      PaymentWorkflow.process(
        ctx.actor.tenant,
        %{
          "customer_id" => ctx.customer,
          "amount" => "47.250",
          "currency" => "USD",
          "status" => "completed",
          "occurred_at" => "2026-09-13T12:00:00Z",
          "deposit_to_account_id" => ctx.bank,
          "allocations" => [%{"invoice_id" => target, "amount" => "47.25"}]
        },
        FinancialProposals.workflow_opts(ctx.actor, :create, "direct")
      )
    end

    assert [{:ok, %{items: [%{status: "applied"}]}}, {:error, {:processing_failed, error}}] =
             overlap(execute, direct)

    assert inspect(error) =~ "duplicate_payment"
    assert [_] = Finance.list_canonical_payments!(ctx.opts)
    assert Finance.get_canonical_invoice!(target, ctx.opts).payment_status == :unpaid
  end

  defp competing_receipts(ctx) do
    for number <- ["F-101", "F-102"] do
      invoice = invoice_request(ctx, number)
      {:ok, %{"id" => id}} = FinancialProposals.submit_external(ctx.client, invoice, number)
      draft = Finance.get_proposal!(id, ctx.opts)
      {:ok, issued} = FinancialProposals.approve(ctx.actor, id, draft.digest)
      payment_request(ctx, issued.result["document_id"], "invoice_id")
    end
  end

  defp competing_payments(:screenshot, ctx, original, corrected),
    do: competing_reviews(ctx, original, corrected)

  defp competing_payments(:bank, ctx, original, corrected) do
    # A bank credit and a manually entered receipt reach different approval paths.
    change = bank_request(ctx, original["payload"]["invoice_id"], "invoice_id")
    {batch, request} = private_review(ctx, change)
    payload = Map.put(corrected["payload"], "amount", "47.250")

    {:ok, incoming} =
      FinancialProposals.submit(ctx.actor, :record_payment, payload, idempotency_key: "manual")

    {batch, request, incoming}
  end

  defp bank_request(ctx, id, target) do
    bank =
      Banking.create_bank_account!(
        %{
          tenant_id: ctx.tenant_id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Checking",
          institution_name: "Bank",
          account_type: "checking",
          currency: "USD",
          status: :active,
          gl_account_id: ctx.bank
        },
        ctx.opts
      )

    txn =
      Banking.create_bank_transaction!(
        %{
          tenant_id: ctx.tenant_id,
          bank_account_id: bank.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          amount: Decimal.new("47.25"),
          currency: "USD",
          posted_at: ~U[2026-09-13 23:30:00Z],
          description: "Deposit",
          transaction_type: "other",
          status: :pending
        },
        ctx.opts
      )

    %{
      "action" => "apply_deposit",
      "payload" => %{
        "bank_transaction_id" => txn.id,
        "bank_account_id" => bank.id,
        "currency" => txn.currency,
        "amount" => "47.25",
        "posted_at" => "2026-09-14T01:30:00+02:00",
        target => id,
        "customer_id" => ctx.customer,
        "deposit_to_account_id" => ctx.bank
      }
    }
  end

  defp private_review(ctx, original) do
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Freight"}, "new")
    {:ok, batch} = edit(ctx, batch, [Map.delete(original, "batch_id")])
    [item] = batch.items

    selection = %{"revision" => batch.revision, "ids" => [item.id]}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    {batch, Map.put(selection, "fingerprint", preview.fingerprint)}
  end

  defp competing_reviews(ctx, original, corrected) do
    {batch, request} = private_review(ctx, original)
    user = Repo.get!(User, ctx.actor.user.id)
    inactive = Repo.update!(Ecto.Changeset.change(user, deactivated_at: DateTime.utc_now()))
    {:ok, %{"id" => id}} = FinancialProposals.submit_external(ctx.client, corrected, "corrected")
    Repo.update!(Ecto.Changeset.change(inactive, deactivated_at: nil))

    {batch, request, Finance.get_proposal!(id, ctx.opts)}
  end

  defp assert_overlapping_approvals(:batch, execute, approve) do
    assert [{:ok, %{items: [%{status: "applied"}]}}, {:error, :duplicate_payment}] =
             overlap(execute, approve)
  end

  defp assert_overlapping_approvals(:inbox, execute, approve) do
    assert [{:ok, %{status: :complete}}, {:ok, %{items: [%{status: "held", document_id: nil}]}}] =
             overlap(approve, execute)
  end

  # Hold the first INSERT open until the second approval is waiting on the
  # payment identity (or, without the guard, attempting a second INSERT).
  defp overlap(first, second) do
    {:ok, tasks} =
      Repo.transaction(fn ->
        Repo.query!("LOCK TABLE finance_payments IN SHARE MODE")
        Enum.map([first, second], &start_approval/1)
      end)

    Task.await_many(tasks, 10_000)
  end

  defp start_approval(approve) do
    parent = self()

    task =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:approving, pid})
          approve.()
        end)
      end)

    assert_receive {:approving, pid}, 5_000
    wait_for_lock(pid, System.monotonic_time(:millisecond) + 5_000)
    task
  end

  defp wait_for_lock(pid, deadline) do
    [[count]] = Repo.query!("SELECT cardinality(pg_blocking_pids($1))", [pid]).rows

    if count == 0 do
      assert System.monotonic_time(:millisecond) < deadline, "approval never blocked"
      Process.sleep(10)
      wait_for_lock(pid, deadline)
    end
  end

  test "failed posting is visible until a successful retry", ctx do
    {batch, request} = private_review(ctx, invoice_request(ctx))
    assert {:ok, _} = Workspace.execute(ctx.actor, batch.id, request, "issue")
    [job] = jobs(ctx)
    required = require_invoice_region(ctx)

    assert {:error, {:policy_execution_failed, _}} = RunPoliciesWorker.perform(job)
    assert {:ok, %{items: [failed]}} = Workspace.show(ctx.actor, batch.id)
    assert failed.status == "applied"
    assert failed.message =~ "Posting failed"
    refute failed.message =~ "Reload after processing"

    Ledger.deactivate_dimension_definition!(required, tenant: ctx.tenant_id, authorize?: false)
    assert :ok = RunPoliciesWorker.perform(job)
    assert {:ok, %{items: [posted]}} = Workspace.show(ctx.actor, batch.id)
    assert posted.message =~ "match the preview"
  end

  test "a posted invoice cannot hide its newer unprocessed or failed revision", ctx do
    {batch, request} = private_review(ctx, invoice_request(ctx))
    assert {:ok, %{items: [invoice]}} = Workspace.execute(ctx.actor, batch.id, request, "issue")
    [original] = jobs(ctx)
    assert :ok = RunPoliciesWorker.perform(original)

    # Applying a payment saves a paid revision before its policy job runs.
    payment = payment_request(ctx, invoice.document_id, "invoice_id")

    {:ok, draft} =
      FinancialProposals.submit(ctx.actor, :record_payment, payment["payload"],
        idempotency_key: "receipt"
      )

    assert {:ok, _} = FinancialProposals.approve(ctx.actor, draft.id, draft.digest)
    assert {:ok, %{items: [processing]}} = Workspace.show(ctx.actor, batch.id)
    assert processing.message =~ "An earlier version remains posted"
    refute processing.message =~ "match the preview"

    require_invoice_region(ctx)
    latest = Enum.find(jobs(ctx) -- [original], &(&1.meta["document_type"] == "finance.invoice"))
    assert {:error, {:policy_execution_failed, _}} = RunPoliciesWorker.perform(latest)
    assert {:ok, %{items: [failed]}} = Workspace.show(ctx.actor, batch.id)
    assert failed.message =~ "Posting failed"
    assert failed.message =~ "An earlier version remains posted"
    refute failed.message =~ "match the preview"
  end

  defp require_invoice_region(ctx) do
    Ledger.create_dimension_definition!(
      %{tenant_id: ctx.tenant_id, key: "region", label: "Region", required_scopes: ["invoice"]},
      tenant: ctx.tenant_id,
      authorize?: false
    )
  end

  test "manual journal receipts compare the posted entry directly", ctx do
    change = %{
      "action" => "create_journal",
      "payload" => %{
        "entry_date" => "2026-09-15",
        "currency" => "USD",
        "memo" => "Freight",
        "lines" => [
          %{"account_id" => ctx.bank, "debit_amount" => "47.25"},
          %{"account_id" => ctx.income, "credit_amount" => "47.25"}
        ]
      }
    }

    {batch, request} = private_review(ctx, change)
    assert {:ok, %{items: [journal]}} = Workspace.execute(ctx.actor, batch.id, request, "post")
    assert journal.message =~ "match the preview"
  end

  test "reloading after policy jobs compares posted lines with the approved forecast", ctx do
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Freight"}, "new")
    issue = Map.delete(invoice_request(ctx), "batch_id")

    {:ok, batch} =
      Workspace.changes(
        ctx.actor,
        batch.id,
        %{"revision" => batch.revision, "changes" => [issue]},
        "invoice"
      )

    payment = payment_request(ctx, hd(batch.items).id) |> Map.delete("batch_id")

    {:ok, batch} =
      Workspace.changes(
        ctx.actor,
        batch.id,
        %{"revision" => batch.revision, "changes" => [payment]},
        "payment"
      )

    selection = %{"revision" => batch.revision, "ids" => Enum.map(batch.items, & &1.id)}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    request = Map.put(selection, "fingerprint", preview.fingerprint)
    assert {:ok, result} = Workspace.execute(ctx.actor, batch.id, request, "go")
    assert Enum.all?(result.items, &(&1.message =~ "No current posted entry"))
    for job <- jobs(ctx), do: assert(:ok = RunPoliciesWorker.perform(job))
    assert {:ok, posted} = Workspace.show(ctx.actor, batch.id)
    assert Enum.all?(posted.items, &(&1.message =~ "match the preview")), inspect(posted.items)
    assert hd(posted.items).message =~ "Approved and paid"

    invoice = hd(posted.items)
    outcomes = %{invoice.id => %{"line_signature" => "different"}}

    assert [mismatch] =
             Repo.with_tenant(ctx.tenant_id, fn ->
               Posting.annotate(ctx.tenant_id, [invoice], outcomes)
             end)

    assert mismatch.message =~ "differ from the preview"
  end

  for kind <- [:payment, :bank_deposit] do
    @tag tenant_settings: %{
           posting_mode: :require_approval,
           approval_settings: %{"invoice" => false}
         }
    test "Workspace #{kind} needs journal approval before its ledger matches the preview", ctx do
      {batch, selection} = workspace_receipt(ctx, unquote(kind))
      assert {:ok, preview} = Workspace.preview(ctx.actor, batch.id, selection)
      assert preview.ready, inspect(preview.items)
      [issue, receipt] = preview.items
      assert issue.warnings == []
      assert receipt.kind == unquote(kind)
      assert :journal_approval_required in receipt.warnings
      assert Finance.list_canonical_payments!(ctx.opts) == []

      request = Map.put(selection, "fingerprint", preview.fingerprint)
      assert {:ok, result} = Workspace.execute(ctx.actor, batch.id, request, "apply")

      assert [%{status: "applied", document_id: inv}, %{status: "applied", document_id: id}] =
               result.items

      assert Enum.all?(result.items, &(&1.message =~ "Reload after processing"))

      assert [%{id: ^inv, approval_status: :approved, payment_status: :paid}] =
               Finance.list_canonical_invoices!(ctx.opts)

      pending = jobs(ctx)
      for job <- pending, do: assert(:ok = RunPoliciesWorker.perform(job))
      assert {:ok, %{items: [issued, awaiting]}} = Workspace.show(ctx.actor, batch.id)
      assert issued.message =~ "match the preview"
      assert awaiting.message =~ "Awaiting journal approval"
      refute awaiting.message =~ "match the preview"
      assert [%{status: :draft} = draft] = payment_entries(ctx, id)
      assert {:ok, review} = PolicyJournalApproval.review(ctx.actor, draft.id)
      assert_pair(review.entry, ctx.bank, ctx.ar)

      assert {:error, :forbidden} =
               PolicyJournalApproval.approve(ctx.client, draft.id, review.digest)

      assert {:ok, %{status: :posted, approval_status: :approved}} =
               PolicyJournalApproval.approve(ctx.actor, draft.id, review.digest)

      assert {:ok, posted} = Workspace.show(ctx.actor, batch.id)
      assert Enum.all?(posted.items, &(&1.message =~ "match the preview"))
      assert {:ok, ^posted} = Workspace.execute(ctx.actor, batch.id, request, "apply")
      assert jobs(ctx) == pending
      for job <- pending, do: assert(:ok = RunPoliciesWorker.perform(job))
      assert [%{status: :posted} = entry] = payment_entries(ctx, id)
      assert entry.id == draft.id
      assert_pair(entry, ctx.bank, ctx.ar)
      assert [%{id: ^id, status: :completed}] = Finance.list_canonical_payments!(ctx.opts)
    end

    @tag tenant_settings: %{
           posting_mode: :require_approval,
           approval_settings: %{"invoice" => false}
         }
    test "Workspace #{kind} blocks a journal missing a required payment dimension", ctx do
      {batch, selection} = workspace_receipt(ctx, unquote(kind))
      assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
      request = Map.put(selection, "fingerprint", preview.fingerprint)

      Ledger.create_dimension_definition!(
        %{tenant_id: ctx.tenant_id, key: "region", label: "Region", required_scopes: ["payment"]},
        tenant: ctx.tenant_id,
        authorize?: false
      )

      assert {:error, :stale_proposal} = Workspace.execute(ctx.actor, batch.id, request, "apply")

      assert {:ok, %{ready: false, items: [invoice, receipt]}} =
               Workspace.preview(ctx.actor, batch.id, selection)

      assert invoice.blockers == []
      assert :invalid_dimensions in receipt.blockers
      assert Finance.list_canonical_invoices!(ctx.opts) == []
      assert Finance.list_canonical_payments!(ctx.opts) == []
      assert jobs(ctx) == []
    end

    @tag tenant_settings: %{posting_mode: :require_approval}
    test "Workspace #{kind} cannot settle an invoice awaiting company approval", ctx do
      {batch, selection} = workspace_receipt(ctx, unquote(kind))
      assert {:ok, preview} = Workspace.preview(ctx.actor, batch.id, selection)
      refute preview.ready
      [invoice, receipt] = preview.items
      assert :invoice_approval_required in invoice.warnings
      assert :invoice_approval_required in receipt.blockers
      request = Map.put(selection, "fingerprint", preview.fingerprint)
      assert {:error, :stale_proposal} = Workspace.execute(ctx.actor, batch.id, request, "apply")
      assert Finance.list_canonical_invoices!(ctx.opts) == []
      assert Finance.list_canonical_payments!(ctx.opts) == []
      assert jobs(ctx) == []
    end
  end

  defp workspace_receipt(ctx, kind) do
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Freight"}, "new")
    {:ok, issued} = edit(ctx, batch, [Map.delete(invoice_request(ctx), "batch_id")])
    [invoice] = issued.items

    receipt =
      case kind do
        :payment -> Map.delete(payment_request(ctx, invoice.id), "batch_id")
        :bank_deposit -> bank_request(ctx, invoice.id, "invoice_proposal_id")
      end

    {:ok, batch} = edit(ctx, issued, [receipt])
    {batch, %{"revision" => batch.revision, "ids" => Enum.map(batch.items, & &1.id)}}
  end

  defp payment_entries(ctx, id) do
    Ledger.list_journal_entries!(ctx.opts ++ [load: [:lines]])
    |> Enum.filter(&(&1.canonical_document_id == id))
  end

  test "changing the revenue line invalidates approval and keeps the linked Inbox receipt payable",
       ctx do
    [revenue] = Ledger.get_account_by_slot!("revenue", ctx.opts)
    original = invoice_request(%{ctx | income: revenue.id})
    {:ok, invoice} = FinancialProposals.submit_external(ctx.client, original, "invoice")
    receipt = payment_request(ctx, invoice["id"])
    {:ok, payment} = FinancialProposals.submit_external(ctx.client, receipt, "payment")
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Sales"}, "create")
    ids = [invoice["id"], payment["id"]]
    include = Enum.map(ids, &%{"action" => "include", "id" => &1})
    {:ok, before} = edit(ctx, batch, include)
    [issue, paid] = before.items
    selection = %{"revision" => before.revision, "ids" => ids}
    assert {:ok, %{ready: true} = old} = Workspace.preview(ctx.actor, batch.id, selection)

    rename = %{"action" => "rename", "title" => "Freight"}

    assign = %{
      "action" => "set_invoice_accounts",
      "id" => issue.id,
      "account_ids" => [ctx.income]
    }

    assert {:ok, updated} = edit(ctx, before, [rename, assign])
    assert updated.title == "Freight"
    assert updated.revision == before.revision + 1
    assert [revised, ^paid] = updated.items
    assert revised.id == issue.id
    assert revised.evidence == issue.evidence
    assert revised.original_accounts == [revenue.id]
    assert revised.revision != issue.revision

    assert revised.payload ==
             put_in(issue.payload, ["lines", Access.at(0), "account_id"], ctx.income)

    assert {:ok, ^updated} = Workspace.show(ctx.actor, batch.id)

    stale = Map.put(selection, "fingerprint", old.fingerprint)
    assert {:error, :stale_proposal} = Workspace.execute(ctx.actor, batch.id, stale, "old")
    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert jobs(ctx) == []
    selection = %{selection | "revision" => updated.revision}
    assert {:ok, %{ready: true} = fresh} = Workspace.preview(ctx.actor, batch.id, selection)
    assert Enum.any?(hd(fresh.items).lines, &(&1.account_id == ctx.income))
    refute Enum.any?(hd(fresh.items).lines, &(&1.account_id == revenue.id))

    command = Map.put(selection, "fingerprint", fresh.fingerprint)
    assert {:ok, result} = Workspace.execute(ctx.actor, batch.id, command, "reviewed")

    assert [%{status: "applied", document_id: inv}, %{status: "applied", document_id: deposit}] =
             result.items

    assert_paid(ctx, {inv, deposit})
    for job <- jobs(ctx), do: assert(:ok = RunPoliciesWorker.perform(job))
    assert_ledger(ctx, {inv, deposit})
    assert {:ok, posted} = Workspace.show(ctx.actor, batch.id)
    assert Enum.all?(posted.items, &(&1.message =~ "match the preview"))
    assert {:error, _} = edit(ctx, posted, [assign])
  end

  test "a revenue edit after a customer rename keeps the invoice and receipt in sync", ctx do
    {:ok, invoice} = FinancialProposals.submit_external(ctx.client, invoice_request(ctx), "issue")
    receipt = payment_request(ctx, invoice["id"])
    {:ok, payment} = FinancialProposals.submit_external(ctx.client, receipt, "receive")
    ids = [invoice["id"], payment["id"]]
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Sales"}, "create")
    {:ok, batch} = edit(ctx, batch, Enum.map(ids, &%{"action" => "include", "id" => &1}))

    customer = Finance.get_canonical_customer!(ctx.customer, ctx.opts)
    Ash.update!(customer, %{name: "New name"}, [action: :update] ++ ctx.opts)
    [revenue] = Ledger.get_account_by_slot!("revenue", ctx.opts)

    change = %{
      "action" => "set_invoice_accounts",
      "id" => invoice["id"],
      "account_ids" => [revenue.id]
    }

    {:ok, batch} = edit(ctx, batch, [change])
    assert Enum.map(batch.items, & &1.customer_name) == ["New name", "New name"]

    selection = %{"revision" => batch.revision, "ids" => ids}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    command = Map.put(selection, "fingerprint", preview.fingerprint)
    assert {:ok, result} = Workspace.execute(ctx.actor, batch.id, command, "execute")

    assert [%{status: "applied", document_id: inv}, %{status: "applied", document_id: deposit}] =
             result.items

    assert_paid(ctx, {inv, deposit})
  end

  test "invalid account changes roll back the whole edit and preserve the original preview",
       ctx do
    [revenue] = Ledger.get_account_by_slot!("revenue", ctx.opts)
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Original"}, "create")
    key = String.duplicate("04", 64)
    invoice = invoice_request(ctx) |> Map.delete("batch_id") |> Map.put("draft_key", key)
    {:ok, batch} = edit(ctx, batch, [invoice])
    assert [%{draft_key: ^key, id: id}] = batch.items
    selection = %{"revision" => batch.revision, "ids" => [id]}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    rename = %{"action" => "rename", "title" => "Rollback"}
    change = %{"action" => "set_invoice_accounts", "id" => id, "account_ids" => [revenue.id]}

    for accounts <- [
          [],
          [ctx.bank],
          [ctx.income, revenue.id],
          [Ecto.UUID.generate()],
          ["invalid"]
        ] do
      invalid = %{change | "account_ids" => accounts}
      assert {:error, _} = edit(ctx, batch, [rename, change, invalid])
      assert {:ok, ^batch} = Workspace.show(ctx.actor, batch.id)
    end

    command = Map.put(selection, "fingerprint", preview.fingerprint)

    assert {:ok, %{items: [%{draft_key: ^key, status: "applied"}]}} =
             Workspace.execute(ctx.actor, batch.id, command, "approve")
  end

  defp edit(ctx, batch, changes) do
    body = %{"revision" => batch.revision, "changes" => changes}
    Workspace.changes(ctx.actor, batch.id, body, Ecto.UUID.generate())
  end

  @tag tenant_settings: %{posting_mode: :require_approval}
  test "Inbox checks invoice dimensions even when company approval is still required", ctx do
    {:ok, invoice} =
      FinancialProposals.submit_external(ctx.client, invoice_request(ctx), "freight")

    tasks = [invoice["inbox_task_id"]]
    {:ok, [draft]} = FinancialProposals.preview_selected(ctx.actor, tasks)
    required = require_invoice_region(ctx)

    assert {:error, :invalid_dimensions} =
             FinancialProposals.approve(ctx.actor, draft.id, draft.digest)

    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert jobs(ctx) == []

    Ledger.deactivate_dimension_definition!(required, tenant: ctx.tenant_id, authorize?: false)
    assert {:ok, imported} = FinancialProposals.approve(ctx.actor, draft.id, draft.digest)
    assert imported.result["posting"] == "pending_approval"
    assert [%{approval_status: :pending_approval}] = Finance.list_canonical_invoices!(ctx.opts)
  end

  test "Inbox holds an invoice and its linked payment when invoice dimensions change after review",
       ctx do
    {:ok, invoice} =
      FinancialProposals.submit_external(ctx.client, invoice_request(ctx), "freight")

    request = payment_request(ctx, invoice["id"])
    {:ok, payment} = FinancialProposals.submit_external(ctx.client, request, "deposit")
    tasks = [invoice["inbox_task_id"], payment["inbox_task_id"]]
    {:ok, [issued, deposit]} = FinancialProposals.preview_selected(ctx.actor, tasks)
    selection = [{issued.id, issued.digest}, {deposit.id, deposit.digest}]
    required = require_invoice_region(ctx)

    assert [{_, {:error, :invalid_dimensions}}, {_, {:error, :invoice_not_ready}}] =
             FinancialProposals.approve_selected(ctx.actor, selection)

    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert Finance.list_canonical_payments!(ctx.opts) == []
    assert TenantRecords.count(ctx.tenant_id, CanonicalVersion) == 0
    assert TenantRecords.count(ctx.tenant_id, CanonicalMutation) == 0
    assert jobs(ctx) == []
    assert {:ok, [_, _]} = FinancialProposals.preview_selected(ctx.actor, tasks)

    Ledger.deactivate_dimension_definition!(required, tenant: ctx.tenant_id, authorize?: false)
    ids = approve(ctx, selection)
    assert_paid(ctx, ids)
    for job <- jobs(ctx), do: assert(:ok = RunPoliciesWorker.perform(job))
    assert_ledger(ctx, ids)
  end

  for order <- [:asc, :desc] do
    test "linked invoice and payment post once with #{order} job order and retries", ctx do
      invoice_request = invoice_request(ctx)

      assert {:ok, invoice} =
               FinancialProposals.submit_external(ctx.client, invoice_request, "freight")

      payment_request = payment_request(ctx, invoice["id"])

      assert {:ok, payment} =
               FinancialProposals.submit_external(ctx.client, payment_request, "deposit")

      assert Finance.list_canonical_invoices!(ctx.opts) == []
      assert Finance.list_canonical_payments!(ctx.opts) == []
      assert Ledger.list_journal_entries!(ctx.opts) == []
      assert jobs(ctx) == []

      tasks = [payment["inbox_task_id"], invoice["inbox_task_id"]]
      assert {:ok, [issued, deposit]} = FinancialProposals.preview_selected(ctx.actor, tasks)
      # Submit in reverse dependency order, as a reviewer selecting both rows can do.
      selection = [{deposit.id, deposit.digest}, {issued.id, issued.digest}]
      ids = approve(ctx, selection)
      assert_paid(ctx, ids)

      # The payment creates both its own version and the invoice's paid revision.
      pending = Enum.sort_by(jobs(ctx), & &1.id, unquote(order))
      assert length(pending) == 3
      for job <- pending, do: assert(:ok = RunPoliciesWorker.perform(job))
      posted = assert_ledger(ctx, ids)

      assert {:ok, reimport} =
               FinancialProposals.submit_external(ctx.client, invoice_request, "freight")

      assert {:ok, redeposit} =
               FinancialProposals.submit_external(ctx.client, payment_request, "deposit")

      assert reimport["id"] == invoice["id"]
      assert redeposit["id"] == payment["id"]
      assert {reimport["document_id"], redeposit["document_id"]} == ids
      assert approve(ctx, selection) == ids
      assert Enum.sort_by(jobs(ctx), & &1.id, unquote(order)) == pending
      for job <- Enum.reverse(pending), do: assert(:ok = RunPoliciesWorker.perform(job))

      assert assert_ledger(ctx, ids) == posted
      assert_paid(ctx, ids)
      assert TenantRecords.count(ctx.tenant_id, CanonicalVersion) == 3
      assert TenantRecords.count(ctx.tenant_id, CanonicalMutation) == 3
      refute_enqueued(worker: InvoiceEmailWorker, args: %{tenant_id: ctx.tenant_id})
    end
  end

  defp jobs(ctx), do: all_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant_id})

  defp approve(ctx, selection) do
    assert [
             {_, {:ok, %{kind: :invoice_import, status: :complete} = invoice}},
             {_, {:ok, %{kind: :payment, status: :complete} = payment}}
           ] =
             FinancialProposals.approve_selected(ctx.actor, selection)

    assert invoice.approved_by_id == ctx.actor.user.id
    assert payment.approved_by_id == ctx.actor.user.id
    {invoice.result["document_id"], payment.result["document_id"]}
  end

  defp assert_paid(ctx, {invoice_id, payment_id}) do
    assert [%{id: ^invoice_id, payment_status: :paid} = invoice] =
             Finance.list_canonical_invoices!(ctx.opts)

    assert invoice.document_number == "F-101"
    assert invoice.attachment_filename == "issued.pdf"
    assert Decimal.equal?(invoice.balance_due, 0)
    assert Decimal.equal?(invoice.amount_paid, "47.25")

    assert [%{id: ^payment_id, invoice_id: ^invoice_id, status: :completed} = payment] =
             Finance.list_canonical_payments!(ctx.opts)

    assert payment.deposit_account_id == ctx.bank
    assert Decimal.equal?(payment.amount, "47.25")

    assert [
             %{
               source_document_id: ^payment_id,
               target_document_id: ^invoice_id,
               edge_type: :settles
             }
           ] = TenantRecords.all(ctx.tenant_id, DocumentEdge)
  end

  defp assert_ledger(ctx, {invoice_id, payment_id}) do
    entries = Ledger.list_journal_entries!(ctx.opts ++ [load: [:lines]])
    primary = Enum.filter(entries, &(&1.status == :posted and is_nil(&1.reverses_entry_id)))
    assert length(primary) == 2
    assert_pair(Enum.find(primary, &(&1.canonical_document_id == invoice_id)), ctx.ar, ctx.income)
    payment_entry = Enum.find(primary, &(&1.canonical_document_id == payment_id))
    assert_pair(payment_entry, ctx.bank, ctx.ar)
    assert payment_entry.memo == "Payment from Parcel customer"

    # When the original invoice posts first, include the subsequent reversal
    # with its original lines when checking the net movement of each account.
    totals =
      for entry <- entries, line <- entry.lines, reduce: %{} do
        acc ->
          amount = Decimal.sub(line.debit_amount || 0, line.credit_amount || 0)
          Map.update(acc, line.account_id, amount, &Decimal.add(&1, amount))
      end

    assert map_size(totals) == 3
    assert Decimal.equal?(totals[ctx.ar], 0)
    assert Decimal.equal?(totals[ctx.bank], "47.25")
    assert Decimal.equal?(totals[ctx.income], "-47.25")
    Enum.sort(Enum.map(entries, & &1.id))
  end

  defp assert_pair(entry, debit, credit) do
    assert length(entry.lines) == 2

    assert Enum.any?(
             entry.lines,
             &(&1.account_id == debit and Decimal.equal?(&1.debit_amount, "47.25"))
           )

    assert Enum.any?(
             entry.lines,
             &(&1.account_id == credit and Decimal.equal?(&1.credit_amount, "47.25"))
           )
  end

  defp invoice_request(ctx, number \\ "F-101") do
    %{
      "action" => "import_invoice",
      "batch_id" => "freight",
      "evidence" => [
        file("issued.pdf", "application/pdf", "%PDF-1.4\nSynthetic invoice #{number}\n%%EOF")
      ],
      "payload" => %{
        "customer_id" => ctx.customer,
        "document_number" => number,
        "document_date" => "2026-09-03",
        "due_date" => "2026-10-03",
        "currency" => "USD",
        "total_amount" => "47.25",
        "lines" => [
          %{"description" => "Shipping", "amount" => "47.25", "account_id" => ctx.income}
        ]
      }
    }
  end

  defp payment_request(ctx, id, target \\ "invoice_proposal_id") do
    %{
      "action" => "record_payment",
      "batch_id" => "freight",
      "evidence" => [
        file("deposit.png", "image/png", <<137, 80, 78, 71, 13, 10, 26, 10, "Synthetic deposit">>)
      ],
      "payload" => %{
        target => id,
        "payment_date" => "2026-09-13",
        "deposit_account_id" => ctx.bank,
        "currency" => "USD",
        "amount" => "47.25"
      }
    }
  end

  defp file(name, type, bytes) do
    %{"filename" => name, "content_type" => type, "base64_content" => Base.encode64(bytes)}
  end
end

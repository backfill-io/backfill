# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.ExternalTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Accounts.User

  alias Backfill.{
    AccountsFixtures,
    Actor,
    FinancialProposals,
    Storage,
    Tenants,
    TenantsFixtures,
    UserManagement
  }

  alias Backfill.Domains.{Document, Finance, Inbox, Ledger}
  alias Backfill.FinancialProposals.Workspace
  alias Backfill.FinancialProposals.Workspace.Store.{Batch, Request}
  alias Backfill.Ledger.PolicyJournalApproval
  alias Backfill.Privacy.Deletion
  alias Backfill.Resources.{Attachment, CanonicalMutation, CanonicalVersion, DocumentEdge, Upload}
  alias Backfill.Resources.Finance.{Item, Proposal}
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.{RunPoliciesWorker, TenantDeletionCleanupWorker}

  @moduletag sandbox_isolation: "REPEATABLE READ", tmp_dir: true

  setup %{tmp_dir: root} do
    configure_storage(:storage_backend, :local)
    configure_storage(:local_storage_path, root)
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {_, _, _, reviewer} = AccountsFixtures.member_fixture(%{tenant: tenant})
    opts = FinancialProposals.opts(reviewer)
    [bank] = Ledger.get_account_by_slot!("bank", opts)
    [income] = Ledger.get_account_by_slot!("revenue", opts)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{"source_system" => "manual", "source_id" => "studio", "name" => "Studio"}
        },
        opts
      )

    %{
      opts: opts,
      reviewer: reviewer,
      client: client(tenant),
      tenant: tenant,
      customer: customer.id,
      income: income.id,
      bank: bank.id
    }
  end

  test "direct retries bind the client key to the original payload, batch and file", ctx do
    command = request(ctx, :invoice)
    assert {:ok, receipt} = submit(ctx.client, command, "original")
    assert {:ok, ^receipt} = submit(ctx.client, command, "original")

    for changed <- [
          Map.put(command, "batch_id", "other"),
          put_in(command, ["payload", "due_date"], "2026-12-31"),
          rescan(command)
        ] do
      assert {:error, :idempotency_conflict} = submit(ctx.client, changed, "original")
    end

    id = receipt["id"]
    assert {:ok, _} = FinancialProposals.dismiss(ctx.reviewer, id)

    assert {:ok, %{"id" => ^id, "status" => "dismissed"}} =
             submit(ctx.client, command, "original")

    assert [_] = Finance.list_proposals!(ctx.opts)
    assert [%{status: :dismissed}] = Inbox.list_tasks!(ctx.opts)
    assert TenantRecords.count(ctx.tenant.id, Upload) == 1
  end

  test "the same issued number is blocked across scans, case, keys and credentials", ctx do
    command = request(ctx, :invoice)
    assert {:ok, _} = submit(ctx.client, command, "import")
    misread = put_in(command, ["payload", "document_number"], "STUDIO-71")
    assert {:error, :duplicate_invoice} = submit(ctx.client, misread)
    other = command |> rescan() |> put_in(["payload", "document_number"], "  studio-17  ")
    assert {:error, :duplicate_invoice} = submit(ctx.client, other)
    assert {:error, :duplicate_invoice} = submit(client(ctx.tenant), other, "import")
    assert [_] = Inbox.list_tasks_by_type!(:invoice_import_review, ctx.opts)
    assert TenantRecords.count(ctx.tenant.id, Upload) == 1
    assert Finance.list_canonical_invoices!(ctx.opts) == []
  end

  test "changing a claimed invoice preserves the original submission and refuses stale task links",
       ctx do
    request = request(ctx, :invoice)
    {:ok, receipt} = submit(ctx.client, request, "invoice")
    id = receipt["id"]
    {:ok, batch} = Workspace.create(ctx.reviewer, %{"title" => "Receivables"}, "new")
    [income] = Ledger.get_account_by_slot!("shipping_income", ctx.opts)
    update = %{"action" => "set_invoice_accounts", "id" => id, "account_ids" => [income.id]}
    edit = %{"revision" => batch.revision, "changes" => [update]}

    assert {:error, _} = Workspace.changes(ctx.reviewer, batch.id, edit, "not-claimed")
    include = %{"action" => "include", "id" => id}
    edit = %{edit | "changes" => [include, update]}
    assert {:ok, revised} = Workspace.changes(ctx.reviewer, batch.id, edit, "claim")
    assert {:ok, ^revised} = Workspace.changes(ctx.reviewer, batch.id, edit, "claim")
    assert {:ok, ^receipt} = submit(ctx.client, request, "invoice")
    assert [%{original_accounts: [original], draft_key: nil}] = revised.items
    assert original == ctx.income
    task = Inbox.get_task!(receipt["inbox_task_id"], ctx.opts)
    assert FinancialProposals.paired?(Finance.get_proposal!(id, ctx.opts), task)

    stale = Map.put(task.metadata, "digest", "outdated")
    assert {:ok, _} = Inbox.update_task(task, %{metadata: stale}, ctx.opts)
    restore = %{update | "account_ids" => [original]}
    params = %{"revision" => revised.revision, "changes" => [restore]}
    assert {:error, _} = Workspace.changes(ctx.reviewer, batch.id, params, "restore")
    assert {:ok, ^revised} = Workspace.show(ctx.reviewer, batch.id)
    assert Inbox.get_task!(task.id, ctx.opts).metadata == stale
    assert TenantRecords.count(ctx.tenant.id, Upload) == 1
  end

  test "overlapping screenshots cannot duplicate a deposit with a changed reference", ctx do
    command = request(ctx, :payment)
    draft = stage!(ctx, command)

    cropped =
      command
      |> rescan()
      |> put_in(["payload", "amount"], "40")
      |> put_in(["payload", "reference"], "other bank label")

    assert {:error, :duplicate_payment} = submit(ctx.client, cropped)
    assert {:error, :duplicate_payment} = submit(client(ctx.tenant), cropped)
    assert [_] = Inbox.list_tasks_by_type!(:payment_review, ctx.opts)
    assert {:ok, _} = approve(ctx, draft)
    assert {:error, :duplicate_payment} = submit(ctx.client, cropped)
    assert [_] = Finance.list_canonical_payments!(ctx.opts)

    # A different amount in the same screenshot can still be reviewed.
    assert {:ok, _} = submit(ctx.client, put_in(command, ["payload", "amount"], "15.00"))
    assert [_] = Inbox.list_tasks_by_type!(:payment_review, ctx.opts)
  end

  test "equal deposits to different accounts can both be staged for review", ctx do
    command = request(ctx, :payment)
    [cash] = Ledger.get_account_by_slot!("cash", ctx.opts)
    other = put_in(command, ["payload", "deposit_account_id"], cash.id)

    assert {:ok, _} = submit(ctx.client, command)
    assert {:ok, _} = submit(ctx.client, other)
    assert {:error, :duplicate_payment} = submit(ctx.client, rescan(other))
  end

  test "malformed deposit amounts, dates, references and targets leave no review or source file",
       ctx do
    command = request(ctx, :payment)
    [receivables] = Ledger.get_account_by_slot!("ar", ctx.opts)
    before = financial_state(ctx)

    invalid = %{
      "amount" => [0, "0", "-1", "0.001", "NaN", "Infinity", "1e999999", "100.01"],
      "payment_date" => [nil, "0000-01-01", "2026-02-29", "+2026-11-10", "2026-11-10T00:00:00Z"],
      "reference" => [nil, 123, "  ", "line\nbreak", String.duplicate("x", 256)],
      "deposit_account_id" => [receivables.id, ctx.income, "1010", Ecto.UUID.generate()],
      "invoice_id" => [nil, "STUDIO-17", Ecto.UUID.generate()],
      "invoice_proposal_id" => [Ecto.UUID.generate()],
      "currency" => ["EUR"],
      "status" => ["completed"]
    }

    for {field, values} <- invalid, value <- values do
      changed = put_in(command, ["payload", field], value)
      assert {:error, :invalid_payment} = submit(ctx.client, changed)
    end

    assert Inbox.list_tasks_by_type!(:payment_review, ctx.opts) == []
    assert financial_state(ctx) == before
  end

  test "Inbox approval records a linked payment but leaves its journal for human review", ctx do
    invoice = stage!(ctx, request(ctx, :invoice))
    input = payment_request(ctx, %{"invoice_proposal_id" => invoice.id}, "2026-11-10")
    payment = stage!(ctx, input)
    tasks = [payment.result["task_id"], invoice.result["task_id"]]
    assert {:ok, reviewed} = FinancialProposals.preview_selected(ctx.reviewer, tasks)
    revisions = Enum.map(reviewed, &{&1.id, &1.digest})

    require_approval!(ctx)
    assert {:ok, [_, _]} = FinancialProposals.preview_selected(ctx.reviewer, tasks)

    assert [{_, {:ok, imported}}, {_, {:ok, recorded}}] =
             FinancialProposals.approve_selected(ctx.reviewer, revisions)

    assert recorded.result["invoice_id"] == imported.result["document_id"]
    assert Enum.all?(tasks, &(Inbox.get_task!(&1, ctx.opts).status == :resolved))
    assert [issued] = Finance.list_canonical_invoices!(ctx.opts)
    assert Decimal.equal?(issued.balance_due, "60.00")
    assert_payment_draft(ctx, recorded)

    before = financial_state(ctx)
    assert {:ok, replay} = approve(ctx, payment)
    assert replay.result == recorded.result
    assert {:error, :duplicate_payment} = submit(ctx.client, rescan(input))
    assert financial_state(ctx) == before
  end

  test "single and bulk approval leave the payment open until its invoice is approved", ctx do
    invoice = stage!(ctx, request(ctx, :invoice))
    input = payment_request(ctx, %{"invoice_proposal_id" => invoice.id}, "2026-11-10")
    payment = stage!(ctx, input)
    tasks = [invoice.result["task_id"], payment.result["task_id"]]
    assert {:ok, reviewed} = FinancialProposals.preview_selected(ctx.reviewer, tasks)
    revisions = Enum.map(reviewed, &{&1.id, &1.digest})

    require_approval!(ctx, true)

    assert [{_, {:ok, imported}}, {_, {:error, :invoice_not_ready}}] =
             FinancialProposals.approve_selected(ctx.reviewer, revisions)

    assert imported.result["posting"] == "pending_approval"
    assert [%{approval_status: :pending_approval}] = Finance.list_canonical_invoices!(ctx.opts)
    before = financial_state(ctx)
    assert {:error, :invoice_not_ready} = approve(ctx, payment)
    assert_pending(ctx, payment)
    assert Finance.list_canonical_payments!(ctx.opts) == []
    assert financial_state(ctx) == before
  end

  test "Inbox skips settlement when a required dimension would prevent journal approval", ctx do
    payment = stage!(ctx, request(ctx, :payment))
    require_approval!(ctx)

    Ledger.create_dimension_definition!(
      %{tenant_id: ctx.tenant.id, key: "region", label: "Region", required_scopes: ["all"]},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    before = financial_state(ctx)
    assert {:error, :invalid_dimensions} = approve(ctx, payment)
    assert financial_state(ctx) == before
    assert_pending(ctx, payment)
  end

  test "manual payment approval checks the digest and cannot approve the journal", ctx do
    input = request(ctx, :payment)["payload"]

    assert {:ok, manual} =
             FinancialProposals.submit(ctx.reviewer, :record_payment, input,
               idempotency_key: Ecto.UUID.generate()
             )

    require_approval!(ctx)
    before = financial_state(ctx)

    assert {:error, :stale_proposal} =
             FinancialProposals.approve(ctx.reviewer, manual.id, "stale")

    assert_pending(ctx, manual)
    assert financial_state(ctx) == before
    assert {:ok, recorded} = approve(ctx, manual)
    assert_payment_draft(ctx, recorded)
    before = financial_state(ctx)
    assert {:ok, replay} = approve(ctx, manual)
    assert replay.result == recorded.result
    assert financial_state(ctx) == before
  end

  test "receipts cannot predate the proposed or imported invoice", ctx do
    invoice = stage!(ctx, request(ctx, :invoice))
    early = payment_request(ctx, %{"invoice_proposal_id" => invoice.id}, "2026-10-31")
    before = financial_state(ctx)
    assert {:error, :invalid_payment} = submit(ctx.client, early)
    assert financial_state(ctx) == before

    assert {:ok, issued} = approve(ctx, invoice)
    direct = payment_request(ctx, %{"invoice_id" => issued.result["document_id"]}, "2026-10-31")
    before = financial_state(ctx)
    assert {:error, :invalid_payment} = submit(ctx.client, early)
    assert {:error, :invalid_payment} = submit(ctx.client, direct)
    assert financial_state(ctx) == before

    same_day = put_in(direct, ["payload", "payment_date"], invoice.payload["document_date"])
    assert {:ok, _} = approve(ctx, stage!(ctx, same_day))
    assert [_] = Finance.list_canonical_payments!(ctx.opts)
  end

  test "a payment made during review prevents approval and new proposals against the paid invoice",
       ctx do
    command = request(ctx, :payment)
    draft = stage!(ctx, command)
    full = Map.put(draft.payload, "amount", "100.00")

    assert {:ok, manual} =
             FinancialProposals.submit(ctx.reviewer, :record_payment, full,
               idempotency_key: Ecto.UUID.generate()
             )

    assert {:ok, _} = approve(ctx, manual)
    assert [%{payment_status: :paid}] = Finance.list_canonical_invoices!(ctx.opts)
    before = financial_state(ctx)
    assert {:error, :invalid_payment} = approve(ctx, draft)

    assert FinancialProposals.failure_message(ctx.reviewer, draft.id, :invalid_payment) =~
             "already fully paid"

    assert {:error, :invalid_payment} =
             submit(ctx.client, put_in(command, ["payload", "amount"], "1"))

    assert_pending(ctx, draft)
    assert financial_state(ctx) == before
  end

  test "a payment proposed by a person cannot be received into receivables", ctx do
    [receivables] = Ledger.get_account_by_slot!("ar", ctx.opts)
    payment = request(ctx, :payment)["payload"]
    wrong = Map.put(payment, "deposit_account_id", receivables.id)
    opts = [idempotency_key: Ecto.UUID.generate()]

    assert {:error, :invalid_payment} =
             FinancialProposals.submit(ctx.reviewer, :record_payment, wrong, opts)

    # Drafts saved before this check must not post on approval either.
    assert {:ok, draft} = FinancialProposals.submit(ctx.reviewer, :record_payment, payment, opts)
    digest = FinancialProposals.digest(wrong)

    Repo.with_tenant(ctx.tenant.id, fn ->
      Repo.get!(Proposal, draft.id)
      |> Ecto.Changeset.change(payload: wrong, digest: digest)
      |> Repo.update!()
    end)

    before = financial_state(ctx)
    assert {:error, :invalid_payment} = FinancialProposals.approve(ctx.reviewer, draft.id, digest)
    assert financial_state(ctx) == before
  end

  for kind <- [:invoice, :payment] do
    test "a same-length change to the stored #{kind} evidence prevents all approval effects",
         ctx do
      draft = stage!(ctx, request(ctx, unquote(kind)))
      [ref] = draft.evidence["attachments"]
      assert {:ok, upload} = FinancialProposals.evidence_upload(ctx.reviewer, draft.id, ref["id"])
      key = upload.storage_path
      assert {:ok, bytes} = Storage.get_upload(key)
      changed = binary_part(bytes, 0, byte_size(bytes) - 1) <> "X"
      refute bytes == changed
      assert {:ok, ^key} = Storage.put_upload(ctx.tenant.id, upload.id, upload.filename, changed)

      before = financial_state(ctx)
      assert {:error, :invalid_evidence} = approve(ctx, draft)
      assert_pending(ctx, draft)
      assert financial_state(ctx) == before
    end

    test "a dismissed #{kind} can be reopened until another submission replaces it", ctx do
      command = request(ctx, unquote(kind))
      first = stage!(ctx, command)
      task_id = first.result["task_id"]
      assert {:ok, _} = FinancialProposals.dismiss(ctx.reviewer, first.id)
      task = Inbox.get_task!(task_id, ctx.opts)
      assert {:ok, _} = Inbox.reopen_task(task, ctx.opts)
      assert_pending(ctx, first)

      assert {:ok, _} = FinancialProposals.dismiss(ctx.reviewer, first.id)
      replacement = stage!(ctx, rescan(command))
      refute first.id == replacement.id
      assert {:error, _} = Inbox.reopen_task(Inbox.get_task!(task_id, ctx.opts), ctx.opts)
      assert Inbox.get_task!(task_id, ctx.opts).status == :dismissed
      assert Finance.get_proposal!(first.id, ctx.opts).status == :dismissed
      assert {:error, :stale_proposal} = approve(ctx, first)
      assert_pending(ctx, replacement)
      assert {:ok, _} = approve(ctx, replacement)
      assert {:error, _} = Inbox.reopen_task(Inbox.get_task!(task_id, ctx.opts), ctx.opts)
    end
  end

  test "a journal-only reviewer cannot discover, include or stage invoice work", ctx do
    {_, _, _, actor} = AccountsFixtures.user_with_role_fixture(:accountant, %{tenant: ctx.tenant})
    {:ok, batch} = Workspace.create(actor, %{"title" => "Journals"}, "journal-review")
    command = Map.delete(request(ctx, :invoice), "batch_id")

    assert {:error, _} =
             Workspace.changes(
               actor,
               batch.id,
               %{"revision" => batch.revision, "changes" => [command]},
               "invoice"
             )

    assert Finance.list_proposals!(ctx.opts) == []
    draft = stage!(ctx, command)
    assert {:ok, []} = Workspace.inbox(actor)
    include = %{"action" => "include", "id" => draft.id}

    assert {:error, _} =
             Workspace.changes(
               actor,
               batch.id,
               %{"revision" => batch.revision, "changes" => [include]},
               "claim"
             )

    assert {:error, :forbidden} = FinancialProposals.approve(actor, draft.id, draft.digest)
    assert {:ok, [%{id: id}]} = Workspace.inbox(ctx.reviewer)
    assert id == draft.id
    assert_pending(ctx, draft)
  end

  test "claiming an API draft excludes other batches and blocks Inbox actions for all reviewers",
       ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    draft = stage!(ctx, request(ctx, :invoice))
    id = draft.id
    task = Inbox.get_task!(draft.result["task_id"], ctx.opts)
    {:ok, batch} = Workspace.create(owner, %{"title" => "Claimed"}, "owner")
    stage = %{"revision" => batch.revision, "changes" => [%{"action" => "include", "id" => id}]}
    assert {:ok, claimed} = Workspace.changes(owner, batch.id, stage, "claim")

    for reviewer <- [owner, other] do
      assert {:ok, []} = Workspace.inbox(reviewer)
      {:ok, another} = Workspace.create(reviewer, %{"title" => "Another"}, "another")
      assert {:error, _} = Workspace.changes(reviewer, another.id, stage, "second-claim")

      assert {:error, :workspace_required} =
               FinancialProposals.approve(reviewer, id, draft.digest)

      assert [{^id, {:error, :workspace_required}}] =
               FinancialProposals.approve_selected(reviewer, [{id, draft.digest}])

      assert {:error, _} = FinancialProposals.approve_workspace_item(reviewer, id, draft.digest)
      assert {:error, _} = FinancialProposals.dismiss(reviewer, id)
      assert {:error, _} = Inbox.dismiss_task(task, %{}, FinancialProposals.opts(reviewer))
    end

    assert_pending(ctx, draft)
    assert Finance.list_canonical_invoices!(ctx.opts) == []

    dismiss = %{
      "revision" => claimed.revision,
      "changes" => [%{"action" => "dismiss", "id" => id}]
    }

    assert {:ok, %{items: [%{status: "dismissed"}]}} =
             Workspace.changes(owner, batch.id, dismiss, "dismiss")

    dismissed = Inbox.get_task!(task.id, ctx.opts)
    assert dismissed.status == :dismissed

    for reviewer <- [owner, other] do
      assert {:error, _} = Inbox.reopen_task(dismissed, FinancialProposals.opts(reviewer))
    end

    assert Finance.get_proposal!(id, ctx.opts).status == :dismissed
    assert Inbox.get_task!(task.id, ctx.opts).status == :dismissed
  end

  for reason <- [:removed, :deactivated, :demoted] do
    test "a claimed submission returns to reviewers when its owner is #{reason}", ctx do
      owner = ctx.reviewer
      {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
      draft = stage!(ctx, request(ctx, :invoice))
      include = [%{"action" => "include", "id" => draft.id}]
      claim!(owner, include)
      assert {:ok, []} = Workspace.inbox(other)

      end_access(unquote(reason), ctx.tenant, owner)
      assert {:ok, [%{id: id}]} = Workspace.inbox(other)
      assert id == draft.id

      # The next claim is exclusive again.
      {batch, claimed} = claim!(other, include)
      {_, _, _, third} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
      assert {:ok, []} = Workspace.inbox(third)

      assert {:error, :workspace_required} =
               FinancialProposals.approve(third, id, draft.digest)

      selected = %{"revision" => claimed.revision, "ids" => [id]}
      assert {:ok, %{ready: true} = preview} = Workspace.preview(other, batch.id, selected)
      execute = Map.put(selected, "fingerprint", preview.fingerprint)

      assert {:ok, %{items: [%{status: "applied"}]}} =
               Workspace.execute(other, batch.id, execute, "x")

      assert [_] = Finance.list_canonical_invoices!(FinancialProposals.opts(other))
    end
  end

  test "the Inbox can approve or dismiss a submission after its owner leaves", ctx do
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    first = stage!(ctx, request(ctx, :invoice))

    second = second_invoice!(ctx)

    claim!(ctx.reviewer, for(p <- [first, second], do: %{"action" => "include", "id" => p.id}))
    end_access(:deactivated, ctx.tenant, ctx.reviewer)

    assert {:ok, %{status: :complete}} =
             FinancialProposals.approve(other, first.id, first.digest)

    assert {:ok, %{status: :dismissed}} = FinancialProposals.dismiss(other, second.id)
  end

  test "reclaiming an interrupted approval retires the old decision and keeps completed work",
       ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    first = stage!(ctx, request(ctx, :invoice))
    draft = second_invoice!(ctx)

    {_, batch} =
      claim!(owner, for(p <- [first, draft], do: %{"action" => "include", "id" => p.id}))

    original = preview!(owner, batch, [first.id, draft.id])

    assert {:error, :unauthorized} =
             Workspace.execute(owner, batch.id, original, "approve", fn ->
               if Finance.get_proposal!(first.id, ctx.opts).status == :complete,
                 do: {:error, :unauthorized},
                 else: :ok
             end)

    assert {:ok, %{resume: ^original} = interrupted} = Workspace.show(owner, batch.id)
    assert {:ok, evidence} = Workspace.evidence(owner, batch.id, draft.id)
    before = financial_state(ctx)
    assert [_] = before.invoices
    user = end_access(:deactivated, ctx.tenant, owner)
    {_, replacement} = claim!(other, [%{"action" => "include", "id" => draft.id}])
    decision = preview!(other, replacement, [draft.id])
    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))

    for key <- ["approve", "retry"] do
      assert {:error, :stale_proposal} = Workspace.execute(owner, batch.id, original, key)
    end

    assert {:ok, old} = Workspace.show(owner, batch.id)
    assert old.revision > interrupted.revision
    assert [%{status: "applied"} = posted] = old.items
    assert posted.id == first.id
    refute Map.has_key?(old, :resume)
    assert {:error, :not_found} = Workspace.evidence(owner, batch.id, draft.id)
    assert {:ok, ^evidence} = Workspace.evidence(other, replacement.id, draft.id)
    assert financial_state(ctx) == before

    assert {:ok, %{items: [%{status: "applied"}]} = result} =
             Workspace.execute(other, replacement.id, decision, "post")

    assert Finance.get_proposal!(draft.id, ctx.opts).approved_by_id == other.user.id
    after_posting = financial_state(ctx)
    assert [_, _] = after_posting.invoices
    assert {:ok, ^result} = Workspace.execute(other, replacement.id, decision, "post")
    assert financial_state(ctx) == after_posting
  end

  test "a returning reviewer cannot preview, edit or dismiss another reviewer's claim", ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    draft = stage!(ctx, request(ctx, :invoice))
    include = %{"action" => "include", "id" => draft.id}
    {_, batch} = claim!(owner, [include])
    original = preview!(owner, batch, [draft.id])
    user = end_access(:deactivated, ctx.tenant, owner)
    {_, replacement} = claim!(other, [include])
    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))

    assert {:ok, %{items: []} = old} = Workspace.show(owner, batch.id)
    assert {:error, :stale_proposal} = Workspace.execute(owner, old.id, original, "stale")
    selected = %{"revision" => old.revision, "ids" => [draft.id]}
    assert {:error, :invalid_selection} = Workspace.preview(owner, old.id, selected)

    for change <- [
          include,
          %{"action" => "dismiss", "id" => draft.id},
          %{"action" => "set_invoice_accounts", "id" => draft.id, "account_ids" => [ctx.income]}
        ] do
      edit = %{"revision" => old.revision, "changes" => [change]}
      assert {:error, _} = Workspace.changes(owner, old.id, edit, Ecto.UUID.generate())
    end

    assert {:ok, ^replacement} = Workspace.show(other, replacement.id)
    assert_pending(ctx, draft)
  end

  test "a failed inclusion leaves the original batch and preview intact", ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    draft = stage!(ctx, request(ctx, :invoice))
    include = %{"action" => "include", "id" => draft.id}
    {_, batch} = claim!(owner, [include])
    original = preview!(owner, batch, [draft.id])
    user = end_access(:deactivated, ctx.tenant, owner)

    {:ok, target} = Workspace.create(other, %{"title" => "Review"}, "new")
    invalid = %{"revision" => target.revision, "changes" => [include, include]}
    assert {:error, :invalid_proposal} = Workspace.changes(other, target.id, invalid, "duplicate")
    assert {:ok, ^target} = Workspace.show(other, target.id)

    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))
    assert {:ok, ^batch} = Workspace.show(owner, batch.id)

    assert {:ok, %{items: [%{status: "applied"}]}} =
             Workspace.execute(owner, batch.id, original, "x")
  end

  test "transferring an unselected draft leaves an unrelated execution resumable", ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    first = stage!(ctx, request(ctx, :invoice))
    draft = second_invoice!(ctx)

    {_, batch} =
      claim!(owner, for(p <- [first, draft], do: %{"action" => "include", "id" => p.id}))

    original = preview!(owner, batch, [first.id])

    assert {:error, :unauthorized} =
             Workspace.execute(owner, batch.id, original, "approve", fn ->
               {:error, :unauthorized}
             end)

    user = end_access(:deactivated, ctx.tenant, owner)
    claim!(other, [%{"action" => "include", "id" => draft.id}])
    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))

    assert {:ok, %{resume: ^original}} = Workspace.show(owner, batch.id)

    assert {:ok, %{items: [%{status: "applied"}]}} =
             Workspace.execute(owner, batch.id, original, "retry")

    assert_pending(ctx, draft)
  end

  test "an owner who returns cannot approve what another reviewer already posted", ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    draft = stage!(ctx, request(ctx, :invoice))
    {batch, claimed} = claim!(owner, [%{"action" => "include", "id" => draft.id}])
    selected = %{"revision" => claimed.revision, "ids" => [draft.id]}
    {:ok, preview} = Workspace.preview(owner, batch.id, selected)
    execute = Map.put(selected, "fingerprint", preview.fingerprint)

    # Access ends after the approval is recorded, before the item is applied.
    assert {:error, :unauthorized} =
             Workspace.execute(owner, batch.id, execute, "x", fn -> {:error, :unauthorized} end)

    user = end_access(:deactivated, ctx.tenant, owner)
    assert {:ok, _} = FinancialProposals.approve(other, draft.id, draft.digest)
    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))

    assert {:ok, resumed} = Workspace.execute(owner, batch.id, execute, "x")
    assert [%{status: "applied"}] = resumed.items
    refute Map.has_key?(resumed, :resume)
    assert [_] = Finance.list_canonical_invoices!(FinancialProposals.opts(other))
  end

  test "a private draft stops reserving its document after its owner leaves", ctx do
    claim!(ctx.reviewer, [Map.delete(request(ctx, :invoice), "batch_id")])
    assert {:error, :duplicate_invoice} = submit(ctx.client, request(ctx, :invoice))
    end_access(:removed, ctx.tenant, ctx.reviewer)
    assert {:ok, %{"id" => id}} = submit(ctx.client, request(ctx, :invoice))
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    assert {:ok, [%{id: ^id}]} = Workspace.inbox(other)
    assert {:error, :duplicate_invoice} = submit(ctx.client, request(ctx, :invoice))
  end

  test "a restored reviewer cannot post a PDF imported under a corrected number", ctx do
    {batch, item, corrected} = private_invoice(ctx)
    approved = preview!(ctx.reviewer, batch, [item.id])
    assert {:error, :duplicate_invoice} = submit(ctx.client, corrected)

    user = end_access(:deactivated, ctx.tenant, ctx.reviewer)
    other = admin(ctx.tenant)
    replacement = stage!(%{ctx | opts: FinancialProposals.opts(other)}, corrected)
    assert {:ok, _} = FinancialProposals.approve(other, replacement.id, replacement.digest)
    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))

    assert {:error, :stale_proposal} =
             Workspace.execute(ctx.reviewer, batch.id, approved, "old-approval")

    assert {:ok, %{ready: false, items: [blocked]}} =
             Workspace.preview(ctx.reviewer, batch.id, Map.delete(approved, "fingerprint"))

    assert :duplicate_invoice in blocked.blockers
    assert [%{document_number: "STUDIO-18"}] = Finance.list_canonical_invoices!(ctx.opts)
    assert [job] = all_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant.id})
    assert :ok = RunPoliciesWorker.perform(job)

    assert [%{status: :posted} = entry] =
             Ledger.list_journal_entries!(ctx.opts ++ [load: [:lines]])

    revenue = Enum.find(entry.lines, &(&1.account_id == ctx.income))
    assert Decimal.equal?(revenue.credit_amount, "100.00")
  end

  test "an interrupted approval is held if another operator imported the PDF", ctx do
    {batch, item, corrected} = private_invoice(ctx)
    command = preview!(ctx.reviewer, batch, [item.id])

    assert {:error, :unauthorized} =
             Workspace.execute(ctx.reviewer, batch.id, command, "resume", fn ->
               {:error, :unauthorized}
             end)

    user = end_access(:deactivated, ctx.tenant, ctx.reviewer)
    other = admin(ctx.tenant)
    {_, replacement} = claim!(other, [Map.delete(corrected, "batch_id")])
    [new] = replacement.items
    approval = preview!(other, replacement, [new.id])

    assert {:ok, %{items: [%{status: "applied"}]}} =
             Workspace.execute(other, replacement.id, approval, "replacement")

    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))

    assert {:ok, %{items: [%{status: "held", document_id: nil}]}} =
             Workspace.execute(ctx.reviewer, batch.id, command, "resume")

    assert [%{document_number: "STUDIO-18"}] = Finance.list_canonical_invoices!(ctx.opts)
  end

  test "two pending imports of the same PDF conflict in a selection even with different numbers",
       ctx do
    {batch, item, corrected} = private_invoice(ctx)
    user = end_access(:deactivated, ctx.tenant, ctx.reviewer)
    assert {:ok, %{"id" => id}} = submit(ctx.client, corrected)
    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))

    edit = %{"revision" => batch.revision, "changes" => [%{"action" => "include", "id" => id}]}
    assert {:ok, saved} = Workspace.changes(ctx.reviewer, batch.id, edit, "include")
    both = %{"revision" => saved.revision, "ids" => [item.id, id]}
    assert {:ok, %{ready: false, items: items}} = Workspace.preview(ctx.reviewer, saved.id, both)
    assert Enum.all?(items, &(:conflicting_selection in &1.blockers))
    assert %{"ids" => [^id]} = preview!(ctx.reviewer, saved, [id])
  end

  test "Inbox approval rechecks the PDF after a competing private import completes", ctx do
    {batch, item, corrected} = private_invoice(ctx)
    user = end_access(:deactivated, ctx.tenant, ctx.reviewer)
    assert {:ok, %{"id" => id}} = submit(ctx.client, corrected)
    Repo.update!(Ecto.Changeset.change(user, deactivated_at: nil))
    incoming = Finance.get_proposal!(id, ctx.opts)

    command = preview!(ctx.reviewer, batch, [item.id])

    assert {:ok, %{items: [%{status: "applied"}]}} =
             Workspace.execute(ctx.reviewer, batch.id, command, "approve")

    assert {:error, :duplicate_invoice} = approve(ctx, incoming)
    assert_pending(ctx, incoming)
    assert [%{document_number: "STUDIO-17"}] = Finance.list_canonical_invoices!(ctx.opts)
  end

  test "deleting an account removes its private batches and returns claimed submissions", ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    submission = stage!(ctx, request(ctx, :invoice))

    own = fn number ->
      request(ctx, :invoice)
      |> Map.delete("batch_id")
      |> put_in(["payload", "document_number"], number)
      |> Map.put("evidence", [file("own.pdf", "application/pdf", "%PDF-1.7\n#{number}\n%%EOF")])
    end

    {batch, claimed} =
      claim!(owner, [
        %{"action" => "include", "id" => submission.id},
        own.("APPLIED-1"),
        own.("DRAFT-1"),
        own.("DISMISSED-1")
      ])

    [_, applied, draft, dismissed] = claimed.items
    selected = %{"revision" => claimed.revision, "ids" => [applied.id]}
    {:ok, preview} = Workspace.preview(owner, batch.id, selected)
    execute = Map.put(selected, "fingerprint", preview.fingerprint)
    {:ok, done} = Workspace.execute(owner, batch.id, execute, "execute")
    drop = [%{"action" => "dismiss", "id" => dismissed.id}]
    edit = %{"revision" => done.revision, "changes" => drop}
    {:ok, _} = Workspace.changes(owner, batch.id, edit, "dismiss")
    {kept, _} = claim!(other, [own.("OTHER-1")])

    uploads = fn -> Repo.with_tenant(ctx.tenant.id, fn -> Repo.all(Upload) end) end
    before = Map.new(uploads.(), &{&1.id, &1.storage_path})

    private =
      for item <- [draft, dismissed] do
        [ref] = Finance.get_proposal!(item.id, ctx.opts).evidence["attachments"]
        ref["id"]
      end

    assert :ok = Deletion.delete_private_user_data(owner.user.id)

    remaining = Finance.list_proposals!(FinancialProposals.opts(other)) |> Enum.map(& &1.id)
    assert submission.id in remaining and applied.id in remaining
    refute draft.id in remaining or dismissed.id in remaining
    assert MapSet.new(uploads.(), & &1.id) == MapSet.new(Map.keys(before) -- private)

    Repo.with_tenant(ctx.tenant.id, fn ->
      assert [%{id: id}] = Repo.all(Batch)
      assert id == kept.id
      assert Repo.all(Request) |> Enum.all?(&(&1.owner_id == other.user.id))
    end)

    # The file cleanup is queued with the row deletion and leaves company files.
    assert [job] =
             all_enqueued(worker: TenantDeletionCleanupWorker, args: %{scope_id: ctx.tenant.id})

    assert :ok = TenantDeletionCleanupWorker.perform(job)

    for {id, key} <- before do
      assert match?({:ok, _}, Storage.get_upload(key)) == id not in private
    end

    # Another reviewer can act on the released submission straight away.
    assert {:ok, [%{id: released}]} = Workspace.inbox(other)
    assert released == submission.id
    assert {:ok, _} = FinancialProposals.approve(other, submission.id, submission.digest)
  end

  test "a later invalid edit rolls back only that edit's uploaded evidence", ctx do
    {:ok, batch} = Workspace.create(ctx.reviewer, %{"title" => "Files"}, "files")
    invoice = Map.delete(request(ctx, :invoice), "batch_id")
    stage = %{"revision" => batch.revision, "changes" => [invoice]}
    {:ok, saved} = Workspace.changes(ctx.reviewer, batch.id, stage, "first")
    files = fn -> Path.wildcard(ctx.tmp_dir <> "/**/*") |> Enum.filter(&File.regular?/1) end
    assert [_] = original = files.()

    second = invoice |> rescan() |> put_in(["payload", "document_number"], "SECOND-123")
    changes = %{"revision" => saved.revision, "changes" => [second, %{"action" => "invalid"}]}
    assert {:error, _} = Workspace.changes(ctx.reviewer, batch.id, changes, "rollback")
    assert files.() == original
    assert {:ok, ^saved} = Workspace.show(ctx.reviewer, batch.id)

    assert {:ok, _} =
             Workspace.changes(
               ctx.reviewer,
               batch.id,
               %{changes | "changes" => [second]},
               "retry"
             )

    assert length(files.()) == 2
  end

  test "shared review and evidence reads cannot expose another operator's draft", ctx do
    owner = ctx.reviewer
    {_, _, _, other} = AccountsFixtures.member_fixture(%{tenant: ctx.tenant})
    {:ok, batch} = Workspace.create(owner, %{"title" => "Private"}, "new")
    command = Map.delete(request(ctx, :invoice), "batch_id")
    stage = %{"revision" => batch.revision, "changes" => [command]}
    assert {:ok, %{items: [%{id: id}]}} = Workspace.changes(owner, batch.id, stage, "stage")
    assert {:ok, draft} = FinancialProposals.get(owner, id)
    upload_id = hd(draft.evidence["attachments"])["id"]
    assert {:ok, _} = FinancialProposals.evidence_upload(owner, id, upload_id)
    assert {:error, :not_found} = FinancialProposals.get(other, id)
    assert {:error, :unavailable} = FinancialProposals.evidence_upload(other, id, upload_id)
    assert {:error, :not_found} = Workspace.evidence(other, batch.id, id)
    assert {:error, :not_found} = FinancialProposals.approve(other, id, draft.digest)
    assert Finance.list_canonical_invoices!(ctx.opts) == []

    # The resource enforces this too, for readers that skip the shared function.
    key = Actor.for_api_client(ctx.tenant, scopes: ["finance:read"])

    for reader <- [other, key] do
      assert Finance.list_proposals!(FinancialProposals.opts(reader)) == []
    end

    assert [%{id: ^id}] = Finance.list_proposals!(FinancialProposals.opts(owner))
  end

  test "the operator can include a submitted PDF and review a linked screenshot in one selection",
       ctx do
    actor = ctx.reviewer
    invoice = stage!(ctx, request(ctx, :invoice))
    assert {:ok, [available]} = Workspace.inbox(actor)
    assert available.id == invoice.id
    assert available.customer_id == ctx.customer
    assert available.customer_name == "Studio"
    assert {:ok, batch} = Workspace.create(actor, %{"title" => "Studio"}, "batch")

    receipt = %{
      "action" => "record_payment",
      "evidence" => [file("bank.jpg", "image/jpeg", <<255, 216, 255, "Bank deposits">>)],
      "payload" => %{
        "invoice_proposal_id" => invoice.id,
        "deposit_account_id" => ctx.bank,
        "payment_date" => "2026-11-10",
        "reference" => "ACH",
        "currency" => "USD",
        "amount" => "100.00"
      }
    }

    changes = %{
      "revision" => batch.revision,
      "changes" => [%{"action" => "include", "id" => invoice.id}, receipt]
    }

    assert {:ok, batch} = Workspace.changes(actor, batch.id, changes, "items")

    for item <- batch.items do
      assert item.customer_id == ctx.customer
      assert item.customer_name == "Studio"
    end

    assert {:ok, []} = Workspace.inbox(actor)
    assert {:ok, source} = Workspace.evidence(actor, batch.id, invoice.id)
    assert source["base64_content"] == hd(request(ctx, :invoice)["evidence"])["base64_content"]
    [_, payment] = batch.items
    assert {:error, :forbidden} = Workspace.evidence(ctx.client, batch.id, invoice.id)
    assert {:error, :forbidden} = Workspace.show(ctx.client, batch.id)
    selected = %{"revision" => batch.revision, "ids" => [payment.id]}
    assert {:ok, %{ready: false, items: [blocked]}} = Workspace.preview(actor, batch.id, selected)
    assert :invoice_not_selected in blocked.blockers
    selected = %{selected | "ids" => [payment.id, invoice.id]}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(actor, batch.id, selected)
    assert Finance.list_canonical_invoices!(ctx.opts) == []
    execute = Map.put(selected, "fingerprint", preview.fingerprint)

    assert {:error, :unauthorized} =
             Workspace.execute(actor, batch.id, execute, "approve", fn ->
               {:error, :unauthorized}
             end)

    assert {:error, :workspace_required} = approve(ctx, invoice)
    assert {:error, _} = FinancialProposals.dismiss(actor, invoice.id)
    assert_pending(ctx, invoice)
    assert {:ok, result} = Workspace.execute(actor, batch.id, execute, "approve")
    assert Enum.all?(result.items, &(&1.status == "applied"))

    assert Enum.all?(
             result.items,
             &(&1.customer_id == ctx.customer and &1.customer_name == "Studio")
           )

    assert [%{payment_status: :paid}] = Finance.list_canonical_invoices!(ctx.opts)
    assert [%{}] = Finance.list_canonical_payments!(ctx.opts)
    assert Inbox.get_task!(invoice.result["task_id"], ctx.opts).status == :resolved
    assert {:ok, %{status: :complete}} = approve(ctx, invoice)
    assert [_] = Finance.list_canonical_invoices!(ctx.opts)

    assert {:ok, %{"status" => "applied"} = remote} =
             FinancialProposals.get_external(ctx.client, invoice.id)

    refute Map.has_key?(remote, "payload")
    refute Map.has_key?(remote, "evidence")
    refute Map.has_key?(remote, "customer_id")
    refute Map.has_key?(remote, "customer_name")
  end

  test "a reviewer can enter an invoice and its payment without original files", ctx do
    actor = ctx.reviewer
    {:ok, batch} = Workspace.create(actor, %{"title" => "No files"}, "new")
    invoice = Map.drop(request(ctx, :invoice), ["batch_id", "evidence"])
    assert {:ok, batch} = change(actor, batch, [invoice], "invoice")
    assert [%{evidence: nil, id: invoice_id}] = batch.items
    assert {:error, :invalid_evidence} = Workspace.evidence(actor, batch.id, invoice_id)

    receipt =
      payment_request(ctx, %{"invoice_proposal_id" => invoice_id}, "2026-11-10")
      |> Map.delete("evidence")
      |> put_in(["payload", "amount"], "100.00")

    assert {:ok, batch} = change(actor, batch, [receipt], "receipt")

    # The invoice number and the deposit still identify each document.
    again = put_in(invoice, ["payload", "document_number"], "studio-17")
    assert {:error, :duplicate_invoice} = change(actor, batch, [again], "same-number")
    scanned = Map.delete(request(ctx, :invoice), "batch_id")
    assert {:error, :duplicate_invoice} = change(actor, batch, [scanned], "same-with-a-file")
    assert {:error, :duplicate_invoice} = submit(ctx.client, request(ctx, :invoice))
    renamed = put_in(receipt, ["payload", "reference"], "Another reference")
    assert {:error, :duplicate_payment} = change(actor, batch, [renamed], "same-deposit")

    # Two invoices without files share nothing except the missing file.
    other = put_in(invoice, ["payload", "document_number"], "STUDIO-18")
    assert {:ok, batch} = change(actor, batch, [other], "second-invoice")

    command = preview!(actor, batch, Enum.map(batch.items, & &1.id))
    assert {:ok, result} = Workspace.execute(actor, batch.id, command, "approve")
    assert Enum.all?(result.items, &(&1.status == "applied"))

    invoices = Finance.list_canonical_invoices!(ctx.opts)
    assert Enum.sort(Enum.map(invoices, & &1.document_number)) == ["STUDIO-17", "STUDIO-18"]
    assert Enum.all?(invoices, &is_nil(&1.attachment_filename))
    assert [%{}] = Finance.list_canonical_payments!(ctx.opts)
    assert Repo.all(from(a in Attachment, where: a.tenant_id == ^ctx.tenant.id)) == []
    assert Path.wildcard(ctx.tmp_dir <> "/**/*") |> Enum.filter(&File.regular?/1) == []
  end

  test "a client can submit an invoice and its payment without original files", ctx do
    command = Map.delete(request(ctx, :invoice), "evidence")
    assert {:ok, receipt} = submit(ctx.client, command, "no-file")
    assert {:ok, ^receipt} = submit(ctx.client, command, "no-file")

    # A retry that adds a file is a different request for the same invoice.
    scanned = request(ctx, :invoice)
    assert {:error, :idempotency_conflict} = submit(ctx.client, scanned, "no-file")
    assert {:error, :duplicate_invoice} = submit(ctx.client, scanned)
    invoice = Finance.get_proposal!(receipt["id"], ctx.opts)

    # Dismissing and reopening a draft works without a file to compare.
    assert {:ok, _} = FinancialProposals.dismiss(ctx.reviewer, invoice.id)
    task = Inbox.get_task!(invoice.result["task_id"], ctx.opts)
    assert {:ok, _} = Inbox.reopen_task(task, ctx.opts)
    assert_pending(ctx, invoice)

    other = put_in(command, ["payload", "document_number"], "STUDIO-18")
    assert {:ok, _} = submit(ctx.client, other)

    payment =
      payment_request(ctx, %{"invoice_proposal_id" => invoice.id}, "2026-11-10")
      |> Map.delete("evidence")

    draft = stage!(ctx, payment)
    renamed = put_in(payment, ["payload", "reference"], "Another reference")
    assert {:error, :duplicate_payment} = submit(ctx.client, renamed)

    assert {:ok, %{status: :complete}} = approve(ctx, invoice)
    assert {:ok, %{status: :complete}} = approve(ctx, draft)
    assert [%{attachment_filename: nil}] = Finance.list_canonical_invoices!(ctx.opts)
    assert [%{}] = Finance.list_canonical_payments!(ctx.opts)
  end

  test "an invoice keeps its products, hours and rates from draft to posted invoice", ctx do
    item = item!(ctx, "Design work")

    lines = [
      item_line(ctx, item, "Page layout", "2.5", "80.00", "200.00"),
      item_line(ctx, item, "Logo sketches", "3", "80.00", "240.00")
    ]

    command = invoice_with(ctx, lines, "440.00")
    {:ok, batch} = Workspace.create(ctx.reviewer, %{"title" => "Hours"}, "hours")
    assert {:ok, batch} = change(ctx.reviewer, batch, [command], "stage")
    names = %{item.id => "Design work"}
    assert [%{id: id, item_names: ^names}] = batch.items

    # Changing the revenue account keeps the product.
    [shipping] = Ledger.get_account_by_slot!("shipping_income", ctx.opts)
    accounts = [shipping.id, ctx.income]
    edit = %{"action" => "set_invoice_accounts", "id" => id, "account_ids" => accounts}
    assert {:ok, batch} = change(ctx.reviewer, batch, [edit], "accounts")
    assert [%{item_names: ^names, payload: %{"lines" => [%{"item_id" => _} | _]}}] = batch.items

    command = preview!(ctx.reviewer, batch, [id])

    assert {:ok, %{items: [%{status: "applied"}]}} =
             Workspace.execute(ctx.reviewer, batch.id, command, "approve")

    [invoice] = Finance.list_canonical_invoices!(ctx.opts)
    detail = Document.load_document_detail!(invoice.id, %{include_related?: false}, ctx.opts)

    assert [{"Page layout", "2.5"}, {"Logo sketches", "3"}] ==
             for(l <- detail.lines, do: {l.description, to_string(Decimal.normalize(l.quantity))})

    for line <- detail.lines do
      assert line.dimensions["product_id"] == item.id
      assert Decimal.equal?(line.dimensions["unit_amount"], "80")
    end
  end

  test "only active products that this company sells can be used", ctx do
    item = item!(ctx, "Design work")
    line = &item_line(ctx, &1, "Work", "1", "100.00", "100.00")
    ok = invoice_with(ctx, [line.(item)], "100.00")

    other = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {_, _, _, stranger} = AccountsFixtures.member_fixture(%{tenant: other})
    other_opts = FinancialProposals.opts(stranger)
    [income] = Ledger.get_account_by_slot!("revenue", other_opts)
    foreign = item!(%{tenant: other, opts: other_opts, income: income.id}, "Foreign")

    for id <- [foreign.id, Ecto.UUID.generate(), "Design work", "", nil, 7] do
      bad = put_in(ok, ["payload", "lines", Access.at(0), "item_id"], id)
      assert {:error, {:invalid_proposal, _}} = submit(ctx.client, bad)
    end

    draft = stage!(ctx, ok)

    for {field, off, on} <- [{:active, false, true}, {:is_sold, false, true}] do
      set_item!(item, [{field, off}])
      assert {:error, :stale_proposal} = approve(ctx, draft)
      set_item!(item, [{field, on}])
    end

    # The reviewer approved a name. A renamed product needs another look.
    set_item!(item, name: "Hardware")
    assert {:error, :stale_proposal} = approve(ctx, draft)
    assert_pending(ctx, draft)
    set_item!(item, name: "Design work")
    assert {:ok, %{status: :complete}} = approve(ctx, draft)
  end

  defp item!(ctx, name) do
    Finance.create_canonical_item!(
      %{
        tenant_id: ctx.tenant.id,
        canonical: %{
          "source_system" => "manual",
          "source_id" => Ecto.UUID.generate(),
          "name" => name,
          "item_type" => "service",
          "is_sold" => true,
          "is_purchased" => false,
          "revenue_account_id" => ctx.income
        }
      },
      ctx.opts
    )
  end

  defp set_item!(item, changes), do: update_record!(Item, item, changes)

  # Tenant isolation hides the record from an update outside its tenant.
  defp update_record!(resource, record, changes) do
    query = from(r in resource, where: r.id == ^record.id)
    {1, _} = Repo.with_tenant(record.tenant_id, fn -> Repo.update_all(query, set: changes) end)
  end

  defp item_line(ctx, item, description, quantity, price, amount) do
    %{
      "item_id" => item.id,
      "account_id" => ctx.income,
      "description" => description,
      "quantity" => quantity,
      "unit_price" => price,
      "amount" => amount
    }
  end

  defp invoice_with(ctx, lines, total) do
    request(ctx, :invoice)
    |> Map.drop(["batch_id", "evidence"])
    |> update_in(["payload"], &Map.merge(&1, %{"lines" => lines, "total_amount" => total}))
  end

  test "an empty file list is refused, and a lost file never counts as optional", ctx do
    for kind <- [:invoice, :payment] do
      command = request(ctx, kind)
      assert {:error, :invalid_evidence} = submit(ctx.client, Map.put(command, "evidence", []))
    end

    submitted =
      request(ctx, :invoice)
      |> put_in(["payload", "document_number"], "STUDIO-20")
      |> rescan()
      |> then(&stage!(ctx, &1))

    lose_file!(submitted)
    assert {:error, :invalid_evidence} = approve(ctx, submitted)
    assert_pending(ctx, submitted)

    {:ok, batch} = Workspace.create(ctx.reviewer, %{"title" => "Files"}, "files")

    invoice =
      request(ctx, :invoice)
      |> Map.delete("batch_id")
      |> put_in(["payload", "document_number"], "STUDIO-19")
      |> rescan()
      |> rescan()

    empty = Map.put(invoice, "evidence", [])
    assert {:error, :invalid_evidence} = change(ctx.reviewer, batch, [empty], "empty")
    extra = invoice |> Map.delete("evidence") |> Map.put("note", "unknown")
    assert {:error, :invalid_proposal} = change(ctx.reviewer, batch, [extra], "extra")

    # A draft staged with a file cannot lose the record of it and still post.
    assert {:ok, %{items: [%{id: id}]} = batch} = change(ctx.reviewer, batch, [invoice], "stage")
    lose_file!(Finance.get_proposal!(id, ctx.opts))
    selection = %{"revision" => batch.revision, "ids" => [id]}
    assert {:error, _} = Workspace.preview(ctx.reviewer, batch.id, selection)
  end

  defp lose_file!(draft) do
    evidence = Map.delete(draft.evidence, "attachments")
    update_record!(Proposal, draft, evidence: evidence)
  end

  defp change(actor, batch, changes, key) do
    Workspace.changes(
      actor,
      batch.id,
      %{"revision" => batch.revision, "changes" => changes},
      key
    )
  end

  defp private_invoice(ctx) do
    request = request(ctx, :invoice)
    {_, batch} = claim!(ctx.reviewer, [Map.delete(request, "batch_id")])
    [item] = batch.items
    {batch, item, put_in(request, ["payload", "document_number"], "STUDIO-18")}
  end

  defp second_invoice!(ctx) do
    stage!(
      ctx,
      ctx |> request(:invoice) |> rescan() |> put_in(["payload", "document_number"], "STUDIO-18")
    )
  end

  defp preview!(actor, batch, ids) do
    selected = %{"revision" => batch.revision, "ids" => ids}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(actor, batch.id, selected)
    Map.put(selected, "fingerprint", preview.fingerprint)
  end

  defp claim!(actor, changes) do
    {:ok, batch} = Workspace.create(actor, %{"title" => "Review"}, Ecto.UUID.generate())
    edit = %{"revision" => batch.revision, "changes" => changes}
    {:ok, claimed} = Workspace.changes(actor, batch.id, edit, Ecto.UUID.generate())
    {batch, claimed}
  end

  defp end_access(:removed, tenant, actor),
    do: :ok = UserManagement.remove_user(tenant, actor.tenant_user, actor: admin(tenant))

  defp end_access(:deactivated, _tenant, actor) do
    User
    |> Repo.get!(actor.user.id)
    |> Ecto.Changeset.change(deactivated_at: DateTime.utc_now())
    |> Repo.update!()
  end

  defp end_access(:demoted, tenant, actor) do
    {:ok, _} =
      UserManagement.update_user_role(actor.tenant_user, :accountant, actor: admin(tenant))
  end

  defp admin(tenant) do
    {_, _, _, actor} = AccountsFixtures.user_with_role_fixture(:admin, %{tenant: tenant})
    actor
  end

  defp client(tenant) do
    Actor.for_api_client(tenant, api_client_id: Ecto.UUID.generate(), scopes: ["proposals:write"])
  end

  defp request(ctx, :invoice) do
    %{
      "action" => "import_invoice",
      "batch_id" => "studio",
      "evidence" => [file("studio.pdf", "application/pdf", "%PDF-1.7\nStudio invoice\n%%EOF")],
      "payload" => %{
        "document_number" => "STUDIO-17",
        "customer_id" => ctx.customer,
        "document_date" => "2026-11-01",
        "due_date" => "2026-11-30",
        "currency" => "USD",
        "total_amount" => "100.00",
        "lines" => [
          %{"account_id" => ctx.income, "description" => "Design", "amount" => "100.00"}
        ]
      }
    }
  end

  defp request(ctx, :payment) do
    invoice_draft = stage!(ctx, request(ctx, :invoice))
    assert {:ok, invoice} = approve(ctx, invoice_draft)
    payment_request(ctx, %{"invoice_id" => invoice.result["document_id"]}, "2026-11-10")
  end

  defp payment_request(ctx, target, date) do
    %{
      "action" => "record_payment",
      "evidence" => [file("bank.jpg", "image/jpeg", <<255, 216, 255, "Bank deposits">>)],
      "payload" =>
        Map.merge(target, %{
          "deposit_account_id" => ctx.bank,
          "payment_date" => date,
          "reference" => "Bank transfer",
          "currency" => "USD",
          "amount" => "40.00"
        })
    }
  end

  defp file(name, type, bytes) do
    %{"filename" => name, "content_type" => type, "base64_content" => Base.encode64(bytes)}
  end

  defp rescan(command) do
    update_in(command, ["evidence", Access.at(0), "base64_content"], fn encoded ->
      Base.encode64(Base.decode64!(encoded) <> " alternate crop")
    end)
  end

  defp submit(client, command, key \\ Ecto.UUID.generate()) do
    FinancialProposals.submit_external(client, command, key)
  end

  defp stage!(ctx, command) do
    assert {:ok, %{"id" => id}} = submit(ctx.client, command)
    Finance.get_proposal!(id, ctx.opts)
  end

  defp approve(ctx, draft) do
    FinancialProposals.approve(ctx.reviewer, draft.id, draft.digest)
  end

  defp assert_pending(ctx, draft) do
    assert Finance.get_proposal!(draft.id, ctx.opts).status == :draft
    assert Inbox.get_task!(draft.result["task_id"], ctx.opts).status == :open
  end

  defp assert_payment_draft(ctx, recorded) do
    assert recorded.status == :complete
    assert [payment] = Finance.list_canonical_payments!(ctx.opts)
    assert payment.id == recorded.result["document_id"]
    assert payment.status == :completed

    query = where(CanonicalVersion, document_id: ^payment.id, latest: true)
    version = TenantRecords.one!(ctx.tenant.id, query)

    assert [job] = all_enqueued(worker: RunPoliciesWorker, args: %{version_id: version.id})
    assert :ok = RunPoliciesWorker.perform(job)
    assert :ok = RunPoliciesWorker.perform(job)
    assert [draft] = Ledger.list_journal_entries!(ctx.opts)
    assert draft.canonical_document_id == payment.id
    assert draft.status == :draft
    assert is_nil(draft.posted_at)
    assert {:ok, _} = PolicyJournalApproval.review(ctx.reviewer, draft.id)
  end

  defp require_approval!(ctx, invoice_approval? \\ false) do
    assert {:ok, _} =
             Tenants.update_tenant(
               ctx.tenant,
               %{
                 posting_mode: :require_approval,
                 approval_settings: %{"invoice" => invoice_approval?}
               },
               FinancialProposals.opts(admin(ctx.tenant))
             )
  end

  defp financial_state(ctx) do
    counts =
      for schema <- [Attachment, CanonicalMutation, CanonicalVersion, DocumentEdge, Upload],
          into: %{} do
        {schema, TenantRecords.count(ctx.tenant.id, schema)}
      end

    %{
      counts: counts,
      proposals: Map.new(Finance.list_proposals!(ctx.opts), &{&1.id, &1.status}),
      tasks: Map.new(Inbox.list_tasks!(ctx.opts), &{&1.id, &1.status}),
      invoices:
        Enum.map(Finance.list_canonical_invoices!(ctx.opts), fn invoice ->
          {invoice.id, invoice.payment_status, invoice.balance_due, invoice.amount_paid}
        end),
      payments: Enum.map(Finance.list_canonical_payments!(ctx.opts), & &1.id),
      journal: Enum.map(Ledger.list_journal_entries!(ctx.opts), & &1.id),
      jobs:
        Enum.map(
          all_enqueued(worker: RunPoliciesWorker, args: %{tenant_id: ctx.tenant.id}),
          & &1.id
        )
    }
  end

  defp configure_storage(key, value) do
    old = Application.fetch_env(:backfill_core, key)
    Application.put_env(:backfill_core, key, value)

    on_exit(fn ->
      case old do
        {:ok, previous} -> Application.put_env(:backfill_core, key, previous)
        :error -> Application.delete_env(:backfill_core, key)
      end
    end)
  end
end

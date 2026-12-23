# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.PostingTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Accounts.User
  alias Backfill.{AccountsFixtures, Actor, FinancialProposals, Repo, TenantsFixtures}
  alias Backfill.Domains.{Finance, Ledger}
  alias Backfill.FinancialProposals.{Posting, Workspace}
  alias Backfill.Resources.{CanonicalMutation, CanonicalVersion, DocumentEdge}
  alias Backfill.Test.TenantRecords
  alias Backfill.Workers.{InvoiceEmailWorker, RunPoliciesWorker}
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag production_shaped: true, tmp_dir: true

  setup %{tmp_dir: dir} do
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

    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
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
    {:ok, batch} = Workspace.create(ctx.actor, %{"title" => "Freight"}, "new")
    {:ok, batch} = edit(ctx, batch, [Map.delete(original, "batch_id")])
    [item] = batch.items

    user = Repo.get!(User, ctx.actor.user.id)
    inactive = Repo.update!(Ecto.Changeset.change(user, deactivated_at: DateTime.utc_now()))
    corrected = put_in(original, ["payload", "document_number"], "F-102")
    {:ok, %{"id" => id}} = FinancialProposals.submit_external(ctx.client, corrected, "corrected")
    Repo.update!(Ecto.Changeset.change(inactive, deactivated_at: nil))
    incoming = Finance.get_proposal!(id, ctx.opts)

    selection = %{"revision" => batch.revision, "ids" => [item.id]}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    request = Map.put(selection, "fingerprint", preview.fingerprint)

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

  defp invoice_request(ctx) do
    %{
      "action" => "import_invoice",
      "batch_id" => "freight",
      "evidence" => [file("issued.pdf", "application/pdf", "%PDF-1.4\nSynthetic invoice\n%%EOF")],
      "payload" => %{
        "customer_id" => ctx.customer,
        "document_number" => "F-101",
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

  defp payment_request(ctx, proposal_id) do
    %{
      "action" => "record_payment",
      "batch_id" => "freight",
      "evidence" => [
        file("deposit.png", "image/png", <<137, 80, 78, 71, 13, 10, 26, 10, "Synthetic deposit">>)
      ],
      "payload" => %{
        "invoice_proposal_id" => proposal_id,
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

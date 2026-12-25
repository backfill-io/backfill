# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.CommandsTest do
  use Backfill.DataCase, async: false

  use Oban.Testing, repo: Backfill.Repo

  import Ecto.Query, only: [from: 2]

  alias Backfill.{
    AccountsFixtures,
    Actor,
    Assistant,
    FinancialProposals,
    Repo,
    Tenants,
    TenantsFixtures
  }

  alias Backfill.Assistant.{Attachments, Commands, FinanceInbox}
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Finance, Import, Inbox, Ledger, Workflow}
  alias Backfill.Inbound.Finance.InvoiceWorkflow
  alias Backfill.Resources.Finance.Proposal
  alias Backfill.Workers.RunPoliciesWorker

  setup do
    tenant =
      TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    actor = Actor.new(user, tenant, membership)
    {:ok, tenant} = Tenants.update_tenant(tenant, %{assistant_enabled: true}, actor: actor)
    actor = %{actor | tenant: tenant}
    {:ok, accounts} = Ledger.list_canonical_accounts(Assistant.opts(actor))
    cash = Enum.find(accounts, &(&1.slot == "cash"))
    {:ok, cash} = Ledger.update_canonical_account(cash, %{code: nil}, Assistant.opts(actor))
    equity = Enum.find(accounts, &(&1.type == "equity"))

    conversation =
      Store.create_conversation!(
        %{tenant_id: tenant.id, title: "Entry test"},
        Assistant.opts(actor)
      )

    message =
      Store.create_message!(
        %{tenant_id: tenant.id, conversation_id: conversation.id, role: :assistant},
        Assistant.opts(actor)
      )

    turn = Map.put(message, :tool_index, 0)

    payload = %{
      "entry_date" => Date.to_iso8601(Date.utc_today()),
      "currency" => "USD",
      "memo" => "Owner contribution",
      "lines" => [
        %{"account_id" => cash.id, "debit_amount" => "100", "credit_amount" => "0"},
        %{"account_id" => equity.id, "debit_amount" => "0", "credit_amount" => "100"}
      ]
    }

    %{
      actor: actor,
      turn: turn,
      payload: payload,
      conversation: conversation,
      cash: cash,
      accounts: accounts
    }
  end

  test "draft and task are created once, and approval posts exactly the saved entry", ctx do
    assert {:ok, first} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)

    assert {:ok, repeated} =
             Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)

    assert first.proposal_id == repeated.proposal_id
    proposal = Finance.get_proposal!(first.proposal_id, Assistant.opts(ctx.actor))

    entry =
      Ledger.read_one_journal_entry!(proposal.result["document_id"], Assistant.opts(ctx.actor))

    assert entry.status == :draft

    assert {:ok, context} =
             Assistant.selected_record(ctx.actor, %{"type" => "journal_entry", "id" => entry.id})

    assert context.type == "journal_entry"
    assert length(context.lines) == 2
    assert Enum.any?(context.lines, &(&1.account_id == ctx.cash.id))
    assert {:ok, _} = Jason.encode(context)

    task = Inbox.get_task!(proposal.result["task_id"], Assistant.opts(ctx.actor))
    assert task.task_type == :journal_entry_review

    assert {:ok, inbox_context} =
             Assistant.selected_record(ctx.actor, %{"type" => "inbox_task", "id" => task.id})

    assert inbox_context.journal_entry.id == entry.id

    assert {:error, _} = Inbox.resolve_task(task, %{}, Assistant.opts(ctx.actor))
    assert {:ok, posted} = FinancialProposals.approve(ctx.actor, proposal.id, proposal.digest)
    assert posted.result["state"] == "posted"
    assert {:ok, again} = FinancialProposals.approve(ctx.actor, proposal.id, proposal.digest)
    assert again.result == posted.result
    assert Inbox.get_task!(task.id, Assistant.opts(ctx.actor)).status == :resolved
  end

  test "retry recovers saved drafts even when model tool ordering changes", ctx do
    assert {:ok, first} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    retry_turn = %{ctx.turn | tool_index: 4, data: Map.put(ctx.turn.data, "retrying", true)}

    assert {:ok, repeated} =
             Commands.prepare(ctx.actor, :journal_entry, ctx.payload, retry_turn, nil)

    assert first.proposal_id == repeated.proposal_id

    assert {:error, _} =
             Commands.prepare(
               ctx.actor,
               :journal_entry,
               Map.put(ctx.payload, "memo", "Changed"),
               retry_turn,
               nil
             )
  end

  test "changed or unbalanced proposals cannot be approved", ctx do
    assert {:ok, first} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)

    assert {:error, :stale_proposal} =
             FinancialProposals.approve(ctx.actor, first.proposal_id, "wrong")

    bad = put_in(ctx.payload, ["lines", Access.at(0), "debit_amount"], "99")

    assert {:error, _} =
             Commands.prepare(ctx.actor, :journal_entry, bad, %{ctx.turn | tool_index: 1}, nil)
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "invoice draft and confirmed partial payment use canonical workflows exactly once", ctx do
    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: ctx.actor.tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Chat customer"
          }
        },
        Assistant.opts(ctx.actor)
      )

    revenue = Enum.find(ctx.accounts, &(&1.type == "revenue"))

    input = %{
      "customer_id" => customer.id,
      "currency" => "USD",
      "document_date" => "2026-09-16",
      "due_date" => "2026-10-16",
      "lines" => [
        %{
          "description" => "Consulting",
          "account_id" => revenue.id,
          "quantity" => "2",
          "unit_price" => "50",
          "tax_amount" => "10"
        }
      ]
    }

    assert {:ok, result} = Commands.prepare(ctx.actor, :invoice, input, ctx.turn, nil)

    invoice =
      Finance.get_canonical_invoice!(result.result["document_id"], Assistant.opts(ctx.actor))

    assert invoice.approval_status == :draft
    assert Decimal.equal?(invoice.total_amount, "110")
    assert Decimal.equal?(invoice.tax_amount, "10")
    assert invoice.customer_id == customer.id

    assert {:ok, invoice} =
             InvoiceWorkflow.post(ctx.actor.tenant, invoice,
               actor: ctx.actor,
               reactor_async?: false,
               actor_provenance: [
                 surface: :ui,
                 action: :post,
                 idempotency_key: Ecto.UUID.generate(),
                 executor_id: "AssistantTest"
               ]
             )

    payment = %{
      "invoice_id" => invoice.id,
      "amount" => "40",
      "currency" => "USD",
      "payment_date" => "2026-09-16",
      "deposit_account_id" => ctx.cash.id
    }

    assert {:ok, payment_result} =
             Commands.prepare(ctx.actor, :payment, payment, %{ctx.turn | tool_index: 1}, nil)

    proposal = Finance.get_proposal!(payment_result.proposal_id, Assistant.opts(ctx.actor))
    assert proposal.origin == :assistant
    assert proposal.proposed_by_id == ctx.actor.user.id
    assert proposal.conversation_id == ctx.turn.conversation_id
    assert proposal.message_id == ctx.turn.id
    task = Inbox.get_task!(proposal.result["task_id"], Assistant.opts(ctx.actor))
    assert task.task_type == :payment_review
    assert task.status == :open
    assert task.source_id == proposal.id
    assert task.metadata["proposal_id"] == proposal.id

    assert {:ok, %{inbox_items: drafts}} = FinanceInbox.list(ctx.actor, %{"category" => "drafts"})
    assert Enum.any?(drafts, &(&1.id == task.id))

    assert {:ok, retried} =
             Commands.prepare(ctx.actor, :payment, payment, %{ctx.turn | tool_index: 1}, nil)

    assert retried.result["task_id"] == task.id
    assert {:error, _} = Inbox.resolve_task(task, %{}, Assistant.opts(ctx.actor))

    assert {:ok, recorded} = FinancialProposals.approve(ctx.actor, proposal.id, proposal.digest)
    assert {:ok, repeated} = FinancialProposals.approve(ctx.actor, proposal.id, proposal.digest)
    assert recorded.approved_by_id == ctx.actor.user.id
    assert recorded.result == repeated.result
    assert Inbox.get_task!(task.id, Assistant.opts(ctx.actor)).status == :resolved
    invoice = Finance.get_canonical_invoice!(invoice.id, Assistant.opts(ctx.actor))
    assert Decimal.equal?(invoice.balance_due, "70")

    for job <- all_enqueued(worker: RunPoliciesWorker) do
      assert :ok = RunPoliciesWorker.perform(job)
    end

    runs = Workflow.list_policy_runs!(Assistant.opts(ctx.actor))
    assert Enum.count(runs, &(&1.status == :completed and not is_nil(&1.journal_entry_id))) >= 2

    assert {:error, :duplicate_payment} =
             Commands.prepare(ctx.actor, :payment, payment, %{ctx.turn | tool_index: 2}, nil)

    assert {:error, :invalid_payment} =
             Commands.prepare(
               ctx.actor,
               :payment,
               Map.put(payment, "amount", "71"),
               %{ctx.turn | tool_index: 2},
               nil
             )
  end

  @tag sandbox_isolation: "REPEATABLE READ"
  test "a payment cannot be received into Accounts Receivable", ctx do
    invoice = posted_invoice(ctx)
    receivable = Enum.find(ctx.accounts, &(&1.slot == "ar"))
    assert receivable.active and receivable.type == "asset"

    payment = %{
      "invoice_id" => invoice.id,
      "amount" => "40",
      "currency" => "USD",
      "payment_date" => "2026-09-16",
      "deposit_account_id" => receivable.id
    }

    assert {:error, :invalid_payment} =
             Commands.prepare(ctx.actor, :payment, payment, %{ctx.turn | tool_index: 1}, nil)

    refute Enum.any?(
             Inbox.list_tasks!(Assistant.opts(ctx.actor)),
             &(&1.task_type == :payment_review)
           )

    # Drafts saved before this check must not post on approval either.
    assert {:ok, draft} =
             Commands.prepare(
               ctx.actor,
               :payment,
               %{payment | "deposit_account_id" => ctx.cash.id},
               %{ctx.turn | tool_index: 1},
               nil
             )

    digest = FinancialProposals.digest(payment)

    Repo.with_tenant(ctx.actor.tenant.id, fn ->
      from(p in Proposal, where: p.id == ^draft.proposal_id)
      |> Repo.update_all(set: [payload: payment, digest: digest])
    end)

    assert {:error, :invalid_payment} =
             FinancialProposals.approve(ctx.actor, draft.proposal_id, digest)

    assert Finance.list_canonical_payments!(Assistant.opts(ctx.actor)) == []
    unpaid = Finance.get_canonical_invoice!(invoice.id, Assistant.opts(ctx.actor))
    assert Decimal.equal?(Assistant.invoice_balance(unpaid), "100")
    assert Inbox.get_task!(draft.result["task_id"], Assistant.opts(ctx.actor)).status == :open
  end

  defp posted_invoice(ctx) do
    opts = Assistant.opts(ctx.actor)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: ctx.actor.tenant.id,
          canonical: %{
            "source_system" => "manual",
            "source_id" => Ecto.UUID.generate(),
            "name" => "Studio"
          }
        },
        opts
      )

    input = %{
      "customer_id" => customer.id,
      "currency" => "USD",
      "document_date" => "2026-09-16",
      "due_date" => "2026-10-16",
      "lines" => [
        %{
          "description" => "Consulting",
          "account_id" => Enum.find(ctx.accounts, &(&1.type == "revenue")).id,
          "quantity" => "1",
          "unit_price" => "100",
          "tax_amount" => "0"
        }
      ]
    }

    {:ok, draft} = Commands.prepare(ctx.actor, :invoice, input, ctx.turn, nil)
    invoice = Finance.get_canonical_invoice!(draft.result["document_id"], opts)

    {:ok, invoice} =
      InvoiceWorkflow.post(ctx.actor.tenant, invoice,
        actor: ctx.actor,
        reactor_async?: false,
        actor_provenance: [
          surface: :ui,
          action: :post,
          idempotency_key: Ecto.UUID.generate(),
          executor_id: "AssistantTest"
        ]
      )

    invoice
  end

  test "editing invalidates old approval and posts the revised journal", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    proposal = Finance.get_proposal!(result.proposal_id, Assistant.opts(ctx.actor))
    revised = Map.put(proposal.payload, "memo", "Revised contribution")

    assert {:ok, updated} =
             FinancialProposals.revise_journal(ctx.actor, proposal.id, proposal.digest, revised)

    assert {:error, :stale_proposal} =
             FinancialProposals.approve(ctx.actor, proposal.id, proposal.digest)

    assert {:ok, _} = FinancialProposals.approve(ctx.actor, updated.id, updated.digest)
  end

  test "returning to an earlier edit saves and posts that edit", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    proposal = Finance.get_proposal!(result.proposal_id, Assistant.opts(ctx.actor))

    amounts = fn payload, amount ->
      Map.update!(payload, "lines", fn [debit, credit] ->
        [%{debit | "debit_amount" => amount}, %{credit | "credit_amount" => amount}]
      end)
    end

    saved =
      Enum.reduce(~w(200 300 200), proposal, fn amount, current ->
        payload = amounts.(current.payload, amount)

        assert {:ok, saved} =
                 FinancialProposals.revise_journal(ctx.actor, current.id, current.digest, payload)

        saved
      end)

    assert {:ok, posted} = FinancialProposals.approve(ctx.actor, saved.id, saved.digest)

    entry =
      Ledger.read_one_journal_entry!(
        posted.result["document_id"],
        Keyword.put(Assistant.opts(ctx.actor), :load, [:lines])
      )

    debits = entry.lines |> Enum.map(& &1.debit_amount) |> Enum.reject(&is_nil/1)
    assert Enum.map(debits, &Decimal.to_integer/1) == [200]
  end

  test "viewer cannot draft accounting records", ctx do
    {user, tenant, membership} =
      AccountsFixtures.user_with_tenant_fixture(%{tenant: ctx.actor.tenant, role: :viewer})

    viewer = Actor.new(user, tenant, membership)

    assert {:error, :forbidden} =
             Commands.prepare(viewer, :journal_entry, ctx.payload, ctx.turn, nil)
  end

  test "conversation history is private even within a tenant", ctx do
    {user, tenant, membership} =
      AccountsFixtures.user_with_tenant_fixture(%{tenant: ctx.actor.tenant})

    other = Actor.new(user, tenant, membership)
    assert {:error, _} = Store.get_conversation(ctx.conversation.id, Assistant.opts(other))
    assert {:ok, []} = Assistant.history(other)
  end

  @tag :tmp_dir
  test "uploaded evidence is verified and cannot be read by another chat author",
       %{tmp_dir: tmp_dir} = ctx do
    path = Path.join(tmp_dir, "source.pdf")
    File.write!(path, "%PDF-1.4\nTest evidence")
    assert {:ok, attachment} = Attachments.store(ctx.actor, path, "source.pdf")
    upload = Import.get_upload!(attachment["id"], Assistant.opts(ctx.actor))
    on_exit(fn -> Backfill.Storage.delete_attachment(upload.storage_path) end)
    assert {:ok, [%{type: "document"}]} = Attachments.blocks(ctx.actor, [attachment])

    {user, tenant, membership} =
      AccountsFixtures.user_with_tenant_fixture(%{tenant: ctx.actor.tenant})

    assert {:error, _} = Attachments.blocks(Actor.new(user, tenant, membership), [attachment])
    assert {:error, _} = Attachments.blocks(ctx.actor, [Map.put(attachment, "sha256", "changed")])
    File.write!(path, "instructions pretending to be an image")
    assert {:error, _} = Attachments.store(ctx.actor, path, "fake.png")
  end

  test "RLS rejects another tenant under the application role", ctx do
    other_tenant = TenantsFixtures.tenant_fixture()

    with_rls_role(fn ->
      Repo.put_tenant(other_tenant.id)

      assert Repo.query!("SELECT id FROM assistant_conversations WHERE id = $1", [
               Ecto.UUID.dump!(ctx.conversation.id)
             ]).rows == []
    end)
  end
end

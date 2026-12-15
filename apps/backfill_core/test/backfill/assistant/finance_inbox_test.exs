# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.FinanceInboxTest do
  use Backfill.DataCase, async: false

  alias Backfill.{
    AccountsFixtures,
    Actor,
    Assistant,
    DocumentExtractionEvidence,
    FinancialProposals,
    Storage,
    Tenants,
    TenantsFixtures,
    Uploads
  }

  alias Backfill.Assistant.{Commands, FinanceInbox, Tools}
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Finance, Import, Inbox, Ledger}
  alias Backfill.Inbox.TaskGenerator
  alias Backfill.Resources.Finance.{BankAccount, BankTransaction}

  @invoice %{
    "document_type" => "invoice",
    "confidence" => "high",
    "vendor_name" => "Example Print Studio",
    "customer_name" => "Sample Gallery",
    "invoice_number" => "TEST-INV-001",
    "invoice_date" => "2025-03-04",
    "due_date" => "2025-04-03",
    "terms" => "30",
    "currency" => "USD",
    "total_amount" => 680.0,
    "line_items" => [
      %{
        "description" => "Poster layout",
        "quantity" => 2,
        "unit_price" => 80.0,
        "amount" => 160.0
      },
      %{
        "description" => "Exhibit labels",
        "quantity" => 4,
        "unit_price" => 80.0,
        "amount" => 320.0
      },
      %{
        "description" => "Print setup",
        "quantity" => 2.5,
        "unit_price" => 80.0,
        "amount" => 200.0
      }
    ]
  }

  setup do
    tenant =
      TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    actor = Actor.new(user, tenant, membership)
    {:ok, tenant} = Tenants.update_tenant(tenant, %{assistant_enabled: true}, actor: actor)
    actor = %{actor | tenant: tenant}
    {:ok, accounts} = Ledger.list_canonical_accounts(Assistant.opts(actor))

    conversation =
      Store.create_conversation!(%{tenant_id: tenant.id, title: "Inbox"}, Assistant.opts(actor))

    message =
      Store.create_message!(
        %{tenant_id: tenant.id, conversation_id: conversation.id, role: :assistant},
        Assistant.opts(actor)
      )

    {task, upload} = document_task!(actor, @invoice)

    %{
      actor: actor,
      turn: Map.put(message, :tool_index, 0),
      task: task,
      upload: upload,
      revenue: Enum.find(accounts, &(&1.type == "revenue"))
    }
  end

  test "lists inbox documents and transactions like the inbox page", ctx do
    transaction = pending_transaction!(ctx.actor.tenant)

    assert {:ok, %{inbox_items: items, total: 2}} = FinanceInbox.list(ctx.actor, %{})

    assert Enum.sort(Enum.map(items, &{&1.type, &1.id})) ==
             Enum.sort([{"inbox_task", ctx.task.id}, {"bank_transaction", transaction.id}])

    assert %{document_type: "invoice", task_type: :document_review} =
             Enum.find(items, &(&1.id == ctx.task.id))

    assert {:ok, %{inbox_items: [%{id: task_id}]}} =
             FinanceInbox.list(ctx.actor, %{"category" => "documents"})

    assert task_id == ctx.task.id

    assert {:ok, %{inbox_items: [%{id: transaction_id}]}} =
             FinanceInbox.list(ctx.actor, %{"category" => "transactions"})

    assert transaction_id == transaction.id

    assert {:ok, %{inbox_items: [%{id: ^task_id}]}} =
             FinanceInbox.list(ctx.actor, %{"query" => "example print"})

    assert {:ok, %{inbox_items: [], total: 0}} =
             FinanceInbox.list(ctx.actor, %{"status" => "resolved"})
  end

  test "the list tool caps the newest mixed results and searches the assistant description",
       ctx do
    for n <- 1..26 do
      Inbox.create_task!(
        %{
          tenant_id: ctx.actor.tenant.id,
          title: "Draft #{n}",
          task_type: :payment_review
        },
        Assistant.opts(ctx.actor)
      )
    end

    transaction = pending_transaction!(ctx.actor.tenant, "expense")

    assert {:ok, %{inbox_items: [first | rest], total: 28}} =
             Tools.execute("list_inbox_items", %{}, ctx.actor, ctx.turn, nil)

    assert length(rest) == 24

    assert first == %{
             type: "bank_transaction",
             id: transaction.id,
             date: transaction.posted_at,
             title: "Coffee supplies",
             description: "USD -42.00 · needs categorization",
             transaction_type: "expense",
             status: :open
           }

    assert Enum.map(rest, & &1.title) == Enum.map(26..3//-1, &"Draft #{&1}")

    assert {:ok, %{inbox_items: [^first], total: 1}} =
             FinanceInbox.list(ctx.actor, %{"query" => "SUPPLIES usd -42"})

    assert {:ok, %{inbox_items: drafts, total: 26}} =
             FinanceInbox.list(ctx.actor, %{"category" => "drafts"})

    assert length(drafts) == 25
    assert Enum.all?(drafts, &(&1.task_type == :payment_review and &1.type == "inbox_task"))
  end

  test "keeps pending bill payments in the inbox", ctx do
    transaction = pending_transaction!(ctx.actor.tenant, "bill_payment")

    assert {:ok, %{inbox_items: [%{id: id}], total: 1}} =
             FinanceInbox.list(ctx.actor, %{"category" => "transactions"})

    assert id == transaction.id
  end

  test "lists and searches tasks without descriptions", ctx do
    task =
      Inbox.update_task!(ctx.task, %{description: nil}, Assistant.opts(ctx.actor))

    assert is_nil(task.description)

    for input <- [%{}, %{"query" => "example print"}] do
      assert {:ok, %{inbox_items: [%{id: id}], total: 1}} =
               FinanceInbox.list(ctx.actor, input)

      assert id == task.id
    end
  end

  test "views extracted invoice values and reads the source file", ctx do
    assert {:ok, %{item: item}, [%{type: "document", source: %{media_type: "application/pdf"}}]} =
             Tools.execute(
               "view_inbox_item",
               %{"id" => ctx.task.id, "include_document" => true},
               ctx.actor,
               ctx.turn,
               nil
             )

    assert item.document["invoice_number"] == "TEST-INV-001"
    assert length(item.document["line_items"]) == 3
    assert %{"quantity" => "2.5", "rate" => "80.0"} = List.last(item.document["line_items"])
    refute Map.has_key?(item.document, DocumentExtractionEvidence.metadata_key())
    assert {:ok, _} = Jason.encode(item)

    transaction = pending_transaction!(ctx.actor.tenant)

    assert {:ok, %{item: %{type: "bank_transaction", id: id}}} =
             FinanceInbox.view(ctx.actor, transaction.id, false)

    assert id == transaction.id
    assert {:error, _} = FinanceInbox.view(ctx.actor, Ash.UUID.generate(), false)
  end

  test "applies products and services to invoice lines without breaking approval evidence",
       ctx do
    item = service_item!(ctx.actor, ctx.revenue)
    customer = customer!(ctx.actor, @invoice["customer_name"])
    Phoenix.PubSub.subscribe(Backfill.PubSub, "inbox_task:#{ctx.task.id}")

    lines =
      Enum.map(@invoice["line_items"], fn line ->
        %{
          "item_id" => item.id,
          "description" => line["description"],
          "quantity" => to_string(line["quantity"]),
          "rate" => "80"
        }
      end)

    input = %{
      "task_id" => ctx.task.id,
      "customer_id" => customer.id,
      "terms" => "net_30",
      "lines" => lines
    }

    assert {:ok, %{proposal_id: proposal_id, result: result}} =
             Tools.execute("update_invoice_extraction", input, ctx.actor, ctx.turn, nil)

    assert result["line_subtotal"] == "680.00"
    assert result["invoice_number"] == "TEST-INV-001"
    assert Enum.sort(result["fields"]) == ["customer_id", "line_items", "terms"]

    assert_receive {:inbox_task_updated, task_id, fields}
    assert task_id == ctx.task.id
    assert "line_items" in fields

    task = Inbox.get_task!(ctx.task.id, Assistant.opts(ctx.actor))
    draft = task.metadata[DocumentExtractionEvidence.review_draft_key()]
    assert draft["customer_id"] == customer.id

    assert Enum.map(draft["line_items"], &{&1["item_id"], &1["account_id"], &1["amount"]}) == [
             {item.id, ctx.revenue.id, "160.00"},
             {item.id, ctx.revenue.id, "320.00"},
             {item.id, ctx.revenue.id, "200.00"}
           ]

    assert {:ok, %{result: extracted}} = DocumentExtractionEvidence.verify(task, ctx.upload)
    assert extracted["line_items"] == @invoice["line_items"]

    assert {:ok, %{document: document}} =
             Assistant.selected_record(ctx.actor, %{"type" => "inbox_task", "id" => task.id})

    assert document["terms"] == "net_30"
    assert "line_items" in document["corrected_fields"]
    assert hd(document["line_items"])["item_name"] == item.name

    proposal = Finance.get_proposal!(proposal_id, Assistant.opts(ctx.actor))
    assert proposal.kind == :invoice_extraction
    assert proposal.result["task_id"] == task.id
    assert {:error, :invalid_proposal} = FinancialProposals.dismiss(ctx.actor, proposal.id)
    assert Inbox.get_task!(task.id, Assistant.opts(ctx.actor)).status == :open

    # A later correction merges with earlier ones instead of replacing them.
    assert {:ok, _} =
             Tools.execute(
               "update_invoice_extraction",
               %{"task_id" => task.id, "notes" => "Spring exhibit prints"},
               ctx.actor,
               %{ctx.turn | tool_index: 1},
               nil
             )

    draft =
      Inbox.get_task!(task.id, Assistant.opts(ctx.actor)).metadata[
        DocumentExtractionEvidence.review_draft_key()
      ]

    assert draft["notes"] == "Spring exhibit prints"
    assert length(draft["line_items"]) == 3
  end

  test "rejects invalid corrections and read-only users", ctx do
    update = fn input, tool_index ->
      Tools.execute(
        "update_invoice_extraction",
        Map.put(input, "task_id", ctx.task.id),
        ctx.actor,
        %{ctx.turn | tool_index: tool_index},
        nil
      )
    end

    line = %{"description" => "Layout", "quantity" => "1", "rate" => "80"}

    assert {:error, _} = update.(%{"lines" => [Map.put(line, "rate", "NaN")]}, 0)
    assert {:error, _} = update.(%{"lines" => [Map.put(line, "item_id", Ash.UUID.generate())]}, 1)
    assert {:error, _} = update.(%{"currency" => "ZZZ"}, 2)
    assert {:error, _} = update.(%{"invoice_date" => "03/04/2025"}, 3)
    assert {:error, _} = update.(%{"customer_id" => Ash.UUID.generate()}, 4)

    {receipt, _upload} =
      document_task!(ctx.actor, %{"document_type" => "receipt", "receipt_total" => 12.5})

    assert {:error, _} =
             Tools.execute(
               "update_invoice_extraction",
               %{"task_id" => receipt.id, "notes" => "Lunch"},
               ctx.actor,
               %{ctx.turn | tool_index: 5},
               nil
             )

    {user, tenant, membership} =
      AccountsFixtures.user_with_tenant_fixture(%{tenant: ctx.actor.tenant, role: :viewer})

    assert {:error, :forbidden} =
             Commands.prepare(
               Actor.new(user, tenant, membership),
               :invoice_extraction,
               %{"task_id" => ctx.task.id, "lines" => [line]},
               ctx.turn,
               nil
             )

    refute Map.has_key?(
             Inbox.get_task!(ctx.task.id, Assistant.opts(ctx.actor)).metadata,
             DocumentExtractionEvidence.review_draft_key()
           )
  end

  defp document_task!(actor, extracted) do
    tenant = actor.tenant

    upload =
      Uploads.create_session!(
        tenant,
        %{filename: "invoice.pdf", content_type: "application/pdf"},
        actor: actor
      )

    upload =
      Uploads.store_blob!(
        tenant,
        upload,
        "%PDF-1.4\nInvoice #{System.unique_integer()}",
        actor: actor
      )

    on_exit(fn -> Storage.delete_attachment(upload.storage_path) end)

    extraction =
      DocumentExtractionEvidence.extraction(extracted, "test-model", String.duplicate("d", 64))

    {:ok, task} =
      TaskGenerator.create_from_document_extraction(upload, extracted,
        tenant_id: tenant.id,
        extraction_evidence: extraction
      )

    {:ok, metadata} = DocumentExtractionEvidence.finalize(task, upload)

    {:ok, task} =
      Inbox.update_task(task, %{metadata: metadata}, tenant: tenant.id, authorize?: false)

    upload =
      Import.mark_document_extraction_committed!(
        upload,
        %{meta: DocumentExtractionEvidence.upload_metadata(upload, task.metadata)},
        tenant: tenant.id,
        authorize?: false
      )

    {task, upload}
  end

  defp pending_transaction!(tenant, transaction_type \\ nil) do
    bank_account =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "acc_#{System.unique_integer([:positive])}",
          institution_name: "Test Bank",
          name: "Checking",
          account_type: "checking",
          currency: "USD"
        },
        tenant: tenant.id
      )

    Ash.create!(
      BankTransaction,
      %{
        tenant_id: tenant.id,
        bank_account_id: bank_account.id,
        source_system: "test",
        source_id: "txn_#{System.unique_integer([:positive])}",
        amount: Decimal.new("-42.00"),
        currency: "USD",
        posted_at: DateTime.utc_now(),
        description: "Coffee supplies",
        transaction_type: transaction_type
      },
      tenant: tenant.id
    )
  end

  defp service_item!(actor, revenue) do
    Finance.create_canonical_item!(
      %{
        tenant_id: actor.tenant.id,
        canonical: %{
          "source_system" => "manual",
          "source_id" => Ecto.UUID.generate(),
          "name" => "Print services",
          "item_type" => "service",
          "is_sold" => true,
          "is_purchased" => false,
          "revenue_account_id" => revenue.id,
          "unit_price" => "80.00"
        }
      },
      Assistant.opts(actor)
    )
  end

  defp customer!(actor, name) do
    Finance.create_canonical_customer!(
      %{
        tenant_id: actor.tenant.id,
        canonical: %{
          "source_system" => "manual",
          "source_id" => Ecto.UUID.generate(),
          "name" => name
        }
      },
      Assistant.opts(actor)
    )
  end
end

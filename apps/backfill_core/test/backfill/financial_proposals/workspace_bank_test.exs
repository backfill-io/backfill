# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.FinancialProposals.WorkspaceBankTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, FinancialProposals, TenantsFixtures}
  alias Backfill.Domains.{Banking, Finance, Ledger}
  alias Backfill.FinancialProposals.Workspace
  alias Backfill.Platform.ConnectionDefaults

  @moduletag sandbox_isolation: "REPEATABLE READ", tmp_dir: true

  setup %{tmp_dir: dir} do
    for {key, value} <- [storage_backend: :local, local_storage_path: dir] do
      old = Application.fetch_env(:backfill_core, key)
      Application.put_env(:backfill_core, key, value)

      on_exit(fn ->
        case old do
          {:ok, old} -> Application.put_env(:backfill_core, key, old)
          :error -> Application.delete_env(:backfill_core, key)
        end
      end)
    end

    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {_, _, _, actor} = AccountsFixtures.member_fixture(%{tenant: tenant})
    opts = FinancialProposals.opts(actor)

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{"source_system" => "manual", "source_id" => "studio", "name" => "Studio"}
        },
        opts
      )

    [cash] = Ledger.get_account_by_slot!("bank", opts)
    [expense] = Ledger.get_account_by_slot!("expense", opts)
    [revenue] = Ledger.get_account_by_slot!("revenue", opts)

    bank =
      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "Checking",
          institution_name: "Bank",
          account_type: "checking",
          currency: "USD",
          status: :active,
          gl_account_id: cash.id
        },
        opts
      )

    ctx = %{
      actor: actor,
      tenant: tenant,
      opts: opts,
      customer: customer.id,
      revenue: revenue.id,
      cash: cash.id,
      expense: expense.id,
      bank: bank.id
    }

    {:ok, batch} = Workspace.create(actor, %{"title" => "Review September"}, Ecto.UUID.generate())

    Map.merge(ctx, %{
      batch: batch,
      incoming: transaction(ctx, "47.25"),
      withdrawal: transaction(ctx, "-16.50")
    })
  end

  test "one review applies an existing credit to the new invoice and only categorizes the withdrawal",
       ctx do
    issued = changes(ctx, ctx.batch, [invoice(ctx)])
    [parent] = issued.items
    batch = changes(ctx, issued, [deposit(ctx, parent.id), category(ctx)])
    assert length(batch.items) == 3

    selection = %{
      "revision" => batch.revision,
      "ids" => Enum.map(Enum.reverse(batch.items), & &1.id)
    }

    assert {:ok, forecast} = Workspace.preview(ctx.actor, batch.id, selection)
    assert forecast.ready, inspect(forecast.items)
    [totals] = forecast.totals
    assert Decimal.eq?(totals.debits, "94.50")
    assert Decimal.eq?(totals.credits, "94.50")
    assert Finance.list_canonical_invoices!(ctx.opts) == []
    assert Finance.list_canonical_payments!(ctx.opts) == []
    assert Banking.get_bank_transaction!(ctx.withdrawal.id, ctx.opts).expense_account_id == nil
    assert Banking.get_bank_transaction!(ctx.incoming.id, ctx.opts).status == :pending

    request = Map.put(selection, "fingerprint", forecast.fingerprint)
    key = Ecto.UUID.generate()
    assert {:ok, receipt} = Workspace.execute(ctx.actor, batch.id, request, key)
    assert Enum.all?(receipt.items, &(&1.status == "applied")), inspect(receipt.items)
    assert {:ok, _} = Workspace.execute(ctx.actor, batch.id, request, key)
    assert [invoice] = Finance.list_canonical_invoices!(ctx.opts)
    assert invoice.payment_status == :paid
    assert Decimal.eq?(invoice.balance_due, 0)
    assert [payment] = Finance.list_canonical_payments!(ctx.opts)
    assert payment.source_system == "bank_transaction"
    assert Decimal.eq?(payment.amount, "47.25")
    incoming = Banking.get_bank_transaction!(ctx.incoming.id, ctx.opts)
    assert incoming.status == :posted
    assert incoming.transaction_type == "invoice_payment"
    withdrawal = Banking.get_bank_transaction!(ctx.withdrawal.id, ctx.opts)
    assert withdrawal.status == :pending
    assert withdrawal.expense_account_id == ctx.expense
    assert is_nil(withdrawal.canonical_document_version_id)
  end

  test "a deposit applies when the company has no native connection yet", ctx do
    issued = changes(ctx, ctx.batch, [invoice(ctx)])
    [parent] = issued.items
    imported = execute(ctx, issued, [parent.id])

    assert {:error, :api_connection_required} = ConnectionDefaults.api_connection_id(ctx.tenant)
    batch = changes(ctx, imported, [deposit(ctx, parent.id)])
    applied = execute(ctx, batch, [List.last(batch.items).id])
    assert Enum.map(applied.items, & &1.status) == ["applied", "applied"]
    assert [%{payment_status: :paid}] = Finance.list_canonical_invoices!(ctx.opts)
  end

  test "a bank row categorized after preview cannot be overwritten by stale approval", ctx do
    batch = changes(ctx, ctx.batch, [category(ctx)])
    [item] = batch.items
    selection = %{"revision" => batch.revision, "ids" => [item.id]}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    [other] = Ledger.get_account_by_slot!("cogs", ctx.opts)

    Banking.categorize_bank_transaction!(
      ctx.withdrawal,
      %{transaction_type: "expense", expense_account_id: other.id},
      ctx.opts
    )

    assert {:ok, %{ready: false}} = Workspace.preview(ctx.actor, batch.id, selection)
    request = Map.put(selection, "fingerprint", preview.fingerprint)
    assert {:error, _} = Workspace.execute(ctx.actor, batch.id, request, Ecto.UUID.generate())

    assert Banking.get_bank_transaction!(ctx.withdrawal.id, ctx.opts).expense_account_id ==
             other.id
  end

  defp execute(ctx, batch, ids) do
    selection = %{"revision" => batch.revision, "ids" => ids}
    assert {:ok, %{ready: true} = preview} = Workspace.preview(ctx.actor, batch.id, selection)
    request = Map.put(selection, "fingerprint", preview.fingerprint)
    assert {:ok, done} = Workspace.execute(ctx.actor, batch.id, request, Ecto.UUID.generate())
    done
  end

  defp changes(ctx, batch, changes) do
    params = %{"revision" => batch.revision, "changes" => changes}
    assert {:ok, updated} = Workspace.changes(ctx.actor, batch.id, params, Ecto.UUID.generate())
    updated
  end

  defp transaction(ctx, amount) do
    Banking.create_bank_transaction!(
      %{
        tenant_id: ctx.tenant.id,
        bank_account_id: ctx.bank,
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        amount: Decimal.new(amount),
        currency: "USD",
        posted_at: ~U[2026-09-13 09:30:00Z],
        description: "Bank transaction",
        transaction_type: "other",
        status: :pending
      },
      ctx.opts
    )
  end

  defp invoice(ctx) do
    %{
      "action" => "import_invoice",
      "evidence" => [
        %{
          "filename" => "invoice.pdf",
          "content_type" => "application/pdf",
          "base64_content" => Base.encode64("%PDF-1.7\nSynthetic invoice\n%%EOF")
        }
      ],
      "payload" => %{
        "customer_id" => ctx.customer,
        "document_number" => "INV-17",
        "document_date" => "2026-09-02",
        "due_date" => "2026-09-29",
        "currency" => "USD",
        "total_amount" => "47.25",
        "lines" => [
          %{"account_id" => ctx.revenue, "amount" => "47.25", "description" => "Design"}
        ]
      }
    }
  end

  defp deposit(ctx, invoice_id) do
    %{
      "action" => "apply_deposit",
      "payload" =>
        Map.merge(bank_input(ctx.incoming), %{
          "invoice_proposal_id" => invoice_id,
          "customer_id" => ctx.customer,
          "deposit_to_account_id" => ctx.cash
        })
    }
  end

  defp category(ctx),
    do: %{
      "action" => "categorize",
      "payload" => Map.put(bank_input(ctx.withdrawal), "expense_account_id", ctx.expense)
    }

  defp bank_input(tx) do
    %{
      "bank_transaction_id" => tx.id,
      "bank_account_id" => tx.bank_account_id,
      "currency" => tx.currency,
      "amount" => Decimal.to_string(tx.amount, :normal),
      "posted_at" => DateTime.to_iso8601(tx.posted_at)
    }
  end
end

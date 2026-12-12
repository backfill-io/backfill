# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.BankCategorizationTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, Actor, Assistant, Tenants, TenantsFixtures}
  alias Backfill.Assistant.Tools
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Banking, Ledger}

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, _, member} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    actor = Actor.new(user, tenant, member)
    {:ok, tenant} = Tenants.update_tenant(tenant, %{assistant_enabled: true}, actor: actor)
    actor = %{actor | tenant: tenant}
    opts = Assistant.opts(actor)
    accounts = Map.new(Ledger.list_canonical_accounts!(opts), &{&1.slot, &1})
    bank = bank!(tenant.id, "Example Bank")

    conversation =
      Store.create_conversation!(%{tenant_id: tenant.id, title: "Bank register"}, opts)

    message =
      Store.create_message!(
        %{tenant_id: tenant.id, conversation_id: conversation.id, role: :assistant},
        opts
      )

    %{
      actor: actor,
      accounts: accounts,
      opts: opts,
      bank: bank,
      turn: Map.put(message, :tool_index, 0)
    }
  end

  test "saves each category in the register once, without a selection, posting or replacing a transfer",
       ctx do
    first = transaction!(ctx.bank, "credit_card_charge", "-12")
    second = transaction!(ctx.bank, "expense", "-6")
    payment = transaction!(ctx.bank, "refund", "123")

    payment =
      Banking.categorize_bank_transaction!(
        payment,
        %{transfer_account_id: ctx.accounts["bank"].id},
        ctx.opts
      )

    expense = ctx.accounts["expense"]
    hosting = ctx.accounts["cogs"]

    rows = [row(first, expense), row(second, hosting), row(payment, expense)]
    assert {:ok, %{proposal_id: id, result: saved}} = run(ctx, rows)
    assert saved["categorized_count"] == 2
    assert saved["skipped_count"] == 1

    assert Enum.map(saved["transactions"], & &1["status"]) == [
             "categorized",
             "categorized",
             "skipped"
           ]

    first = Banking.get_bank_transaction!(first.id, ctx.opts)
    assert first.expense_account_id == expense.id
    assert first.expense_account_code == expense.code
    assert first.transaction_type == "credit_card_charge"
    assert first.status == :pending
    assert first.canonical_document_version_id == nil
    assert Banking.get_bank_transaction!(second.id, ctx.opts).expense_account_id == hosting.id

    assert Banking.get_bank_transaction!(payment.id, ctx.opts).transfer_account_id ==
             ctx.accounts["bank"].id

    assert Banking.get_bank_transaction!(payment.id, ctx.opts).expense_account_id == nil

    retry = %{ctx.turn | tool_index: 6, data: Map.put(ctx.turn.data, "retrying", true)}
    assert {:ok, %{proposal_id: ^id, result: ^saved}} = run(%{ctx | turn: retry}, rows)
    assert Banking.get_bank_transaction!(first.id, ctx.opts).updated_at == first.updated_at
  end

  test "a resumed pass can save remaining rows and cannot overwrite an earlier batch", ctx do
    first = transaction!(ctx.bank, "expense", "-6")
    second = transaction!(ctx.bank, "credit_card_charge", "-12")
    apps = ctx.accounts["expense"]
    hosting = ctx.accounts["cogs"]
    assert {:ok, %{status: :complete}} = run(ctx, [row(first, apps)])

    first = Banking.get_bank_transaction!(first.id, ctx.opts)
    retry = %{ctx.turn | data: Map.put(ctx.turn.data, "retrying", true)}
    rows = [row(first, hosting), row(second, hosting)]

    assert {:ok, %{result: %{"transactions" => [skipped, saved]}}} =
             run(%{ctx | turn: retry}, rows)

    assert %{"status" => "skipped", "description" => "Software"} = skipped
    assert %{"status" => "categorized"} = saved
    assert Banking.get_bank_transaction!(first.id, ctx.opts).expense_account_id == apps.id
    assert Banking.get_bank_transaction!(second.id, ctx.opts).expense_account_id == hosting.id
  end

  test "skips rows outside the account, stale versions, completed work and invalid categories",
       ctx do
    other_bank = bank!(ctx.actor.tenant.id, "Other")
    other_tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    foreign_bank = bank!(other_tenant.id, "Another company")

    foreign_category =
      Ledger.list_canonical_accounts!(tenant: other_tenant.id)
      |> Enum.find(&(&1.type == "expense"))

    expense = ctx.accounts["expense"]
    stale = transaction!(ctx.bank, "expense", "-1")
    stale_row = row(stale, expense)
    Banking.categorize_bank_transaction!(stale, %{category: "Changed in the register"}, ctx.opts)
    excluded = transaction!(ctx.bank, "expense", "-2")
    Banking.exclude_bank_transaction!(excluded, %{reason: "duplicate"}, ctx.opts)
    inactive = Ledger.update_canonical_account!(ctx.accounts["cogs"], %{active: false}, ctx.opts)

    rows = [
      stale_row,
      row(excluded, expense),
      row(transaction!(other_bank, "expense", "-3"), expense),
      row(transaction!(foreign_bank, "expense", "-4"), expense),
      row(transaction!(ctx.bank, "expense", "-5"), foreign_category),
      row(transaction!(ctx.bank, "expense", "-6"), ctx.accounts["revenue"]),
      row(transaction!(ctx.bank, "expense", "-7"), inactive),
      row(transaction!(ctx.bank, "transfer_out", "-8"), expense),
      row(transaction!(ctx.bank, "invoice_payment", "9"), ctx.accounts["revenue"], "deposit")
    ]

    assert {:ok, %{result: result}} = run(ctx, rows)
    assert result["categorized_count"] == 0
    assert result["skipped_count"] == length(rows)

    assert Enum.all?(
             result["transactions"],
             &(&1["status"] == "skipped" && is_binary(&1["reason"]))
           )

    assert is_nil(Banking.get_bank_transaction!(stale.id, ctx.opts).expense_account_id)
    assert Banking.get_bank_transaction!(excluded.id, ctx.opts).status == :excluded
  end

  test "assigns income and transfer fields and protects payment direction", ctx do
    revenue = ctx.accounts["revenue"]
    destination = ctx.accounts["bank"]
    deposit = transaction!(ctx.bank, "deposit", "4")
    transfer = transaction!(ctx.bank, "transfer_in", "5")
    wrong_sign = transaction!(ctx.bank, "other", "-3")

    assert {:ok, %{result: %{"categorized_count" => 2, "skipped_count" => 1}}} =
             run(ctx, [
               row(deposit, revenue, "deposit"),
               row(transfer, destination, "transfer_in"),
               row(wrong_sign, revenue, "deposit")
             ])

    assert Banking.get_bank_transaction!(deposit.id, ctx.opts).revenue_account_id == revenue.id

    assert Banking.get_bank_transaction!(transfer.id, ctx.opts).transfer_account_id ==
             destination.id

    assert is_nil(Banking.get_bank_transaction!(wrong_sign.id, ctx.opts).revenue_account_id)
  end

  test "keeps the feed's refund and transfer subtypes and validates their direction", ctx do
    expense = ctx.accounts["expense"]
    destination = ctx.accounts["bank"]
    refund = transaction!(ctx.bank, "refund", "14")
    negative_credit = transaction!(ctx.bank, "credit_card_credit", "-15")
    transfer = transaction!(ctx.bank, "transfer_in", "-8")
    payment = transaction!(ctx.bank, "credit_card_payment", "60")

    rows = [
      row(refund, expense),
      row(negative_credit, expense),
      row(transfer, destination, "transfer_out"),
      row(payment, destination, "transfer_out")
    ]

    assert {:ok, %{result: result}} = run(ctx, rows)
    assert result["categorized_count"] == 1
    assert result["skipped_count"] == 3
    assert Banking.get_bank_transaction!(refund.id, ctx.opts).transaction_type == "refund"
    assert is_nil(Banking.get_bank_transaction!(negative_credit.id, ctx.opts).expense_account_id)
    assert is_nil(Banking.get_bank_transaction!(transfer.id, ctx.opts).transfer_account_id)
    assert is_nil(Banking.get_bank_transaction!(payment.id, ctx.opts).transfer_account_id)
  end

  test "duplicate ids are rejected and a viewer cannot save categories", ctx do
    txn = transaction!(ctx.bank, "expense", "-5")
    entry = row(txn, ctx.accounts["expense"])
    assert {:error, _} = run(ctx, [entry, entry])

    {user, tenant, member} =
      AccountsFixtures.user_with_tenant_fixture(%{tenant: ctx.actor.tenant, role: :viewer})

    assert {:error, :forbidden} = run(%{ctx | actor: Actor.new(user, tenant, member)}, [entry])
    assert is_nil(Banking.get_bank_transaction!(txn.id, ctx.opts).expense_account_id)
  end

  defp run(ctx, rows) do
    Tools.execute(
      "categorize_bank_transactions",
      %{"bank_account_id" => ctx.bank.id, "transactions" => rows},
      ctx.actor,
      ctx.turn,
      nil
    )
  end

  defp row(transaction, category, type \\ "expense") do
    %{
      "transaction_id" => transaction.id,
      "updated_at" => DateTime.to_iso8601(transaction.updated_at),
      "transaction_type" => type,
      "account_id" => category.id
    }
  end

  defp bank!(tenant_id, name) do
    Banking.create_bank_account!(
      %{
        tenant_id: tenant_id,
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        institution_name: name,
        name: name,
        account_type: "credit_card",
        currency: "USD"
      },
      tenant: tenant_id
    )
  end

  defp transaction!(bank, type, amount) do
    Banking.create_bank_transaction!(
      %{
        tenant_id: bank.tenant_id,
        bank_account_id: bank.id,
        source_system: "test",
        source_id: Ecto.UUID.generate(),
        amount: Decimal.new(amount),
        transaction_type: type,
        currency: "USD",
        posted_at: DateTime.utc_now(),
        description: "Software"
      },
      tenant: bank.tenant_id
    )
  end
end

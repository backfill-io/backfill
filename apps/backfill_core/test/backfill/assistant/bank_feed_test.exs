# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Assistant.BankFeedTest do
  use Backfill.DataCase, async: true

  alias Backfill.{AccountsFixtures, Actor, Tenants}
  alias Backfill.Assistant.{BankFeed, Tools}
  alias Backfill.Domains.{Banking, Ledger}

  setup do
    {_, tenant, _, actor} = AccountsFixtures.admin_fixture()
    {:ok, _} = Tenants.update_tenant(tenant, %{assistant_enabled: true}, actor: actor)
    business_card = account!(tenant, "Example Bank", "Business Card", "1234")
    %{actor: actor, tenant: tenant, business_card: business_card}
  end

  test "resolves a bank account by name, institution or mask and preserves ambiguous matches",
       %{actor: actor, tenant: tenant, business_card: business_card} do
    another = account!(tenant, "Example Bank", "Checking", "5678")
    account!(tenant, "Other Bank", "Checking", "9000")
    {_, other_tenant, _, _} = AccountsFixtures.admin_fixture()
    account!(other_tenant, "Example Bank", "Checking", "1234")

    assert {:ok, %{bank_accounts: matches}} =
             Tools.execute("find_bank_accounts", %{"query" => "eXaMpLe BaNk"}, actor, nil, nil)

    assert Enum.map(matches, & &1.id) == [business_card.id, another.id]

    for term <- ["Business", "1234"] do
      assert {:ok, %{bank_accounts: [%{id: id, institution_name: "Example Bank", mask: "1234"}]}} =
               BankFeed.find_accounts(actor, %{"query" => term})

      assert id == business_card.id
    end
  end

  test "pages through the account's pending feed, including categorized rows outside the inbox",
       %{actor: actor, tenant: tenant, business_card: business_card} do
    first = transaction!(business_card, ~U[2025-04-16 00:00:00Z])

    gl =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "checking",
          name: "Checking",
          type: "asset"
        },
        tenant: tenant.id
      )

    transfer =
      Banking.categorize_bank_transaction!(
        first,
        %{transaction_type: "transfer_out", transfer_account_id: gl.id},
        tenant: tenant.id
      )

    ties = for _ <- 1..25, do: transaction!(business_card, ~U[2025-04-15 00:00:00Z])
    excluded = transaction!(business_card)
    Banking.exclude_bank_transaction!(excluded, %{}, tenant: tenant.id)
    transaction!(account!(tenant, "Other Bank", "Checking", "9100"))
    input = %{"bank_account_id" => business_card.id}

    inbox_transactions =
      Banking.list_bank_transactions_needing_attention!(tenant: tenant.id, actor: actor)

    refute Enum.any?(inbox_transactions, &(&1.id == transfer.id))

    assert {:ok, %{total: 26, transactions: rows, next_cursor: cursor}} =
             Tools.execute("list_bank_transactions", input, actor, nil, nil)

    assert is_binary(cursor)
    assert length(rows) == 25
    assert Enum.all?(rows, &(&1.bank_account_id == business_card.id and &1.status == :pending))

    assert %{id: id, transfer_account_id: assigned, description: "Statement description"} =
             hd(rows)

    assert id == transfer.id
    assert assigned == gl.id
    assert hd(rows).category_assigned
    assert Enum.all?(tl(rows), &(&1.category_label == "Software" and !&1.category_assigned))
    assert hd(rows).updated_at == transfer.updated_at
    refute Map.has_key?(hd(rows), :metadata)
    refute Map.has_key?(hd(rows), :reference_number)

    # A transaction leaving the pending set on the first page cannot shift later pages.
    Banking.exclude_bank_transaction!(transfer, %{}, tenant: tenant.id)

    assert {:ok, %{total: 25, transactions: [last], next_cursor: nil}} =
             BankFeed.list_transactions(actor, Map.put(input, "cursor", cursor))

    assert Enum.map(rows ++ [last], & &1.id) == [first.id | Enum.sort(Enum.map(ties, & &1.id))]

    assert {:ok, %{total: 2, transactions: excluded_rows}} =
             BankFeed.list_transactions(actor, Map.put(input, "status", "excluded"))

    assert Enum.all?(excluded_rows, &(&1.status == :excluded))

    assert {:ok, %{total: 27}} =
             BankFeed.list_transactions(actor, Map.put(input, "status", "all"))

    assert {:error, _} = BankFeed.list_transactions(actor, Map.put(input, "cursor", "bad cursor"))
  end

  test "requires access to both the bank account and its transactions", %{
    business_card: business_card,
    tenant: tenant
  } do
    transaction!(business_card)
    input = %{"bank_account_id" => business_card.id}

    for scopes <- [["finance:read"], ["banking:read"]] do
      actor = Actor.for_api_client(tenant, scopes: scopes)
      assert {:error, _} = BankFeed.list_transactions(actor, input)
    end

    {_, _, _, foreign_actor} = AccountsFixtures.admin_fixture()
    assert {:error, _} = BankFeed.list_transactions(foreign_actor, input)
  end

  defp account!(tenant, institution, name, mask) do
    Banking.create_bank_account!(
      %{
        tenant_id: tenant.id,
        institution_name: institution,
        name: name,
        mask: mask,
        currency: "USD",
        account_type: "checking",
        source_system: "test",
        source_id: Ash.UUID.generate()
      },
      tenant: tenant.id
    )
  end

  defp transaction!(account, posted_at \\ ~U[2025-04-14 00:00:00Z]) do
    Banking.create_bank_transaction!(
      %{
        tenant_id: account.tenant_id,
        bank_account_id: account.id,
        posted_at: posted_at,
        amount: "-10.00",
        currency: "USD",
        merchant_name: "Generic merchant",
        description: "Generic merchant",
        raw_description: "Statement description",
        category: "Software",
        metadata: %{"provider_payload" => "private"},
        reference_number: "private reference",
        source_system: "test",
        source_id: Ash.UUID.generate()
      },
      tenant: account.tenant_id
    )
  end
end

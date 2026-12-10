# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.BankTransactionRegisterTest do
  use Backfill.DataCase, async: true

  alias Backfill.AccountsFixtures
  alias Backfill.Domains.{Banking, Finance, Ledger}
  alias Backfill.Finance.BankTransactionRegister

  setup do
    {_, tenant, _, actor} = AccountsFixtures.admin_fixture()
    %{account: account!(tenant.id), actor: actor}
  end

  test "tabs count only the account and inclusive dates, independently of row filters", context do
    account = context.account
    transaction!(account, posted_at: ~U[2026-03-01 23:59:59.999999Z])

    first =
      transaction!(account, posted_at: ~U[2026-03-02 00:00:00Z], transaction_type: "expense")

    last =
      transaction!(account,
        posted_at: ~U[2026-03-02 23:59:59.999999Z],
        transaction_type: "expense"
      )

    excluded = transaction!(account, posted_at: ~U[2026-03-02 12:00:00Z])
    Banking.exclude_bank_transaction!(excluded, %{}, tenant: account.tenant_id)
    transaction!(account, posted_at: ~U[2026-03-03 00:00:00Z])
    transaction!(account!(account.tenant_id), posted_at: first.posted_at)

    filters = [date_from: ~D[2026-03-02], date_to: ~D[2026-03-02], sort_direction: :asc]

    assert {ids, counts} =
             read(context, filters ++ [status: "pending", transaction_type: "expense"])

    assert ids == [first.id, last.id]
    assert counts == %{pending: 2, excluded: 1, reconciled: 0, posted: 0}

    for unmatched <- [
          [search: "absent"],
          [status: "unknown"],
          [customer_id: "invalid"],
          [category_id: "invalid"]
        ] do
      assert {[], ^counts} = read(context, filters ++ unmatched)
    end

    assert {[_prior], _} = read(context, date_to: ~D[2026-03-01])
    assert {[_later], _} = read(context, date_from: ~D[2026-03-03])
  end

  test "search is literal, case-insensitive and spans adjacent values across nil fields",
       context do
    purchase =
      transaction!(context.account,
        merchant_name: "COFFEE",
        category: "50%_off",
        expense_account_code: "6000",
        revenue_account_code: "4000"
      )

    transaction!(context.account, description: "Coffee 50XXoff")

    for term <- ["coffee 50%_", "%_", "6000 4000"] do
      assert {ids, %{pending: 2}} = read(context, search: term, status: :all)
      assert ids == [purchase.id]
    end
  end

  test "sorts numeric amounts and status with stable ties", context do
    a = transaction!(context.account, merchant_name: "Zed", description: "ALPHA", amount: "-100")
    b = transaction!(context.account, merchant_name: "bETa", amount: "-20")
    c = transaction!(context.account, amount: "3")
    Banking.exclude_bank_transaction!(c, %{}, tenant: context.account.tenant_id)

    assert {amounts, _} =
             read(context, status: "all", sort_field: "amount", sort_direction: :desc)

    assert amounts == [c.id, b.id, a.id]
    assert {statuses, _} = read(context, sort_field: "status", sort_direction: :asc)
    assert statuses == [c.id | Enum.sort([a.id, b.id])]
  end

  test "the same category can match any GL account slot, combined with a party filter", context do
    tenant_id = context.account.tenant_id

    gl =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant_id,
          source_system: "test",
          source_id: "gl",
          name: "GL",
          type: "asset"
        },
        tenant: tenant_id
      )

    customer =
      Finance.create_canonical_customer!(
        %{tenant_id: tenant_id, canonical: %{"source_id" => "customer", "name" => "Customer"}},
        tenant: tenant_id
      )

    vendor =
      Ledger.create_canonical_vendor!(
        %{tenant_id: tenant_id, source_system: "test", source_id: "vendor", name: "Vendor"},
        tenant: tenant_id
      )

    expense = transaction!(context.account)
    revenue = transaction!(context.account)
    transfer = transaction!(context.account)
    transaction!(context.account)

    Banking.categorize_bank_transaction!(
      expense,
      %{expense_account_id: gl.id, vendor_id: vendor.id},
      tenant: tenant_id
    )

    Banking.categorize_bank_transaction!(
      revenue,
      %{revenue_account_id: gl.id, customer_id: customer.id},
      tenant: tenant_id
    )

    Banking.categorize_bank_transaction!(transfer, %{transfer_account_id: gl.id},
      tenant: tenant_id
    )

    assert {ids, _} = read(context, category_id: gl.id)
    assert Enum.sort(ids) == Enum.sort([expense.id, revenue.id, transfer.id])
    assert {vendors, _} = read(context, category_id: gl.id, vendor_id: vendor.id)
    assert vendors == [expense.id]
    assert {customers, _} = read(context, category_id: gl.id, customer_id: customer.id)
    assert customers == [revenue.id]
  end

  test "row and count scopes honor the actor", %{account: account} do
    transaction!(account)
    {_, _, _, foreign_actor} = AccountsFixtures.admin_fixture()
    assert {[], %{pending: 0}} = read(%{account: account, actor: foreign_actor}, [])

    assert {:error, %Ash.Error.Forbidden{}} =
             BankTransactionRegister.read(account.id, account.tenant_id, nil, [])
  end

  defp read(%{account: account, actor: actor}, filters) do
    assert {:ok, rows, counts} =
             BankTransactionRegister.read(account.id, account.tenant_id, actor, filters)

    {Enum.map(rows, & &1.id), counts}
  end

  defp account!(tenant_id) do
    Banking.create_bank_account!(
      %{
        tenant_id: tenant_id,
        source_id: Ash.UUID.generate(),
        source_system: "test",
        institution_name: "Test Bank",
        name: "Checking",
        account_type: "checking",
        currency: "USD"
      },
      tenant: tenant_id
    )
  end

  defp transaction!(account, fields \\ []) do
    attrs = %{
      tenant_id: account.tenant_id,
      bank_account_id: account.id,
      source_id: Ash.UUID.generate(),
      source_system: "test",
      posted_at: ~U[2026-03-02 00:00:00Z],
      amount: "1.25",
      currency: "USD"
    }

    Banking.create_bank_transaction!(Map.merge(attrs, Map.new(fields)), tenant: account.tenant_id)
  end
end

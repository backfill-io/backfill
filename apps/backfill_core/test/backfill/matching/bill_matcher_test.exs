# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Matching.BillMatcherTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Ash
  alias Backfill.Actor
  alias Backfill.Domains.Procurement
  alias Backfill.Matching.BillMatcher
  alias Backfill.Resources.DocumentEdge
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.Resources.Finance.BillPayment
  alias Backfill.Resources.Finance.Expense
  alias Backfill.Resources.Finance.Vendor
  alias Backfill.Resources.Finance.VendorBill
  alias Backfill.TenantsFixtures

  require Ash.Query

  setup do
    tenant = TenantsFixtures.tenant_fixture()

    bank_account =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "checking_#{System.unique_integer([:positive])}",
          institution_name: "Test Bank",
          name: "Checking",
          account_type: "checking",
          currency: "USD"
        },
        tenant: tenant.id
      )

    %{
      tenant: tenant,
      bank_account: bank_account,
      reader: Actor.for_api_client(tenant, scopes: ["finance:read"])
    }
  end

  test "ranks tenant payables using the authorized vendor name", %{
    tenant: tenant,
    bank_account: bank_account,
    reader: reader
  } do
    vendor = create_vendor!(tenant, "vnd_acme", "Acme Supply")
    bill = create_vendor_bill!(tenant, vendor.source_id)

    txn =
      create_bank_transaction!(tenant, bank_account,
        amount: Decimal.new("-100.00"),
        description: "ACH payment ACME SUPPLY",
        posted_at: ~U[2026-06-10 12:00:00Z]
      )

    other = TenantsFixtures.tenant_fixture()
    foreign_vendor = create_vendor!(other, vendor.source_id, "Other tenant")
    create_vendor_bill!(other, foreign_vendor.source_id)

    expense =
      Ash.create!(
        Expense,
        %{
          tenant_id: tenant.id,
          amount: Decimal.new("100.00"),
          currency: "USD",
          expense_date: ~D[2026-06-09],
          approval_status: :approved
        },
        tenant: tenant.id
      )

    assert {:ok, [match, runner_up]} =
             BillMatcher.suggest_matches(txn, tenant, actor: reader, date_window_days: 90)

    assert match.document_type == :vendor_bill
    assert match.document.id == bill.id
    assert runner_up.document_type == :expense
    assert runner_up.document.id == expense.id
    assert match.confidence > runner_up.confidence
    assert match.vendor_uuid == vendor.id
    assert match.vendor_name == "Acme Supply"
    assert match.confidence >= 0.9
    assert :vendor_match in match.match_reasons

    foreign_reader = Actor.for_api_client(other, scopes: ["finance:read"])
    assert {:ok, []} = BillMatcher.suggest_matches(txn, tenant, actor: foreign_reader)
  end

  test "payable suggestions require finance read access", %{
    tenant: tenant,
    bank_account: bank_account
  } do
    txn = create_bank_transaction!(tenant, bank_account, amount: Decimal.new("-100"))
    actor = Actor.for_api_client(tenant, scopes: ["banking:read"])

    assert {:error, %Ash.Error.Forbidden{}} =
             BillMatcher.suggest_matches(txn, tenant, actor: actor)

    assert {:error, %Ash.Error.Forbidden{}} = BillMatcher.suggest_matches(txn, tenant)
  end

  test "a suggested vendor bill never mutates without authenticated command authority", %{
    tenant: tenant,
    bank_account: bank_account,
    reader: reader
  } do
    vendor = create_vendor!(tenant, "vnd_settle", "Settlement Vendor")
    bill = create_vendor_bill!(tenant, vendor.source_id)

    txn =
      create_bank_transaction!(tenant, bank_account,
        amount: Decimal.new("-100.00"),
        description: "Settlement Vendor ACH",
        posted_at: ~U[2026-06-10 12:00:00Z]
      )

    assert {:ok, [match]} =
             BillMatcher.suggest_matches(txn, tenant, actor: reader, date_window_days: 90)

    expenses_before =
      Expense
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> length()

    assert {:error, _reason} =
             BillMatcher.link_to_bill(txn, tenant, match, Decimal.new("100.00"))

    reloaded_bill = Procurement.get_canonical_vendor_bill!(bill.id, tenant: tenant.id)
    assert Decimal.equal?(reloaded_bill.amount_paid, Decimal.new("0.00"))
    assert Decimal.equal?(reloaded_bill.amount_remaining, Decimal.new("100.00"))
    assert reloaded_bill.payment_status == :unpaid

    assert BillPayment |> Ash.read!(tenant: tenant.id, authorize?: false) |> Enum.empty?()

    expenses_after =
      Expense
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> length()

    assert expenses_after == expenses_before
  end

  test "a suggested Expense never links without authenticated command authority", %{
    tenant: tenant,
    bank_account: bank_account,
    reader: reader
  } do
    txn =
      create_bank_transaction!(tenant, bank_account,
        amount: Decimal.new("-42.50"),
        description: "Office Depot",
        posted_at: ~U[2026-06-10 12:00:00Z]
      )

    expense =
      Ash.create!(
        Expense,
        %{
          tenant_id: tenant.id,
          amount: Decimal.new("42.50"),
          currency: "USD",
          expense_date: ~D[2026-06-09],
          description: "Office Depot",
          vendor_name: "Office Depot",
          approval_status: :approved
        },
        tenant: tenant.id
      )

    expenses_before =
      Expense
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> length()

    assert {:ok, [match]} =
             BillMatcher.suggest_matches(txn, tenant, actor: reader, date_window_days: 90)

    assert match.document_type == :expense

    assert {:error, _reason} =
             BillMatcher.link_to_bill(txn, tenant, match, Decimal.new("42.50"))

    assert is_nil(Ash.get!(Expense, expense.id, tenant: tenant.id).bank_transaction_id)

    refute DocumentEdge
           |> Ash.Query.filter(
             source_document_id == ^txn.id and target_document_id == ^expense.id and
               edge_type == :matches
           )
           |> Ash.read_one!(tenant: tenant.id, authorize?: false)

    expenses_after =
      Expense
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> length()

    assert expenses_after == expenses_before
  end

  test "ignores deposits and transfer-looking outflows", %{
    tenant: tenant,
    bank_account: bank_account
  } do
    deposit =
      create_bank_transaction!(tenant, bank_account,
        amount: Decimal.new("100.00"),
        description: "Deposit"
      )

    transfer =
      create_bank_transaction!(tenant, bank_account,
        amount: Decimal.new("-100.00"),
        description: "Transfer to savings"
      )

    refute BillMatcher.match_candidate?(deposit)
    refute BillMatcher.match_candidate?(transfer)
  end

  defp create_vendor!(tenant, source_id, name) do
    Ash.create!(
      Vendor,
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: source_id,
        name: name
      },
      tenant: tenant.id
    )
  end

  defp create_vendor_bill!(tenant, vendor_source_id) do
    Ash.create!(
      VendorBill,
      %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: "bill_#{System.unique_integer([:positive])}",
        vendor_id: vendor_source_id,
        approval_status: :approved,
        payment_status: :unpaid,
        currency: "USD",
        total_amount: Decimal.new("100.00"),
        amount_paid: Decimal.new("0.00"),
        amount_remaining: Decimal.new("100.00"),
        bill_date: ~D[2026-06-01],
        due_date: ~D[2026-06-15]
      },
      tenant: tenant.id
    )
  end

  defp create_bank_transaction!(tenant, bank_account, opts) do
    attrs = %{
      tenant_id: tenant.id,
      bank_account_id: bank_account.id,
      source_system: Keyword.get(opts, :source_system, "test"),
      source_id: Keyword.get(opts, :source_id, "txn_#{System.unique_integer([:positive])}"),
      amount: Keyword.fetch!(opts, :amount),
      currency: bank_account.currency,
      posted_at: Keyword.get(opts, :posted_at, DateTime.utc_now()),
      description: Keyword.get(opts, :description, "Test Transaction"),
      merchant_name: Keyword.get(opts, :merchant_name),
      transaction_type: Keyword.get(opts, :transaction_type, "other"),
      status: Keyword.get(opts, :status, :pending)
    }

    Ash.create!(BankTransaction, attrs, tenant: tenant.id)
  end
end

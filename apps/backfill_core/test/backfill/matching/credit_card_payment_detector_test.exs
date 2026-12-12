# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Matching.CreditCardPaymentDetectorTest do
  use Backfill.DataCase, async: true

  alias Ash
  alias Backfill.Domains.Banking
  alias Backfill.Matching.CreditCardPaymentDetector
  alias Backfill.Repo
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.TenantsFixtures

  describe "find_cc_payment_match/3" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      checking =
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

      credit_card =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "cc_#{System.unique_integer([:positive])}",
            institution_name: "Example Bank",
            name: "Example Bank Rewards Card",
            account_type: "credit_card",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, checking: checking, credit_card: credit_card}
    end

    test "finds matching CC payment on credit card account", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      # Bank debit for CC payment (-500)
      # Uses lowercase to match cc_payment_description? patterns
      bank_txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-500.00"),
          description: "example bank credit card autopay",
          posted_at: posted_at
        )

      # CC credit for payment received (+500)
      # Uses lowercase to match the contains filter in find_matching_cc_transaction
      _cc_txn =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("500.00"),
          description: "payment thank you",
          posted_at: posted_at
        )

      {:ok, match} = CreditCardPaymentDetector.find_cc_payment_match(bank_txn, tenant)
      assert match != nil
      assert match.bank_account_id == credit_card.id
      assert Decimal.equal?(match.amount, Decimal.new("500.00"))
    end

    test "respects date window (5 days default)", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      now = DateTime.utc_now()
      seven_days_ago = DateTime.add(now, -7, :day)

      # Bank debit today
      bank_txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-500.00"),
          description: "amex payment",
          posted_at: now
        )

      # CC credit 7 days ago (outside default 5-day window)
      _cc_txn =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("500.00"),
          description: "payment received",
          posted_at: seven_days_ago
        )

      # Default 5-day window - should not match
      {:ok, match} = CreditCardPaymentDetector.find_cc_payment_match(bank_txn, tenant)
      assert match == nil

      # Extended 10-day window - should match
      {:ok, match} =
        CreditCardPaymentDetector.find_cc_payment_match(bank_txn, tenant, date_window_days: 10)

      assert match != nil
    end

    test "ignores already linked transactions", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      bank_txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-500.00"),
          description: "CREDIT CARD PAYMENT",
          posted_at: posted_at
        )

      # Create CC transaction then link it
      cc_txn =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("500.00"),
          description: "PAYMENT RECEIVED",
          posted_at: posted_at
        )

      # Update to mark as already linked
      cc_txn
      |> Ecto.Changeset.change(transfer_pair_id: Ecto.UUID.generate())
      |> Repo.update!()

      {:ok, match} = CreditCardPaymentDetector.find_cc_payment_match(bank_txn, tenant)
      assert match == nil
    end

    test "ignores excluded transactions", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      bank_txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-500.00"),
          description: "VISA AUTOPAY",
          posted_at: posted_at
        )

      _cc_txn =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("500.00"),
          description: "PAYMENT THANK YOU",
          posted_at: posted_at,
          status: "excluded"
        )

      {:ok, match} = CreditCardPaymentDetector.find_cc_payment_match(bank_txn, tenant)
      assert match == nil
    end

    test "only matches debits from checking/savings accounts", %{
      tenant: tenant,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      # CC charge (debit on CC account) - should NOT be a candidate
      cc_charge =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("-100.00"),
          description: "AMEX PAYMENT",
          posted_at: posted_at
        )

      {:ok, match} = CreditCardPaymentDetector.find_cc_payment_match(cc_charge, tenant)
      assert match == nil
    end

    test "returns nil for non-CC payment transactions", %{tenant: tenant, checking: checking} do
      # Regular expense - not a CC payment candidate
      txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-50.00"),
          description: "STARBUCKS COFFEE",
          posted_at: DateTime.utc_now()
        )

      {:ok, match} = CreditCardPaymentDetector.find_cc_payment_match(txn, tenant)
      assert match == nil
    end

    test "matches various CC payment patterns", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      # Patterns are case-sensitive in Ash contains filter
      patterns = [
        "amex epay",
        "american express payment",
        "example bank card pmt",
        "visa payment",
        "mastercard pmt",
        "discover cc payment",
        "credit card autopay"
      ]

      for {pattern, idx} <- Enum.with_index(patterns) do
        bank_txn =
          create_bank_transaction!(tenant, checking,
            amount: Decimal.new("-100.00"),
            description: pattern,
            posted_at: posted_at,
            source_id: "bank_#{idx}"
          )

        _cc_txn =
          create_bank_transaction!(tenant, credit_card,
            amount: Decimal.new("100.00"),
            description: "payment received",
            posted_at: posted_at,
            source_id: "cc_#{idx}"
          )

        {:ok, match} = CreditCardPaymentDetector.find_cc_payment_match(bank_txn, tenant)
        assert match != nil, "Expected match for pattern: #{pattern}"
      end
    end
  end

  describe "link_cc_payment_pair/3" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      checking =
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

      credit_card =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "cc_#{System.unique_integer([:positive])}",
            institution_name: "Example Bank",
            name: "Example Bank Rewards Card",
            account_type: "credit_card",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, checking: checking, credit_card: credit_card}
    end

    test "rejects heuristic credit card pairing without persisted authority", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      bank_txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-500.00"),
          description: "EXAMPLE BANK CARD PAYMENT",
          posted_at: posted_at
        )

      cc_txn =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("500.00"),
          description: "PAYMENT THANK YOU",
          posted_at: posted_at
        )

      assert {:error, :persisted_credit_card_pair_authority_required} =
               CreditCardPaymentDetector.link_cc_payment_pair(bank_txn, cc_txn, tenant)

      assert is_nil(Ash.get!(BankTransaction, bank_txn.id, tenant: tenant.id).transfer_pair_id)
      assert is_nil(Ash.get!(BankTransaction, cc_txn.id, tenant: tenant.id).transfer_pair_id)
    end
  end

  describe "detect_cc_payments/3" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      checking =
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

      credit_card =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "cc_#{System.unique_integer([:positive])}",
            institution_name: "Example Bank",
            name: "Example Bank Rewards Card",
            account_type: "credit_card",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, checking: checking, credit_card: credit_card}
    end

    test "finds unlinked CC payment pairs", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      _bank_txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-500.00"),
          description: "amex payment",
          posted_at: posted_at
        )

      _cc_txn =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("500.00"),
          description: "payment received",
          posted_at: posted_at
        )

      {:ok, pairs} = CreditCardPaymentDetector.detect_cc_payments(checking.id, tenant)

      assert length(pairs) == 1
      {bank, cc} = hd(pairs)
      assert Decimal.equal?(bank.amount, Decimal.new("-500.00"))
      assert Decimal.equal?(cc.amount, Decimal.new("500.00"))
    end

    test "auto_link fails closed without persisted pair authority", %{
      tenant: tenant,
      checking: checking,
      credit_card: credit_card
    } do
      posted_at = DateTime.utc_now()

      bank_txn =
        create_bank_transaction!(tenant, checking,
          amount: Decimal.new("-500.00"),
          description: "example bank credit card autopay",
          posted_at: posted_at
        )

      _cc_txn =
        create_bank_transaction!(tenant, credit_card,
          amount: Decimal.new("500.00"),
          description: "payment thank you",
          posted_at: posted_at
        )

      assert {:error, :persisted_credit_card_pair_authority_required} =
               CreditCardPaymentDetector.detect_cc_payments(checking.id, tenant, auto_link: true)

      reloaded = Ash.get!(BankTransaction, bank_txn.id, tenant: tenant.id)
      assert is_nil(reloaded.transfer_pair_id)
    end
  end

  # Helpers

  defp create_bank_transaction!(tenant, bank_account, opts) do
    attrs = %{
      tenant_id: tenant.id,
      bank_account_id: bank_account.id,
      source_system: Keyword.get(opts, :source_system, "test"),
      source_id: Keyword.get(opts, :source_id, "txn_#{System.unique_integer([:positive])}"),
      amount: Keyword.get(opts, :amount, Decimal.new("50.00")),
      currency: bank_account.currency,
      posted_at: Keyword.get(opts, :posted_at, DateTime.utc_now()),
      description: Keyword.get(opts, :description, "Test Transaction"),
      transaction_type: Keyword.get(opts, :transaction_type, "other"),
      status: Keyword.get(opts, :status, "pending")
    }

    status = Map.fetch!(attrs, :status)
    transaction = Ash.create!(BankTransaction, Map.delete(attrs, :status), tenant: tenant.id)

    if status in [:excluded, "excluded"] do
      Banking.exclude_bank_transaction!(transaction, %{reason: "detector fixture"},
        tenant: tenant.id,
        authorize?: false
      )
    else
      transaction
    end
  end
end

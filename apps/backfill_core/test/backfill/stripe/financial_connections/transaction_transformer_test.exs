# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Stripe.FinancialConnections.TransactionTransformerTest do
  use ExUnit.Case, async: true

  alias Backfill.Stripe.FinancialConnections.TransactionTransformer

  @bank_account_id "ba_test_uuid"
  @account_fixture Path.join(__DIR__, "fixtures/account.json")

  defp base_fc_transaction do
    %{
      "id" => "fctxn_123",
      "account" => "fca_456",
      "amount" => 1050,
      "currency" => "usd",
      "description" => "Direct Deposit ACME CORP",
      "status" => "posted",
      "transacted_at" => 1_677_649_146,
      "status_transitions" => %{"posted_at" => 1_677_649_200},
      "category" => "income",
      "transaction_refresh" => nil
    }
  end

  describe "to_bank_transaction/3" do
    test "transforms basic FC transaction" do
      result =
        TransactionTransformer.to_bank_transaction(base_fc_transaction(), @bank_account_id)

      assert result["source_id"] == "fctxn_123"
      assert result["source_system"] == "stripe_financial_connections"
      assert result["bank_account_id"] == @bank_account_id
      assert result["currency"] == "USD"
      assert result["description"] == "Direct Deposit ACME CORP"
      assert result["raw_description"] == "Direct Deposit ACME CORP"
      assert result["category"] == "income"
      assert result["status"] == "pending"
      assert %DateTime{} = result["posted_at"]
    end

    test "converts amount from cents to decimal" do
      result =
        TransactionTransformer.to_bank_transaction(base_fc_transaction(), @bank_account_id)

      assert Decimal.equal?(result["amount"], Decimal.new("10.50"))
    end

    test "converts minor units using the transaction currency exponent" do
      for {currency, expected} <- [{"jpy", "1050"}, {"kwd", "1.050"}] do
        txn = %{base_fc_transaction() | "currency" => currency}
        result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)

        assert Decimal.equal?(result["amount"], Decimal.new(expected))
      end
    end

    test "handles negative amounts" do
      txn = %{base_fc_transaction() | "amount" => -500}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert Decimal.equal?(result["amount"], Decimal.new("-5.00"))
    end

    test "defaults to zero for missing amount" do
      txn = Map.delete(base_fc_transaction(), "amount")
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert Decimal.equal?(result["amount"], Decimal.new(0))
    end

    test "uppercases currency" do
      txn = %{base_fc_transaction() | "currency" => "eur"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["currency"] == "EUR"
    end

    test "uses the authoritative bank-account currency when a transaction omits it" do
      txn = Map.delete(base_fc_transaction(), "currency")

      result =
        TransactionTransformer.to_bank_transaction(txn, @bank_account_id, currency: "EUR")

      assert result["currency"] == "EUR"
    end

    test "maps void status to excluded" do
      txn = %{base_fc_transaction() | "status" => "void"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["status"] == "excluded"
    end

    test "maps posted status to pending" do
      txn = %{base_fc_transaction() | "status" => "posted"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["status"] == "pending"
    end
  end

  describe "to_bank_transaction/3 transaction type detection" do
    test "detects transfer_in" do
      txn = %{
        base_fc_transaction()
        | "amount" => 5000,
          "description" => "Wire Transfer from Client"
      }

      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["transaction_type"] == "transfer_in"
    end

    test "detects transfer_out" do
      txn = %{base_fc_transaction() | "amount" => -5000, "description" => "ACH Payment to Vendor"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["transaction_type"] == "transfer_out"
    end

    test "detects bank_fee" do
      txn = %{base_fc_transaction() | "amount" => -35, "description" => "Monthly Maintenance Fee"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["transaction_type"] == "bank_fee"
    end

    test "detects refund" do
      txn = %{base_fc_transaction() | "amount" => 2000, "description" => "Refund from Amazon"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["transaction_type"] == "refund"
    end

    test "detects credit_card_payment" do
      txn = %{
        base_fc_transaction()
        | "amount" => -50_000,
          "description" => "Online Payment VISA Card ending 1234"
      }

      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["transaction_type"] == "credit_card_payment"
    end

    test "detects credit_card_charge" do
      txn = %{base_fc_transaction() | "amount" => -2500, "description" => "STARBUCKS STORE 123"}

      result =
        TransactionTransformer.to_bank_transaction(txn, @bank_account_id,
          account_type: "credit_card"
        )

      assert result["transaction_type"] == "credit_card_charge"
    end

    test "defaults positive to deposit" do
      txn = %{base_fc_transaction() | "amount" => 5000, "description" => "Check Deposit"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["transaction_type"] == "deposit"
    end

    test "defaults negative to expense" do
      txn = %{base_fc_transaction() | "amount" => -1500, "description" => "STARBUCKS STORE 123"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["transaction_type"] == "expense"
    end
  end

  describe "to_bank_transaction/3 merchant extraction" do
    test "extracts merchant before double spaces" do
      txn = %{base_fc_transaction() | "description" => "AMAZON  Order #12345 Seattle WA"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["merchant_name"] == "AMAZON"
    end

    test "extracts merchant before asterisk" do
      txn = %{base_fc_transaction() | "description" => "UBER*TRIP"}
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      assert result["merchant_name"] == "UBER"
    end

    test "handles nil description" do
      txn = Map.delete(base_fc_transaction(), "description")
      result = TransactionTransformer.to_bank_transaction(txn, @bank_account_id)
      # merchant_name may be empty string or absent (nil values rejected)
      assert result["merchant_name"] in [nil, ""]
    end
  end

  describe "to_bank_transactions/3" do
    test "transforms batch" do
      txns = [
        base_fc_transaction(),
        %{base_fc_transaction() | "id" => "fctxn_456", "amount" => -200},
        %{base_fc_transaction() | "id" => "fctxn_789", "amount" => 300}
      ]

      results = TransactionTransformer.to_bank_transactions(txns, @bank_account_id)
      assert length(results) == 3
      assert Enum.map(results, & &1["source_id"]) == ["fctxn_123", "fctxn_456", "fctxn_789"]
    end
  end

  describe "to_bank_account/2" do
    test "reports missing balance currency without assuming a default" do
      for balance <- [nil, %{}, %{"current" => %{}}] do
        assert {:error, :currency_unavailable} =
                 TransactionTransformer.account_currency(%{"balance" => balance})
      end

      assert {:error, :multiple_account_currencies} =
               TransactionTransformer.account_currency(%{
                 "balance" => %{"current" => %{"usd" => 1, "eur" => 2}}
               })
    end

    defp base_fc_account do
      @account_fixture
      |> File.read!()
      |> Jason.decode!()
    end

    test "transforms basic FC account" do
      result =
        TransactionTransformer.to_bank_account(base_fc_account(),
          tenant_id: "tenant_uuid"
        )

      assert result["source_id"] == "fca_123"
      assert result["source_system"] == "stripe_financial_connections"
      assert result["tenant_id"] == "tenant_uuid"
      assert result["name"] == "Business Checking"
      assert result["mask"] == "4567"
      assert result["institution_name"] == "Example Bank"
      assert result["account_type"] == "checking"
      assert result["status"] == "active"
    end

    test "maps subcategories to account types" do
      for {subcategory, expected_type} <- [
            {"checking", "checking"},
            {"savings", "savings"},
            {"credit_card", "credit_card"},
            {"mortgage", "loan"}
          ] do
        acct = %{base_fc_account() | "subcategory" => subcategory}
        result = TransactionTransformer.to_bank_account(acct, tenant_id: "t")

        assert result["account_type"] == expected_type,
               "#{subcategory} should map to #{expected_type}"
      end
    end

    test "extracts nested institution" do
      acct =
        base_fc_account()
        |> Map.delete("institution_name")
        |> Map.delete("institution_id")
        |> Map.put("institution", %{"name" => "Example Bank", "id" => "example_bank_id"})

      result = TransactionTransformer.to_bank_account(acct, tenant_id: "t")
      assert result["institution_name"] == "Example Bank"
    end

    test "derives account currency from the balance.current map key" do
      result = TransactionTransformer.to_bank_account(base_fc_account(), tenant_id: "t")
      assert result["currency"] == "USD"
    end

    test "maps account statuses" do
      for {status, expected} <- [
            {"active", "active"},
            {"inactive", "inactive"},
            {"disconnected", "inactive"}
          ] do
        acct = %{base_fc_account() | "status" => status}
        result = TransactionTransformer.to_bank_account(acct, tenant_id: "t")
        assert result["status"] == expected, "#{status} should map to #{expected}"
      end
    end

    test "normalizes balance from cents" do
      result = TransactionTransformer.to_bank_account(base_fc_account(), tenant_id: "t")
      assert Decimal.equal?(result["current_balance"], Decimal.new("1000.00"))
      assert Decimal.equal?(result["available_balance"], Decimal.new("950.00"))
    end

    test "normalizes zero-decimal balances using the derived currency" do
      acct =
        base_fc_account()
        |> put_in(["balance", "current"], %{"jpy" => 100_000})
        |> put_in(["balance", "available"], %{"jpy" => 95_000})

      result = TransactionTransformer.to_bank_account(acct, tenant_id: "t")

      assert result["currency"] == "JPY"
      assert Decimal.equal?(result["current_balance"], Decimal.new("100000"))
      assert Decimal.equal?(result["available_balance"], Decimal.new("95000"))
    end
  end
end

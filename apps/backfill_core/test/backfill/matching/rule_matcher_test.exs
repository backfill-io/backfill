# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Matching.RuleMatcherTest do
  use Backfill.DataCase, async: true

  alias Ash
  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Matching.RuleMatcher
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.TenantsFixtures

  describe "find_matching_rule/2" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      bank_account =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "acc_#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "Test Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account}
    end

    test "finds matching rule by merchant pattern", %{tenant: tenant, bank_account: bank_account} do
      rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Starbucks",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "STARBUCKS",
            category: "meals_entertainment",
            enabled: true
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "STARBUCKS STORE #123")

      assert {:ok, matched_rule} = RuleMatcher.find_matching_rule(txn, tenant)
      assert matched_rule.id == rule.id
    end

    test "merchant pattern is case insensitive", %{tenant: tenant, bank_account: bank_account} do
      rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Coffee Shop",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "starbucks",
            category: "meals_entertainment",
            enabled: true
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "STARBUCKS Coffee")

      assert {:ok, matched_rule} = RuleMatcher.find_matching_rule(txn, tenant)
      assert matched_rule.id == rule.id
    end

    test "finds matching rule by description pattern", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Wire Transfer",
            tenant_id: tenant.id,
            rule_type: "merchant",
            description_pattern: "WIRE TRANSFER",
            transaction_type: "transfer_in",
            enabled: true
          },
          tenant: tenant.id
        )

      txn =
        create_bank_transaction!(tenant, bank_account,
          description: "INCOMING WIRE TRANSFER FROM CLIENT"
        )

      assert {:ok, matched_rule} = RuleMatcher.find_matching_rule(txn, tenant)
      assert matched_rule.id == rule.id
    end

    test "respects amount range filters", %{tenant: tenant, bank_account: bank_account} do
      _small_rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Small Coffee",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "STARBUCKS",
            min_amount: Decimal.new("1"),
            max_amount: Decimal.new("20"),
            category: "small_purchase",
            enabled: true,
            priority: 1
          },
          tenant: tenant.id
        )

      large_rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Large Coffee Order",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "STARBUCKS",
            min_amount: Decimal.new("50"),
            category: "catering",
            enabled: true,
            priority: 0
          },
          tenant: tenant.id
        )

      # Test small amount - should match small_rule
      small_txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: "STARBUCKS",
          amount: Decimal.new("5.50")
        )

      {:ok, matched} = RuleMatcher.find_matching_rule(small_txn, tenant)
      assert matched.category == "small_purchase"

      # Test large amount - should match large_rule
      large_txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: "STARBUCKS",
          amount: Decimal.new("75.00")
        )

      {:ok, matched} = RuleMatcher.find_matching_rule(large_txn, tenant)
      assert matched.id == large_rule.id
    end

    test "respects bank_account_id filter", %{tenant: tenant, bank_account: bank_account} do
      other_account =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "acc_#{System.unique_integer([:positive])}",
            institution_name: "Other Bank",
            name: "Other Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      # Rule specific to other_account
      _other_rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Other Account Rule",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "TEST",
            bank_account_id: other_account.id,
            category: "other",
            enabled: true
          },
          tenant: tenant.id
        )

      # Global rule (no bank_account_id)
      global_rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Global Rule",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "TEST",
            category: "global",
            enabled: true
          },
          tenant: tenant.id
        )

      # Transaction on main bank_account should match global rule
      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "TEST MERCHANT")

      {:ok, matched} = RuleMatcher.find_matching_rule(txn, tenant)
      assert matched.id == global_rule.id
    end

    test "returns nil when no rules match", %{tenant: tenant, bank_account: bank_account} do
      _rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Starbucks",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "STARBUCKS",
            enabled: true
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "MCDONALDS")

      assert {:ok, nil} = RuleMatcher.find_matching_rule(txn, tenant)
    end

    test "ignores disabled rules", %{tenant: tenant, bank_account: bank_account} do
      _rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Disabled Rule",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "STARBUCKS",
            enabled: false
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "STARBUCKS")

      assert {:ok, nil} = RuleMatcher.find_matching_rule(txn, tenant)
    end

    test "returns first matching rule by priority", %{tenant: tenant, bank_account: bank_account} do
      _low_priority =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Low Priority",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "COFFEE",
            priority: 0,
            category: "low",
            enabled: true
          },
          tenant: tenant.id
        )

      high_priority =
        Banking.create_bank_transaction_rule!(
          %{
            name: "High Priority",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "COFFEE",
            priority: 10,
            category: "high",
            enabled: true
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "COFFEE SHOP")

      {:ok, matched} = RuleMatcher.find_matching_rule(txn, tenant)
      assert matched.id == high_priority.id
    end
  end

  describe "apply_rule/3" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      bank_account =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "acc_#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "Test Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account}
    end

    test "applies category from rule", %{tenant: tenant, bank_account: bank_account} do
      rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Test Rule",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "TEST",
            category: "office_supplies",
            enabled: true
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "TEST")

      {:ok, updated} = RuleMatcher.apply_rule(txn, rule, tenant)
      assert updated.category == "office_supplies"
    end

    test "applies transaction_type from rule", %{tenant: tenant, bank_account: bank_account} do
      rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Test Rule",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "TEST",
            transaction_type: "expense",
            enabled: true
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "TEST")

      {:ok, updated} = RuleMatcher.apply_rule(txn, rule, tenant)
      assert updated.transaction_type == "expense"
    end

    test "checks rule read and transaction write permissions before counting a match", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      rule =
        Banking.create_bank_transaction_rule!(
          %{
            name: "Test Rule",
            tenant_id: tenant.id,
            rule_type: "merchant",
            merchant_pattern: "TEST",
            category: "test",
            enabled: true
          },
          tenant: tenant.id
        )

      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "TEST")

      assert rule.match_count == 0

      writer = Actor.for_api_client(tenant, scopes: ["finance:write"])

      assert {:error, %Ash.Error.Forbidden{}} =
               RuleMatcher.find_matching_rule(txn, tenant, actor: writer)

      reader = Actor.for_api_client(tenant, scopes: ["finance:read"])

      assert {:error, %Ash.Error.Forbidden{}} =
               RuleMatcher.apply_rule(txn, rule, tenant, actor: reader)

      refute Banking.get_bank_transaction!(txn.id, tenant: tenant.id).category
      assert Banking.get_bank_transaction_rule!(rule.id, tenant: tenant.id).match_count == 0

      {:ok, _updated} = RuleMatcher.apply_rule(txn, rule, tenant)

      # Reload rule to check match count
      updated_rule = Banking.get_bank_transaction_rule!(rule.id, tenant: tenant.id)
      assert updated_rule.match_count == 1
      assert updated_rule.last_matched_at != nil
    end
  end

  describe "create_rule_from_transaction/4" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      bank_account =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "acc_#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "Test Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account}
    end

    test "creates rule from categorized transaction", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: "STARBUCKS STORE #123",
          description: "SQ *STARBUCKS 123 SEATTLE WA",
          category: "meals",
          transaction_type: "expense"
        )

      {:ok, rule} = RuleMatcher.create_rule_from_transaction(txn, "Starbucks Rule", tenant)

      assert rule.name == "Starbucks Rule"
      assert rule.merchant_pattern == nil
      assert rule.description_pattern == "SQ *STARBUCKS 123 SEATTLE WA"
      assert rule.category == "meals"
      assert rule.transaction_type == "expense"
      assert rule.enabled == true
    end

    test "returns rule_exists when a rule with the same name already exists", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: "STARBUCKS STORE #123",
          category: "meals",
          transaction_type: "expense"
        )

      assert {:ok, _rule} =
               RuleMatcher.create_rule_from_transaction(txn, "Starbucks Rule", tenant)

      writer = Actor.for_api_client(tenant, scopes: ["finance:write"])

      assert {:error, :rule_exists} =
               RuleMatcher.create_rule_from_transaction(txn, "Starbucks Rule", tenant,
                 actor: writer
               )

      reader = Actor.for_api_client(tenant, scopes: ["finance:read"])

      for name <- ["Starbucks Rule", "Unused name"] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 RuleMatcher.create_rule_from_transaction(txn, name, tenant, actor: reader)
      end

      assert {:error, %Ash.Error.Invalid{}} =
               RuleMatcher.create_rule_from_transaction(txn, nil, tenant, actor: writer)
    end

    test "falls back to merchant pattern when no description is available", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: "AMAZON MARKETPLACE",
          description: nil,
          category: "supplies"
        )

      {:ok, rule} = RuleMatcher.create_rule_from_transaction(txn, "Amazon Rule", tenant)

      assert rule.merchant_pattern == "AMAZON MARKETPLACE"
      assert rule.description_pattern == nil
    end

    test "creates distinct description rules for the same merchant", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      hosting_txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: "GOOGLE",
          description: "GOOGLE CLOUD PLATFORM",
          category: "hosting"
        )

      subscription_txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: "GOOGLE",
          description: "GOOGLE WORKSPACE SUBSCRIPTION",
          category: "software_subscriptions"
        )

      assert {:ok, hosting_rule} =
               RuleMatcher.create_rule_from_transaction(
                 hosting_txn,
                 "Rule for GOOGLE CLOUD PLATFORM",
                 tenant
               )

      assert {:ok, subscription_rule} =
               RuleMatcher.create_rule_from_transaction(
                 subscription_txn,
                 "Rule for GOOGLE WORKSPACE SUBSCRIPTION",
                 tenant
               )

      assert hosting_rule.description_pattern == "GOOGLE CLOUD PLATFORM"
      assert subscription_rule.description_pattern == "GOOGLE WORKSPACE SUBSCRIPTION"
      assert hosting_rule.merchant_pattern == nil
      assert subscription_rule.merchant_pattern == nil

      assert {:ok, matched_rule} = RuleMatcher.find_matching_rule(subscription_txn, tenant)
      assert matched_rule.id == subscription_rule.id
    end

    test "returns error when no description or merchant pattern is available", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      txn =
        create_bank_transaction!(tenant, bank_account,
          merchant_name: nil,
          description: nil
        )

      assert {:error, :no_match_pattern} =
               RuleMatcher.create_rule_from_transaction(txn, "Bad Rule", tenant)
    end

    test "respects priority option", %{tenant: tenant, bank_account: bank_account} do
      txn = create_bank_transaction!(tenant, bank_account, merchant_name: "TEST")

      {:ok, rule} =
        RuleMatcher.create_rule_from_transaction(txn, "Priority Rule", tenant, priority: 10)

      assert rule.priority == 10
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
      merchant_name: Keyword.get(opts, :merchant_name),
      transaction_type: Keyword.get(opts, :transaction_type, "other"),
      category: Keyword.get(opts, :category)
    }

    Ash.create!(BankTransaction, attrs, tenant: tenant.id)
  end
end

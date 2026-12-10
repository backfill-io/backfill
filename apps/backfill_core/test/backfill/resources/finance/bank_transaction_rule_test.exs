# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankTransactionRuleTest do
  use Backfill.DataCase, async: true

  alias Ash
  alias Backfill.Domains.Banking
  alias Backfill.Resources.Finance.BankTransactionRule
  alias Backfill.TenantsFixtures

  require Ash.Query

  describe "create/2" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()
      %{tenant: tenant}
    end

    test "creates rule with merchant pattern", %{tenant: tenant} do
      assert {:ok, rule} =
               Banking.create_bank_transaction_rule(
                 %{
                   tenant_id: tenant.id,
                   name: "Starbucks",
                   rule_type: "merchant",
                   merchant_pattern: "STARBUCKS",
                   category: "meals_entertainment",
                   transaction_type: "expense",
                   enabled: true
                 },
                 tenant: tenant.id
               )

      assert rule.id != nil
      assert rule.name == "Starbucks"
      assert rule.merchant_pattern == "STARBUCKS"
      assert rule.category == "meals_entertainment"
      assert rule.enabled == true
      assert rule.match_count == 0
    end

    test "creates rule with description pattern", %{tenant: tenant} do
      assert {:ok, rule} =
               Banking.create_bank_transaction_rule(
                 %{
                   tenant_id: tenant.id,
                   name: "Wire Transfers",
                   rule_type: "merchant",
                   description_pattern: "WIRE TRANSFER",
                   transaction_type: "transfer_in",
                   enabled: true
                 },
                 tenant: tenant.id
               )

      assert rule.description_pattern == "WIRE TRANSFER"
      assert rule.transaction_type == "transfer_in"
    end

    test "creates rule with amount range", %{tenant: tenant} do
      assert {:ok, rule} =
               Banking.create_bank_transaction_rule(
                 %{
                   tenant_id: tenant.id,
                   name: "Small Coffee",
                   rule_type: "merchant",
                   merchant_pattern: "COFFEE",
                   min_amount: Decimal.new("1.00"),
                   max_amount: Decimal.new("20.00"),
                   category: "small_purchase",
                   enabled: true
                 },
                 tenant: tenant.id
               )

      assert Decimal.equal?(rule.min_amount, Decimal.new("1.00"))
      assert Decimal.equal?(rule.max_amount, Decimal.new("20.00"))
    end

    test "enforces unique name per tenant", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        name: "Unique Rule",
        rule_type: "merchant",
        merchant_pattern: "TEST",
        enabled: true
      }

      assert {:ok, _rule1} = Banking.create_bank_transaction_rule(attrs, tenant: tenant.id)

      # Second rule with same name should fail
      assert {:error, %Ash.Error.Invalid{} = error} =
               Banking.create_bank_transaction_rule(attrs, tenant: tenant.id)

      assert Exception.message(error) =~ "has already been taken"
    end

    test "allows same name across different tenants", %{tenant: tenant} do
      other_tenant = TenantsFixtures.tenant_fixture()

      attrs = %{
        name: "Cross-tenant Rule",
        rule_type: "merchant",
        merchant_pattern: "TEST",
        enabled: true
      }

      assert {:ok, _rule1} =
               Banking.create_bank_transaction_rule(
                 Map.put(attrs, :tenant_id, tenant.id),
                 tenant: tenant.id
               )

      assert {:ok, _rule2} =
               Banking.create_bank_transaction_rule(
                 Map.put(attrs, :tenant_id, other_tenant.id),
                 tenant: other_tenant.id
               )
    end

    test "sets default values", %{tenant: tenant} do
      assert {:ok, rule} =
               Banking.create_bank_transaction_rule(
                 %{
                   tenant_id: tenant.id,
                   name: "Default Test",
                   merchant_pattern: "TEST"
                 },
                 tenant: tenant.id
               )

      assert rule.rule_type == "merchant"
      assert rule.priority == 0
      assert rule.enabled == true
      assert rule.match_count == 0
    end
  end

  describe "update/2" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      {:ok, rule} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Update Test",
            rule_type: "merchant",
            merchant_pattern: "ORIGINAL",
            enabled: true
          },
          tenant: tenant.id
        )

      %{tenant: tenant, rule: rule}
    end

    test "updates rule fields", %{tenant: tenant, rule: rule} do
      assert {:ok, updated} =
               Ash.update(
                 rule,
                 %{
                   merchant_pattern: "UPDATED",
                   category: "office_supplies",
                   priority: 10
                 },
                 tenant: tenant.id
               )

      assert updated.merchant_pattern == "UPDATED"
      assert updated.category == "office_supplies"
      assert updated.priority == 10
    end

    test "can disable rule", %{tenant: tenant, rule: rule} do
      assert rule.enabled == true

      assert {:ok, disabled} =
               Ash.update(rule, %{enabled: false}, tenant: tenant.id)

      assert disabled.enabled == false
    end

    test "counts both matches when callers use the same stale rule", %{tenant: tenant, rule: rule} do
      assert {:ok, first} = Banking.record_bank_transaction_rule_match(rule, tenant: tenant.id)
      assert first.match_count == 1
      assert %DateTime{} = first.last_matched_at

      assert {:ok, second} = Banking.record_bank_transaction_rule_match(rule, tenant: tenant.id)
      assert second.match_count == 2

      stored = Banking.get_bank_transaction_rule!(rule.id, tenant: tenant.id)
      assert stored.match_count == 2
      assert stored.last_matched_at == second.last_matched_at
    end

    test "counts a match from null and refreshes a previous match timestamp", %{
      tenant: tenant,
      rule: rule
    } do
      previous_match = ~U[2020-01-01 00:00:00.000000Z]

      legacy_rule =
        Repo.with_tenant(tenant.id, fn ->
          rule
          |> Ecto.Changeset.change(match_count: nil, last_matched_at: previous_match)
          |> Repo.update!()
        end)

      assert {:ok, matched} =
               Banking.record_bank_transaction_rule_match(legacy_rule, tenant: tenant.id)

      assert matched.match_count == 1
      assert DateTime.compare(matched.last_matched_at, previous_match) == :gt
    end

    test "an out-of-order match increments the count and preserves the later stored timestamp", %{
      tenant: tenant,
      rule: rule
    } do
      later_match = DateTime.add(DateTime.utc_now(), 1, :hour)

      Repo.with_tenant(tenant.id, fn ->
        rule
        |> Ecto.Changeset.change(match_count: 1, last_matched_at: later_match)
        |> Repo.update!()
      end)

      assert {:ok, matched} = Banking.record_bank_transaction_rule_match(rule, tenant: tenant.id)
      assert matched.match_count == 2
      assert matched.last_matched_at == later_match

      stored = Banking.get_bank_transaction_rule!(rule.id, tenant: tenant.id)
      assert stored.match_count == 2
      assert stored.last_matched_at == later_match
    end
  end

  describe "read queries" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      # Create rules with different priorities
      {:ok, low_priority} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Low Priority",
            merchant_pattern: "TEST",
            priority: 0,
            enabled: true
          },
          tenant: tenant.id
        )

      {:ok, high_priority} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "High Priority",
            merchant_pattern: "TEST",
            priority: 100,
            enabled: true
          },
          tenant: tenant.id
        )

      {:ok, disabled} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Disabled Rule",
            merchant_pattern: "DISABLED",
            enabled: false
          },
          tenant: tenant.id
        )

      %{
        tenant: tenant,
        low_priority: low_priority,
        high_priority: high_priority,
        disabled: disabled
      }
    end

    test "filters enabled rules only", %{tenant: tenant, low_priority: low, high_priority: high} do
      enabled_rules =
        BankTransactionRule
        |> Ash.Query.filter(enabled == true)
        |> Ash.read!(tenant: tenant.id)

      ids = Enum.map(enabled_rules, & &1.id)
      assert low.id in ids
      assert high.id in ids
      assert length(enabled_rules) == 2
    end

    test "sorts by priority descending", %{
      tenant: tenant,
      low_priority: low,
      high_priority: high
    } do
      sorted =
        BankTransactionRule
        |> Ash.Query.filter(enabled == true)
        |> Ash.Query.sort(priority: :desc)
        |> Ash.read!(tenant: tenant.id)

      assert hd(sorted).id == high.id
      assert List.last(sorted).id == low.id
    end

    test "tenant isolation", %{low_priority: _low} do
      other_tenant = TenantsFixtures.tenant_fixture()

      # Should not see rules from other tenant
      rules = Ash.read!(BankTransactionRule, tenant: other_tenant.id)
      assert rules == []
    end
  end

  describe "valid_rule_types/0" do
    test "returns expected rule types" do
      types = BankTransactionRule.valid_rule_types()

      assert "merchant" in types
      assert "transfer" in types
      assert "payment" in types
    end
  end
end

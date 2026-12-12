# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.BankAccountServiceTest do
  use Backfill.DataCase, async: true

  alias Backfill.Domains.Ledger
  alias Backfill.Finance.BankAccountService
  alias Backfill.TenantsFixtures

  describe "create_with_gl_account/3" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()
      %{tenant: tenant}
    end

    test "an explicit caller must be allowed to link in this tenant before creating its GL", %{
      tenant: tenant
    } do
      other = TenantsFixtures.tenant_fixture()

      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_denied",
        "name" => "Denied checking",
        "account_type" => "checking",
        "currency" => "USD"
      }

      for actor <- [
            nil,
            Backfill.Actor.for_api_client(tenant, scopes: ["banking:read"]),
            Backfill.Actor.for_api_client(other, scopes: ["banking:write"])
          ] do
        assert {:error, :forbidden} =
                 BankAccountService.create_with_gl_account(canonical, tenant.id, actor: actor)
      end

      refute Enum.any?(
               Ledger.list_canonical_accounts!(tenant: tenant.id, authorize?: false),
               &(&1.source_system == "bank_feed")
             )
    end

    test "creates bank account with auto-linked GL account for checking", %{tenant: tenant} do
      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_checking_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Bank",
        "name" => "Business Checking",
        "mask" => "1234",
        "account_type" => "checking",
        "currency" => "USD"
      }

      assert {:ok, %{bank_account: bank_account, gl_account: gl_account}} =
               BankAccountService.create_with_gl_account(canonical, tenant.id)

      # Bank account created
      assert bank_account.institution_name == "Example Bank"
      assert bank_account.name == "Business Checking"
      assert bank_account.account_type == "checking"
      assert bank_account.gl_account_id == gl_account.id

      # GL account created as asset/bank
      assert gl_account.name == "Example Bank - Business Checking"
      assert gl_account.type == "asset"
      assert gl_account.sub_type == "bank"
      assert gl_account.source_system == "bank_feed"
      assert gl_account.active == true

      # Auto-generated code in 1000 range (assets)
      {code, ""} = Integer.parse(gl_account.code)
      assert code >= 1000 and code < 2000
    end

    test "creates bank account with auto-linked GL account for credit card", %{tenant: tenant} do
      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_cc_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Card Issuer",
        "name" => "Business Rewards",
        "mask" => "5678",
        "account_type" => "credit_card",
        "currency" => "USD"
      }

      assert {:ok, %{bank_account: bank_account, gl_account: gl_account}} =
               BankAccountService.create_with_gl_account(canonical, tenant.id)

      # Bank account linked
      assert bank_account.gl_account_id == gl_account.id

      # GL account created as liability/credit_card
      assert gl_account.name == "Example Card Issuer - Business Rewards"
      assert gl_account.type == "liability"
      assert gl_account.sub_type == "credit_card"

      # Auto-generated code in 2000 range (liabilities)
      {code, ""} = Integer.parse(gl_account.code)
      assert code >= 2000 and code < 3000
    end

    test "creates bank account with auto-linked GL account for savings", %{tenant: tenant} do
      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_savings_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Bank",
        "name" => "High Yield Savings",
        "mask" => "9999",
        "account_type" => "savings",
        "currency" => "USD"
      }

      assert {:ok, %{gl_account: gl_account}} =
               BankAccountService.create_with_gl_account(canonical, tenant.id)

      assert gl_account.type == "asset"
      assert gl_account.sub_type == "bank"
    end

    test "creates bank account with auto-linked GL account for line of credit", %{tenant: tenant} do
      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_loc_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Bank",
        "name" => "Business Line of Credit",
        "mask" => "4444",
        "account_type" => "line_of_credit",
        "currency" => "USD"
      }

      assert {:ok, %{gl_account: gl_account}} =
               BankAccountService.create_with_gl_account(canonical, tenant.id)

      assert gl_account.type == "liability"
      assert gl_account.sub_type == "other_current_liability"
    end

    test "creates bank account with auto-linked GL account for loan", %{tenant: tenant} do
      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_loan_#{System.unique_integer([:positive])}",
        "institution_name" => "Sample Bank",
        "name" => "Equipment Loan",
        "mask" => "3333",
        "account_type" => "loan",
        "currency" => "USD"
      }

      assert {:ok, %{gl_account: gl_account}} =
               BankAccountService.create_with_gl_account(canonical, tenant.id)

      assert gl_account.type == "liability"
      assert gl_account.sub_type == "long_term"
    end

    test "reuses existing GL account with same name and type", %{tenant: tenant} do
      # Create first bank account
      canonical1 = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_first_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Bank",
        "name" => "Business Checking",
        "mask" => "1111",
        "account_type" => "checking",
        "currency" => "USD"
      }

      {:ok, %{gl_account: gl_account1}} =
        BankAccountService.create_with_gl_account(canonical1, tenant.id)

      # Create second bank account with same GL name
      canonical2 = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_second_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Bank",
        "name" => "Business Checking",
        "mask" => "2222",
        "account_type" => "checking",
        "currency" => "USD"
      }

      {:ok, %{gl_account: gl_account2}} =
        BankAccountService.create_with_gl_account(canonical2, tenant.id)

      # Should reuse the same GL account
      assert gl_account1.id == gl_account2.id
    end

    test "creates separate GL accounts for different institutions", %{tenant: tenant} do
      canonical1 = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_example_bank_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Bank",
        "name" => "Checking",
        "mask" => "1111",
        "account_type" => "checking",
        "currency" => "USD"
      }

      canonical2 = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_sample_bank_#{System.unique_integer([:positive])}",
        "institution_name" => "Sample Bank",
        "name" => "Checking",
        "mask" => "2222",
        "account_type" => "checking",
        "currency" => "USD"
      }

      {:ok, %{gl_account: gl_account1}} =
        BankAccountService.create_with_gl_account(canonical1, tenant.id)

      {:ok, %{gl_account: gl_account2}} =
        BankAccountService.create_with_gl_account(canonical2, tenant.id)

      # Different GL accounts for different institutions
      assert gl_account1.id != gl_account2.id
      assert gl_account1.name == "Example Bank - Checking"
      assert gl_account2.name == "Sample Bank - Checking"
    end

    test "handles reconnection of same bank account (upsert)", %{tenant: tenant} do
      source_id = "fca_upsert_#{System.unique_integer([:positive])}"
      connection_id = Ash.UUID.generate()

      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => source_id,
        "connection_id" => connection_id,
        "institution_name" => "Example Bank",
        "name" => "Business Checking",
        "mask" => "1234",
        "account_type" => "checking",
        "currency" => "USD",
        "current_balance" => Decimal.new("1000.00")
      }

      {:ok, %{bank_account: bank_account1, gl_account: gl_account1}} =
        BankAccountService.create_with_gl_account(canonical, tenant.id)

      # Reconnect with updated balance
      canonical_updated = Map.put(canonical, "current_balance", Decimal.new("2000.00"))

      {:ok, %{bank_account: bank_account2, gl_account: gl_account2}} =
        BankAccountService.create_with_gl_account(canonical_updated, tenant.id)

      # Same bank account (upserted)
      assert bank_account1.id == bank_account2.id
      # Same GL account
      assert gl_account1.id == gl_account2.id
    end
  end

  describe "gl_account_mapping/1" do
    test "maps checking to asset/bank" do
      assert BankAccountService.gl_account_mapping("checking") == {"asset", "bank"}
    end

    test "maps savings to asset/bank" do
      assert BankAccountService.gl_account_mapping("savings") == {"asset", "bank"}
    end

    test "maps money_market to asset/bank" do
      assert BankAccountService.gl_account_mapping("money_market") == {"asset", "bank"}
    end

    test "maps credit_card to liability/credit_card" do
      assert BankAccountService.gl_account_mapping("credit_card") == {"liability", "credit_card"}
    end

    test "maps line_of_credit to liability/other_current_liability" do
      assert BankAccountService.gl_account_mapping("line_of_credit") ==
               {"liability", "other_current_liability"}
    end

    test "maps loan to liability/long_term" do
      assert BankAccountService.gl_account_mapping("loan") == {"liability", "long_term"}
    end

    test "maps unknown type to asset/bank (default)" do
      assert BankAccountService.gl_account_mapping("other") == {"asset", "bank"}
      assert BankAccountService.gl_account_mapping("unknown") == {"asset", "bank"}
    end
  end

  describe "compose_gl_account_name/4" do
    test "composes name with institution and account name" do
      assert BankAccountService.compose_gl_account_name(
               "Example Bank",
               "Business Checking",
               "checking",
               "1234"
             ) == "Example Bank - Business Checking"
    end

    test "uses type name when account name equals mask" do
      assert BankAccountService.compose_gl_account_name(
               "Example Bank",
               "1234",
               "checking",
               "1234"
             ) ==
               "Example Bank - Checking"
    end

    test "uses type name when no account name" do
      assert BankAccountService.compose_gl_account_name("Example Bank", nil, "checking", "1234") ==
               "Example Bank - Checking"
    end

    test "falls back to type + mask when no institution" do
      assert BankAccountService.compose_gl_account_name(nil, nil, "credit_card", "5678") ==
               "Credit Card - 5678"
    end

    test "falls back to just type when nothing else available" do
      assert BankAccountService.compose_gl_account_name(nil, nil, "checking", nil) == "Checking"
    end

    test "handles empty strings as nil" do
      assert BankAccountService.compose_gl_account_name("", "", "savings", "9999") ==
               "Savings - 9999"
    end

    test "humanizes account types correctly" do
      assert BankAccountService.compose_gl_account_name(nil, nil, "money_market", "1111") ==
               "Money Market - 1111"

      assert BankAccountService.compose_gl_account_name(nil, nil, "line_of_credit", "2222") ==
               "Line of Credit - 2222"
    end
  end

  describe "find_or_create_gl_account/5" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()
      %{tenant: tenant}
    end

    test "creates GL account when none exists", %{tenant: tenant} do
      name = "New Test Account #{System.unique_integer([:positive])}"

      {:ok, account} =
        BankAccountService.find_or_create_gl_account(name, "asset", "bank", tenant.id)

      assert account.name == name
      assert account.type == "asset"
      assert account.sub_type == "bank"
      assert account.source_system == "bank_feed"
    end

    test "finds existing GL account with same name and type", %{tenant: tenant} do
      name = "Existing Account #{System.unique_integer([:positive])}"

      # Create an existing account
      {:ok, existing} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "existing_#{System.unique_integer([:positive])}",
            name: name,
            type: "asset",
            sub_type: "bank",
            active: true
          },
          tenant: tenant.id
        )

      # Should find the existing one
      {:ok, found} =
        BankAccountService.find_or_create_gl_account(name, "asset", "bank", tenant.id)

      assert found.id == existing.id
    end

    test "does not match inactive GL accounts", %{tenant: tenant} do
      name = "Inactive Account #{System.unique_integer([:positive])}"

      # Create an inactive account
      {:ok, _inactive} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "inactive_#{System.unique_integer([:positive])}",
            name: name,
            type: "asset",
            sub_type: "bank",
            active: false
          },
          tenant: tenant.id
        )

      # Should create a new one since the existing is inactive
      {:ok, new_account} =
        BankAccountService.find_or_create_gl_account(name, "asset", "bank", tenant.id)

      assert new_account.active == true
      assert new_account.source_system == "bank_feed"
    end

    test "does not match GL accounts with different type", %{tenant: tenant} do
      name = "Same Name Account #{System.unique_integer([:positive])}"

      # Create a liability account with the same name
      {:ok, liability} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "liability_#{System.unique_integer([:positive])}",
            name: name,
            type: "liability",
            active: true
          },
          tenant: tenant.id
        )

      # Should create a new asset account (different type)
      {:ok, asset} =
        BankAccountService.find_or_create_gl_account(name, "asset", "bank", tenant.id)

      assert asset.id != liability.id
      assert asset.type == "asset"
    end
  end

  describe "tenant isolation" do
    test "GL accounts are isolated by tenant" do
      tenant1 = TenantsFixtures.tenant_fixture()
      tenant2 = TenantsFixtures.tenant_fixture()

      canonical = %{
        "source_system" => "stripe_financial_connections",
        "source_id" => "fca_isolation_#{System.unique_integer([:positive])}",
        "institution_name" => "Example Bank",
        "name" => "Business Checking",
        "mask" => "1234",
        "account_type" => "checking",
        "currency" => "USD"
      }

      {:ok, %{gl_account: gl_account1}} =
        BankAccountService.create_with_gl_account(canonical, tenant1.id)

      # Same canonical for different tenant should create new GL account
      canonical2 =
        Map.put(canonical, "source_id", "fca_isolation_#{System.unique_integer([:positive])}")

      {:ok, %{gl_account: gl_account2}} =
        BankAccountService.create_with_gl_account(canonical2, tenant2.id)

      assert gl_account1.id != gl_account2.id
      assert gl_account1.tenant_id == tenant1.id
      assert gl_account2.tenant_id == tenant2.id
    end
  end
end

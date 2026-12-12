# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankAccountTest do
  use Backfill.DataCase, async: true

  alias Ash
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.TenantsFixtures

  require Ash.Query

  describe "create/2" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()
      %{tenant: tenant}
    end

    test "creates bank account with required fields", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "stripe_fc",
        source_id: "fca_#{System.unique_integer([:positive])}",
        institution_name: "Example Bank",
        name: "Business Checking",
        account_type: "checking",
        currency: "USD"
      }

      assert {:ok, account} = Ash.create(BankAccount, attrs, tenant: tenant.id)

      assert account.id != nil
      assert account.institution_name == "Example Bank"
      assert account.name == "Business Checking"
      assert account.account_type == "checking"
    end

    test "creates credit card account", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "stripe_fc",
        source_id: "fca_cc_#{System.unique_integer([:positive])}",
        institution_name: "Example Card Issuer",
        name: "Business Rewards",
        account_type: "credit_card",
        currency: "USD"
      }

      assert {:ok, account} = Ash.create(BankAccount, attrs, tenant: tenant.id)

      assert account.account_type == "credit_card"
    end

    test "creates savings account", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "csv",
        source_id: "savings_#{System.unique_integer([:positive])}",
        institution_name: "Example Credit Union",
        name: "Business Savings",
        account_type: "savings",
        currency: "USD"
      }

      assert {:ok, account} = Ash.create(BankAccount, attrs, tenant: tenant.id)

      assert account.account_type == "savings"
    end

    test "enforces source_identity constraint", %{tenant: tenant} do
      source_id = "unique_acc_#{System.unique_integer([:positive])}"

      attrs = %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: source_id,
        institution_name: "Test Bank",
        name: "Test Account",
        account_type: "checking",
        currency: "USD"
      }

      assert {:ok, _acc1} = Ash.create(BankAccount, attrs, tenant: tenant.id)

      # Second create with same source_system + source_id should fail
      assert {:error, _} = Ash.create(BankAccount, attrs, tenant: tenant.id)
    end

    test "allows optional mask and balances", %{tenant: tenant} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "stripe_fc",
        source_id: "fca_balance_#{System.unique_integer([:positive])}",
        institution_name: "Example Bank",
        name: "Checking",
        account_type: "checking",
        currency: "USD",
        mask: "1234",
        current_balance: Decimal.new("5000.00"),
        available_balance: Decimal.new("4500.00"),
        balance_as_of: DateTime.utc_now()
      }

      assert {:ok, account} = Ash.create(BankAccount, attrs, tenant: tenant.id)

      assert account.mask == "1234"
      assert Decimal.equal?(account.current_balance, Decimal.new("5000.00"))
      assert Decimal.equal?(account.available_balance, Decimal.new("4500.00"))
    end
  end

  describe "GL account linkage" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      {:ok, gl_account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "quickbooks",
            source_id: "gl_1000",
            name: "Cash - Operating",
            code: "1000",
            type: "asset"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, gl_account: gl_account}
    end

    test "links bank account to GL account", %{tenant: tenant, gl_account: gl_account} do
      attrs = %{
        tenant_id: tenant.id,
        source_system: "stripe_fc",
        source_id: "fca_gl_#{System.unique_integer([:positive])}",
        institution_name: "Example Bank",
        name: "Operating Account",
        account_type: "checking",
        currency: "USD",
        gl_account_id: gl_account.id
      }

      assert {:ok, bank_account} = Ash.create(BankAccount, attrs, tenant: tenant.id)

      assert bank_account.gl_account_id == gl_account.id
    end

    test "can update GL account linkage", %{tenant: tenant, gl_account: gl_account} do
      {:ok, bank_account} =
        Ash.create(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "update_gl_#{System.unique_integer([:positive])}",
            institution_name: "Test Bank",
            name: "Test",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      assert bank_account.gl_account_id == nil

      assert {:ok, linked} =
               Ash.update(bank_account, %{gl_account_id: gl_account.id}, tenant: tenant.id)

      assert linked.gl_account_id == gl_account.id
    end
  end

  describe "balance updates" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      {:ok, bank_account} =
        Ash.create(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "stripe_fc",
            source_id: "balance_#{System.unique_integer([:positive])}",
            institution_name: "Example Bank",
            name: "Checking",
            account_type: "checking",
            currency: "USD",
            current_balance: Decimal.new("1000.00")
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account}
    end

    test "updates balance snapshot", %{tenant: tenant, bank_account: bank_account} do
      new_balance = Decimal.new("1500.00")
      now = DateTime.utc_now()

      assert {:ok, updated} =
               Ash.update(
                 bank_account,
                 %{
                   current_balance: new_balance,
                   available_balance: new_balance,
                   balance_as_of: now
                 },
                 tenant: tenant.id
               )

      assert Decimal.equal?(updated.current_balance, new_balance)
      assert Decimal.equal?(updated.available_balance, new_balance)
      assert updated.balance_as_of != nil
    end

    test "tracks last import timestamp via Banking domain", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      # Use Banking.record_bank_import which wraps the record_import action
      assert {:ok, updated} =
               Banking.record_bank_import(
                 bank_account,
                 %{last_transaction_date: Date.utc_today()},
                 tenant: tenant.id
               )

      assert updated.last_import_at != nil
    end

    test "does not clear last transaction date when import has no transactions", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      existing_date = Date.add(Date.utc_today(), -7)

      {:ok, with_date} =
        Banking.record_bank_import(
          bank_account,
          %{last_transaction_date: existing_date},
          tenant: tenant.id
        )

      assert {:ok, updated} =
               Banking.record_bank_import(
                 with_date,
                 %{last_transaction_date: nil},
                 tenant: tenant.id
               )

      assert updated.last_import_at != nil
      assert updated.last_transaction_date == existing_date
    end

    test "records transaction refresh cursor only when provided", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      assert {:ok, with_cursor} =
               Banking.record_bank_import(
                 bank_account,
                 %{last_transaction_refresh_id: "fctxnref_current"},
                 tenant: tenant.id
               )

      assert with_cursor.last_transaction_refresh_id == "fctxnref_current"

      assert {:ok, updated} =
               Banking.record_bank_import(
                 with_cursor,
                 %{last_transaction_refresh_id: nil},
                 tenant: tenant.id
               )

      assert updated.last_transaction_refresh_id == "fctxnref_current"
    end
  end

  describe "read queries" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      checking =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "checking_#{System.unique_integer([:positive])}",
            institution_name: "Example Bank",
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
            institution_name: "Example Card Issuer",
            name: "Business Card",
            account_type: "credit_card",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, checking: checking, credit_card: credit_card}
    end

    test "filters by account_type", %{tenant: tenant, checking: checking} do
      checking_accounts =
        BankAccount
        |> Ash.Query.filter(account_type == "checking")
        |> Ash.read!(tenant: tenant.id)

      assert length(checking_accounts) == 1
      assert hd(checking_accounts).id == checking.id
    end

    test "filters by institution_name", %{tenant: tenant, credit_card: credit_card} do
      issuer_accounts =
        BankAccount
        |> Ash.Query.filter(institution_name == "Example Card Issuer")
        |> Ash.read!(tenant: tenant.id)

      assert length(issuer_accounts) == 1
      assert hd(issuer_accounts).id == credit_card.id
    end

    test "tenant isolation" do
      other_tenant = TenantsFixtures.tenant_fixture()

      # Should not see accounts from other tenant
      accounts = Ash.read!(BankAccount, tenant: other_tenant.id)
      assert accounts == []
    end
  end

  describe "ingest action" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()
      %{tenant: tenant}
    end

    test "ingests bank account from canonical map", %{tenant: tenant} do
      result =
        Banking.ingest_bank_account(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "plaid",
              "source_id" => "ingest-#{System.unique_integer([:positive])}",
              "institution_name" => "Sample Bank",
              "institution_id" => "ins_wf",
              "name" => "Business Checking",
              "mask" => "5678",
              "account_type" => "checking",
              "currency" => "USD",
              "current_balance" => Decimal.new("3000.00")
            }
          },
          tenant: tenant.id
        )

      assert {:ok, bank_account} = result
      assert bank_account.name == "Business Checking"
      assert bank_account.institution_name == "Sample Bank"
      assert bank_account.mask == "5678"
    end

    test "upserts on matching source identity", %{tenant: tenant} do
      source_id = "upsert-#{System.unique_integer([:positive])}"

      {:ok, original} =
        Banking.ingest_bank_account(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "plaid",
              "source_id" => source_id,
              "institution_name" => "Bank",
              "name" => "Original Name",
              "account_type" => "checking",
              "currency" => "USD"
            }
          },
          tenant: tenant.id
        )

      {:ok, upserted} =
        Banking.ingest_bank_account(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "plaid",
              "source_id" => source_id,
              "institution_name" => "Bank",
              "name" => "Updated Name",
              "account_type" => "checking",
              "currency" => "USD"
            }
          },
          tenant: tenant.id
        )

      assert upserted.id == original.id
      assert upserted.name == "Updated Name"
    end

    test "preserves user-linked GL account when provider upsert omits GL fields", %{
      tenant: tenant
    } do
      source_id = "upsert-gl-#{System.unique_integer([:positive])}"

      {:ok, gl_account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "gl-#{System.unique_integer([:positive])}",
            name: "Mercury IO Credit Card",
            code: "2000",
            type: "liability",
            sub_type: "credit_card"
          },
          tenant: tenant.id
        )

      {:ok, bank_account} =
        Banking.ingest_bank_account(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "mercury",
              "source_id" => source_id,
              "institution_name" => "Mercury",
              "name" => "Mercury IO",
              "account_type" => "credit_card",
              "currency" => "USD"
            }
          },
          tenant: tenant.id
        )

      {:ok, linked} =
        Ash.update(bank_account, %{gl_account_id: gl_account.id}, tenant: tenant.id)

      assert linked.gl_account_id == gl_account.id

      {:ok, upserted} =
        Banking.ingest_bank_account(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "mercury",
              "source_id" => source_id,
              "institution_name" => "Mercury",
              "name" => "Mercury IO updated",
              "account_type" => "credit_card",
              "currency" => "USD",
              "gl_account_id" => nil,
              "gl_account_code" => ""
            }
          },
          tenant: tenant.id
        )

      assert upserted.id == bank_account.id
      assert upserted.name == "Mercury IO updated"
      assert upserted.gl_account_id == gl_account.id
    end
  end

  describe "active read action" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      active =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "active-#{System.unique_integer([:positive])}",
            institution_name: "Active Bank",
            name: "Active Account",
            account_type: "checking",
            currency: "USD",
            status: :active
          },
          tenant: tenant.id
        )

      inactive =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "inactive-#{System.unique_integer([:positive])}",
            institution_name: "Inactive Bank",
            name: "Inactive Account",
            account_type: "checking",
            currency: "USD",
            status: :inactive
          },
          tenant: tenant.id
        )

      %{tenant: tenant, active: active, inactive: inactive}
    end

    test "list_active_bank_accounts returns only active accounts", %{
      tenant: tenant,
      active: active,
      inactive: inactive
    } do
      {:ok, accounts} = Banking.list_active_bank_accounts(tenant: tenant.id)

      ids = Enum.map(accounts, & &1.id)
      assert active.id in ids
      refute inactive.id in ids
    end
  end

  describe "update_balance action" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      bank_account =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "balance-action-#{System.unique_integer([:positive])}",
            institution_name: "Balance Bank",
            name: "Balance Account",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account}
    end

    test "update_bank_balance sets balance_as_of automatically", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      before = DateTime.utc_now()

      {:ok, updated} =
        Banking.update_bank_balance(
          bank_account,
          %{
            current_balance: Decimal.new("25000.00"),
            available_balance: Decimal.new("24000.00")
          },
          tenant: tenant.id
        )

      assert Decimal.equal?(updated.current_balance, Decimal.new("25000.00"))
      assert updated.balance_as_of != nil
      assert DateTime.compare(updated.balance_as_of, before) in [:gt, :eq]
    end
  end

  describe "delete action" do
    setup do
      tenant = TenantsFixtures.tenant_fixture()

      bank_account =
        Ash.create!(
          BankAccount,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "delete-#{System.unique_integer([:positive])}",
            institution_name: "Delete Bank",
            name: "Delete Account",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account}
    end

    test "deletes bank account", %{tenant: tenant, bank_account: bank_account} do
      :ok = Banking.delete_bank_account(bank_account, tenant: tenant.id)

      {:ok, accounts} = Banking.list_bank_accounts(tenant: tenant.id)
      refute Enum.any?(accounts, &(&1.id == bank_account.id))
    end
  end

  describe "valid_account_types/0" do
    test "returns list of valid account types" do
      types = BankAccount.valid_account_types()

      assert is_list(types)
      assert "checking" in types
      assert "savings" in types
      assert "credit_card" in types
      assert "money_market" in types
      assert "other" in types
    end
  end
end

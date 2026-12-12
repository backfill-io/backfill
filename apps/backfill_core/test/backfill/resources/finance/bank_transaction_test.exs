# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.Finance.BankTransactionTest do
  use Backfill.DataCase, async: true
  use Oban.Testing, repo: Backfill.Repo

  alias Ash
  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.TenantsFixtures
  alias Backfill.Workers.AuditLogWorker

  require Ash.Query

  describe "create/2" do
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
            name: "Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account}
    end

    test "creates bank transaction with required fields", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      attrs = %{
        tenant_id: tenant.id,
        bank_account_id: bank_account.id,
        source_system: "test",
        source_id: "txn_#{System.unique_integer([:positive])}",
        amount: Decimal.new("-50.00"),
        currency: "USD",
        posted_at: DateTime.utc_now(),
        description: "Coffee Shop"
      }

      assert {:ok, txn} = Ash.create(BankTransaction, attrs, tenant: tenant.id)

      assert txn.id != nil
      assert Decimal.equal?(txn.amount, Decimal.new("-50.00"))
      assert txn.description == "Coffee Shop"
      assert txn.status == :pending
      assert txn.transaction_type == "other"
    end

    test "enforces unique source_identity constraint", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      source_id = "txn_unique_#{System.unique_integer([:positive])}"

      attrs = %{
        tenant_id: tenant.id,
        bank_account_id: bank_account.id,
        source_system: "test",
        source_id: source_id,
        amount: Decimal.new("-50.00"),
        currency: "USD",
        posted_at: DateTime.utc_now()
      }

      assert {:ok, _txn1} = Ash.create(BankTransaction, attrs, tenant: tenant.id)

      # Second create with same source_id should fail
      assert {:error, _} = Ash.create(BankTransaction, attrs, tenant: tenant.id)
    end

    test "sets default values", %{tenant: tenant, bank_account: bank_account} do
      attrs = %{
        tenant_id: tenant.id,
        bank_account_id: bank_account.id,
        source_system: "test",
        source_id: "txn_defaults_#{System.unique_integer([:positive])}",
        amount: Decimal.new("-50.00"),
        currency: "USD",
        posted_at: DateTime.utc_now()
      }

      assert {:ok, txn} = Ash.create(BankTransaction, attrs, tenant: tenant.id)

      assert txn.currency == "USD"
      assert txn.status == :pending
      assert txn.transaction_type == "other"
      assert txn.metadata == %{}
    end
  end

  describe "ingest rule evaluation" do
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
            name: "Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      {:ok, expense_account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "example_hosting_#{System.unique_integer([:positive])}",
            name: "Software hosting",
            type: "expense"
          },
          tenant: tenant.id
        )

      {:ok, rule} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Example hosting",
            description_pattern: "EXAMPLE HOSTING",
            transaction_type: "expense",
            expense_account_id: expense_account.id,
            category: "Software subscription"
          },
          tenant: tenant.id,
          authorize?: false
        )

      ingest_args = %{
        "tenant_id" => tenant.id,
        "bank_account_id" => bank_account.id,
        "canonical" => %{
          "source_system" => "stripe_financial_connections",
          "source_id" => "fctxn_example_hosting_#{System.unique_integer([:positive])}",
          "amount" => Decimal.new("-18.50"),
          "currency" => "USD",
          "posted_at" => ~U[2025-02-10 12:00:00Z],
          "description" => "EXAMPLE HOSTING",
          "merchant_name" => "EXAMPLE HOSTING"
        }
      }

      %{tenant: tenant, rule: rule, ingest_args: ingest_args, expense_account: expense_account}
    end

    test "manual ingest without rule read permission leaves the transaction uncategorized", %{
      tenant: tenant,
      rule: rule,
      ingest_args: args
    } do
      actor = Actor.for_api_client(tenant, scopes: ["finance:write"])
      args = put_in(args, ["canonical", "source_system"], "manual")

      assert {:ok, transaction} =
               Banking.ingest_bank_transaction(args, tenant: tenant.id, actor: actor)

      refute transaction.category
      refute transaction.metadata["matched_rule"]
      assert Banking.get_bank_transaction_rule!(rule.id, tenant: tenant.id).match_count == 0
    end

    test "manual ingest attributes the applied match to its caller", %{
      tenant: tenant,
      rule: rule,
      ingest_args: args
    } do
      actor =
        Actor.for_api_client(tenant,
          scopes: ["finance:read", "finance:write"],
          api_client_id: Ecto.UUID.generate()
        )

      args = put_in(args, ["canonical", "source_system"], "manual")

      assert {:ok, transaction} =
               Banking.ingest_bank_transaction(args, tenant: tenant.id, actor: actor)

      assert transaction.metadata["matched_rule"]["rule_id"] == rule.id
      assert Banking.get_bank_transaction_rule!(rule.id, tenant: tenant.id).match_count == 1

      assert_enqueued(
        worker: AuditLogWorker,
        args: %{
          action: "bank_transaction_rule.record_match",
          resource_id: rule.id,
          actor_type: "api_client",
          actor_id: actor.api_client_id
        }
      )
    end

    test "applies a matching rule immediately without posting", %{
      tenant: tenant,
      ingest_args: ingest_args,
      expense_account: expense_account
    } do
      assert {:ok, transaction} =
               Banking.ingest_bank_transaction(ingest_args,
                 tenant: tenant.id,
                 authorize?: false
               )

      assert transaction.status == :pending
      assert transaction.canonical_document_version_id == nil
      assert transaction.transaction_type == "expense"
      assert transaction.expense_account_id == expense_account.id
      assert transaction.category == "Software subscription"
      assert transaction.metadata["matched_rule"]["rule_name"] == "Example hosting"
    end
  end

  describe "update/2" do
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
            name: "Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      txn =
        Ash.create!(
          BankTransaction,
          %{
            tenant_id: tenant.id,
            bank_account_id: bank_account.id,
            source_system: "test",
            source_id: "txn_update_#{System.unique_integer([:positive])}",
            amount: Decimal.new("-50.00"),
            currency: "USD",
            posted_at: DateTime.utc_now(),
            description: "Original"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account, txn: txn}
    end

    test "updates transaction fields", %{tenant: tenant, txn: txn} do
      assert {:ok, updated} =
               Ash.update(
                 txn,
                 %{
                   category: "meals_entertainment",
                   transaction_type: "expense"
                 },
                 tenant: tenant.id
               )

      assert updated.category == "meals_entertainment"
      assert updated.transaction_type == "expense"
    end

    test "rejects direct status transition from pending to posted", %{tenant: tenant, txn: txn} do
      assert txn.status == :pending

      assert {:error, _reason} =
               Ash.update(txn, %{status: "posted"}, tenant: tenant.id)
    end

    test "legacy provider-posted transaction can transition to reconciled", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      posted = create_txn!(tenant, bank_account, %{status: "posted"})

      # Use the reconcile action which sets both status and reconciled_at
      assert {:ok, reconciled} =
               posted
               |> Ash.Changeset.for_update(:reconcile, %{}, tenant: tenant.id)
               |> Ash.update(tenant: tenant.id)

      assert reconciled.status == :reconciled
      assert reconciled.reconciled_at != nil
    end

    test "can exclude transaction with reason", %{tenant: tenant, txn: txn} do
      assert {:ok, excluded} =
               Banking.exclude_bank_transaction(
                 txn,
                 %{reason: "Duplicate transaction"},
                 tenant: tenant.id
               )

      assert excluded.status == :excluded
      assert excluded.excluded_reason == "Duplicate transaction"
    end
  end

  describe "read queries" do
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
            name: "Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      # Create transactions with different statuses
      pending =
        create_txn!(tenant, bank_account, %{
          status: "pending",
          amount: Decimal.new("-25.00")
        })

      posted =
        create_txn!(tenant, bank_account, %{
          status: "posted",
          amount: Decimal.new("-75.00")
        })

      excluded =
        create_txn!(tenant, bank_account, %{
          status: "excluded",
          amount: Decimal.new("-100.00")
        })

      %{
        tenant: tenant,
        bank_account: bank_account,
        pending: pending,
        posted: posted,
        excluded: excluded
      }
    end

    test "filters by status", %{tenant: tenant, pending: pending, posted: posted} do
      pending_txns =
        BankTransaction
        |> Ash.Query.filter(status == :pending)
        |> Ash.read!(tenant: tenant.id)

      assert length(pending_txns) == 1
      assert hd(pending_txns).id == pending.id

      posted_txns =
        BankTransaction
        |> Ash.Query.filter(status == :posted)
        |> Ash.read!(tenant: tenant.id)

      assert length(posted_txns) == 1
      assert hd(posted_txns).id == posted.id
    end

    test "filters by bank_account_id", %{tenant: tenant, bank_account: bank_account} do
      account_txns =
        BankTransaction
        |> Ash.Query.filter(bank_account_id == ^bank_account.id)
        |> Ash.read!(tenant: tenant.id)

      assert length(account_txns) == 3
    end

    test "tenant isolation", %{pending: _pending} do
      other_tenant = TenantsFixtures.tenant_fixture()

      # Should not see transactions from other tenant
      txns = Ash.read!(BankTransaction, tenant: other_tenant.id)
      assert txns == []
    end
  end

  describe "valid_transaction_types/0" do
    test "returns expected transaction types" do
      types = BankTransaction.valid_transaction_types()

      assert "deposit" in types
      assert "expense" in types
      assert "transfer_in" in types
      assert "transfer_out" in types
      assert "bank_fee" in types
      assert "credit_card_payment" in types
    end
  end

  describe "valid_statuses/0" do
    test "returns expected statuses" do
      statuses = BankTransaction.valid_statuses()

      assert :pending in statuses
      assert :posted in statuses
      assert :reconciled in statuses
      assert :excluded in statuses
    end
  end

  describe "adopt_source action" do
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
            name: "Checking",
            account_type: "checking",
            currency: "USD"
          },
          tenant: tenant.id
        )

      txn =
        Ash.create!(
          BankTransaction,
          %{
            tenant_id: tenant.id,
            bank_account_id: bank_account.id,
            source_system: "csv",
            source_id: "csv-2026-02-27-50.00-abc123-1",
            amount: Decimal.new("-50.00"),
            currency: "USD",
            posted_at: ~U[2026-02-27 00:00:00Z],
            description: "Coffee Shop"
          },
          tenant: tenant.id
        )

      %{tenant: tenant, bank_account: bank_account, txn: txn}
    end

    test "updates source_system and source_id, preserves originals in metadata", %{
      tenant: tenant,
      txn: txn
    } do
      assert {:ok, updated} =
               txn
               |> Ash.Changeset.for_update(:adopt_source, %{
                 source_system: "stripe_financial_connections",
                 source_id: "fctxn_abc123",
                 fc_metadata: %{"fc_transaction_id" => "fctxn_abc123"}
               })
               |> Ash.update(tenant: tenant.id, authorize?: false)

      assert updated.source_system == "stripe_financial_connections"
      assert updated.source_id == "fctxn_abc123"
      assert updated.metadata["original_source_system"] == "csv"
      assert updated.metadata["original_source_id"] == "csv-2026-02-27-50.00-abc123-1"
      assert updated.metadata["fc_transaction_id"] == "fctxn_abc123"
    end

    test "preserves existing user data (categorization, status)", %{
      tenant: tenant,
      txn: txn
    } do
      # Categorize the transaction first
      {:ok, categorized} =
        Ash.update(
          txn,
          %{transaction_type: "expense", category: "meals"},
          tenant: tenant.id
        )

      # Now adopt FC source
      {:ok, adopted} =
        categorized
        |> Ash.Changeset.for_update(:adopt_source, %{
          source_system: "stripe_financial_connections",
          source_id: "fctxn_xyz789"
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      assert adopted.source_system == "stripe_financial_connections"
      # Categorization preserved
      assert adopted.transaction_type == "expense"
      assert adopted.category == "meals"
    end

    test "subsequent FC ingest upserts correctly after adoption", %{
      tenant: tenant,
      bank_account: bank_account,
      txn: txn
    } do
      # Adopt FC source
      {:ok, _adopted} =
        txn
        |> Ash.Changeset.for_update(:adopt_source, %{
          source_system: "stripe_financial_connections",
          source_id: "fctxn_upsert_test"
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      # Now ingest same FC transaction — should upsert, not create duplicate
      ingest_args = %{
        "tenant_id" => tenant.id,
        "bank_account_id" => bank_account.id,
        "canonical" => %{
          "source_system" => "stripe_financial_connections",
          "source_id" => "fctxn_upsert_test",
          "amount" => Decimal.new("-50.00"),
          "currency" => "USD",
          "posted_at" => ~U[2026-02-27 00:00:00Z],
          "description" => "Coffee Shop Updated"
        }
      }

      assert {:ok, upserted} =
               Backfill.Domains.Banking.ingest_bank_transaction(ingest_args,
                 tenant: tenant.id,
                 authorize?: false
               )

      # Should be same record, not a new one
      assert upserted.id == txn.id
      assert upserted.description == "Coffee Shop Updated"

      # Verify only one transaction exists
      all_txns =
        BankTransaction
        |> Ash.Query.filter(bank_account_id == ^bank_account.id)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      assert length(all_txns) == 1
    end
  end

  # Helpers

  defp create_txn!(tenant, bank_account, attrs) do
    base_attrs = %{
      tenant_id: tenant.id,
      bank_account_id: bank_account.id,
      source_system: "test",
      source_id: "txn_#{System.unique_integer([:positive])}",
      amount: Decimal.new("-50.00"),
      currency: bank_account.currency,
      posted_at: DateTime.utc_now(),
      description: "Test Transaction"
    }

    attrs = Map.merge(base_attrs, attrs)

    if Map.get(attrs, :status) in [nil, :pending, "pending"] do
      Ash.create!(BankTransaction, attrs, tenant: tenant.id)
    else
      canonical =
        attrs
        |> Map.drop([:tenant_id, :bank_account_id])
        |> Map.new(fn {key, value} -> {to_string(key), value} end)

      {:ok, transaction} =
        Banking.ingest_bank_transaction(
          %{
            "tenant_id" => tenant.id,
            "bank_account_id" => bank_account.id,
            "canonical" => canonical
          },
          tenant: tenant.id,
          authorize?: false
        )

      transaction
    end
  end
end

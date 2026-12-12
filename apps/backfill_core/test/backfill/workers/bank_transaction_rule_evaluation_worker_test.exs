# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.BankTransactionRuleEvaluationWorkerTest do
  use Backfill.DataCase, async: false
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias Backfill.Repo
  alias Backfill.Workers.BankTransactionRuleEvaluationWorker

  import Backfill.TenantsFixtures

  setup do
    tenant = tenant_fixture()
    Repo.put_tenant(tenant.id)

    {:ok, bank_account} =
      Banking.create_bank_account(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "bank_#{System.unique_integer([:positive])}",
          institution_name: "Test Bank",
          name: "Checking",
          account_type: "checking",
          currency: "USD"
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, expense_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "hosting_#{System.unique_integer([:positive])}",
          name: "Software hosting",
          type: "expense"
        },
        tenant: tenant.id
      )

    %{tenant: tenant, bank_account: bank_account, expense_account: expense_account}
  end

  test "rule creation enqueues and evaluates existing pending transactions", %{
    tenant: tenant,
    bank_account: bank_account,
    expense_account: expense_account
  } do
    {:ok, transaction} =
      Banking.create_bank_transaction(
        %{
          tenant_id: tenant.id,
          bank_account_id: bank_account.id,
          source_system: "test",
          source_id: "txn_#{System.unique_integer([:positive])}",
          amount: Decimal.new("-18.50"),
          currency: "USD",
          posted_at: ~U[2025-02-10 12:00:00Z],
          description: "EXAMPLE HOSTING",
          merchant_name: "EXAMPLE HOSTING"
        },
        tenant: tenant.id,
        authorize?: false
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

    assert_enqueued(
      worker: BankTransactionRuleEvaluationWorker,
      args: %{"tenant_id" => tenant.id, "evaluate_pending" => true}
    )

    job = %Oban.Job{
      args: %{"tenant_id" => tenant.id, "evaluate_pending" => true}
    }

    assert :ok = BankTransactionRuleEvaluationWorker.perform(job)

    updated =
      Banking.get_bank_transaction!(transaction.id,
        tenant: tenant.id,
        authorize?: false
      )

    assert updated.status == :pending
    assert updated.canonical_document_version_id == nil
    assert updated.transaction_type == "expense"
    assert updated.expense_account_id == expense_account.id
    assert updated.category == "Software subscription"
    assert Banking.get_bank_transaction_rule!(rule.id, tenant: tenant.id).match_count == 1

    assert_enqueued(
      worker: Backfill.Workers.AuditLogWorker,
      args: %{
        action: "bank_transaction_rule.record_match",
        resource_id: rule.id,
        actor_type: "system"
      }
    )
  end

  test "queued rule edits coalesce by tenant and later edits get another evaluation" do
    enqueue = fn id ->
      %{tenant_id: id, evaluate_pending: true}
      |> BankTransactionRuleEvaluationWorker.new()
      |> Oban.insert!()
    end

    tenant_id = Ecto.UUID.generate()
    first = enqueue.(tenant_id)
    assert enqueue.(tenant_id).id == first.id
    refute enqueue.(Ecto.UUID.generate()).id == first.id

    Repo.update!(Ecto.Changeset.change(first, state: "executing"))
    next = enqueue.(tenant_id)
    refute next.id == first.id
    Repo.update!(Ecto.Changeset.change(next, state: "completed"))
    refute enqueue.(tenant_id).id in [first.id, next.id]
  end

  test "cancels tenant evaluation when the tenant does not exist" do
    job = %Oban.Job{
      args: %{"tenant_id" => Ecto.UUID.generate(), "evaluate_pending" => true}
    }

    assert {:cancel, :tenant_not_found} =
             BankTransactionRuleEvaluationWorker.perform(job)
  end

  test "scheduled evaluation dispatches a tenant-scoped job", %{tenant: tenant} do
    job = %Oban.Job{args: %{"evaluate_all_tenants" => true}}

    assert :ok = BankTransactionRuleEvaluationWorker.perform(job)

    assert_enqueued(
      worker: BankTransactionRuleEvaluationWorker,
      args: %{"tenant_id" => tenant.id, "evaluate_pending" => true}
    )
  end
end

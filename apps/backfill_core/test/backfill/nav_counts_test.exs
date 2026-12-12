# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.NavCountsTest do
  use Backfill.DataCase, async: true

  alias Backfill.AccountsFixtures
  alias Backfill.Domains.{Banking, Inbox, Notifications}
  alias Backfill.NavCounts
  alias Backfill.Repo
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.TenantsFixtures

  describe "open_inbox/1" do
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

    test "returns 0 when no items exist", %{tenant: tenant} do
      assert NavCounts.open_inbox(tenant.id) == 0
    end

    test "counts open inbox tasks", %{tenant: tenant} do
      create_inbox_task!(tenant, %{status: :open})
      create_inbox_task!(tenant, %{status: :in_progress})
      create_inbox_task!(tenant, %{status: :resolved})

      assert NavCounts.open_inbox(tenant.id) == 2
    end

    test "counts pending uncategorized bank transactions", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      # Uncategorized (nil transaction_type) — should count
      create_txn!(tenant, bank_account, %{status: "pending", transaction_type: nil})
      # Uncategorized ("other") — should count
      create_txn!(tenant, bank_account, %{status: "pending", transaction_type: "other"})
      # Posted — should NOT count
      create_txn!(tenant, bank_account, %{status: "posted", transaction_type: nil})

      assert NavCounts.open_inbox(tenant.id) == 2
    end

    test "counts pending expense without account", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      # expense_account_id defaults to nil — should count
      create_txn!(tenant, bank_account, %{
        status: "pending",
        transaction_type: "expense"
      })

      assert NavCounts.open_inbox(tenant.id) == 1
    end

    test "excludes fully categorized pending transactions", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      gl_account =
        Ash.create!(
          Backfill.Resources.Finance.Account,
          %{
            tenant_id: tenant.id,
            source_system: "test",
            source_id: "gl_#{System.unique_integer([:positive])}",
            name: "Office Supplies",
            type: "expense",
            sub_type: "expense"
          },
          tenant: tenant.id
        )

      for type <- ~w(expense refund credit_card_credit) do
        txn = create_txn!(tenant, bank_account, %{status: "pending", transaction_type: type})

        assert NavCounts.open_inbox(tenant.id) == 1
        assert [%{id: id}] = Banking.list_bank_transactions_needing_attention!(tenant: tenant.id)
        assert id == txn.id

        Banking.categorize_bank_transaction!(txn, %{expense_account_id: gl_account.id},
          tenant: tenant.id
        )

        assert NavCounts.open_inbox(tenant.id) == 0
        assert [] == Banking.list_bank_transactions_needing_attention!(tenant: tenant.id)
      end
    end

    test "combines inbox tasks and bank transactions", %{
      tenant: tenant,
      bank_account: bank_account
    } do
      create_inbox_task!(tenant, %{status: :open})
      create_inbox_task!(tenant, %{status: :open})
      create_txn!(tenant, bank_account, %{status: "pending", transaction_type: nil})

      assert NavCounts.open_inbox(tenant.id) == 3
    end
  end

  test "badges count each user's unread notifications and the selected company's open inbox in one query" do
    {user, company, _} = AccountsFixtures.user_with_tenant_fixture()
    {other_user, _} = AccountsFixtures.add_user_to_tenant(company)
    other_company = TenantsFixtures.tenant_fixture()

    create_inbox_task!(company, %{status: :open})
    create_inbox_task!(other_company, %{status: :open})
    create_inbox_task!(other_company, %{status: :in_progress})

    for recipient <- [user, user, other_user] do
      notification =
        Notifications.create_notification!(
          %{
            tenant_id: company.id,
            user_id: recipient.id,
            severity: :info,
            type: "app_update",
            title: "Update",
            body: "Update available"
          },
          tenant: company.id,
          authorize?: false
        )

      if recipient.id == other_user.id do
        Notifications.mark_notification_read!(notification, tenant: company.id, authorize?: false)
      end
    end

    Repo.with_tenant(other_company.id, fn ->
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.capture_query/4,
        self()
      )

      try do
        assert NavCounts.badges(company.id, user.id) == %{
                 open_inbox_count: 1,
                 unread_notification_count: 2
               }

        assert_receive {:badge_query, "SELECT * FROM public.backfill_navigation_badges($1, $2)"}
        refute_received {:badge_query, _}
      after
        :telemetry.detach(handler)
      end

      assert Repo.current_tenant_id() == other_company.id
      assert NavCounts.badges(company.id, other_user.id).unread_notification_count == 0
      assert NavCounts.badges(company.id, nil).unread_notification_count == 0

      assert NavCounts.badges(other_company.id, user.id) == %{
               open_inbox_count: 2,
               unread_notification_count: 0
             }
    end)
  end

  def capture_query(_event, _measurements, %{query: query}, caller) do
    if self() == caller, do: send(caller, {:badge_query, query})
  end

  # Helpers

  defp create_inbox_task!(tenant, attrs) do
    base = %{
      tenant_id: tenant.id,
      task_type: :document_review,
      title: "Task #{System.unique_integer([:positive])}",
      description: "Test task"
    }

    {:ok, task} = Inbox.create_task(Map.merge(base, attrs), tenant: tenant.id)
    task
  end

  defp create_txn!(tenant, bank_account, attrs) do
    base = %{
      tenant_id: tenant.id,
      bank_account_id: bank_account.id,
      source_system: "test",
      source_id: "txn_#{System.unique_integer([:positive])}",
      amount: Decimal.new("-50.00"),
      currency: bank_account.currency,
      posted_at: DateTime.utc_now(),
      description: "Test Transaction"
    }

    attrs = Map.merge(base, attrs)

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

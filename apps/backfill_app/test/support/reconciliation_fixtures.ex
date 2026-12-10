# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReconciliationFixtures do
  @moduledoc false

  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, BankAccount, BankReconciliation}

  def gl_account!(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      source_system: "manual",
      source_id: Ecto.UUID.generate(),
      name: "General ledger checking account",
      type: "asset",
      sub_type: "bank",
      active: true
    }

    Ledger.create_canonical_account!(Map.merge(defaults, attrs), tenant: tenant.id)
  end

  def bank_account!(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      source_system: "test",
      source_id: Ecto.UUID.generate(),
      institution_name: "Test Bank",
      name: "Connected checking account",
      account_type: "checking",
      currency: "USD"
    }

    Banking.create_bank_account!(Map.merge(defaults, attrs), tenant: tenant.id)
  end

  def reconciliation!(tenant, account, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      statement_start_date: ~D[2026-01-01],
      statement_end_date: ~D[2026-01-31],
      statement_ending_balance: 100,
      statement_currency: "USD",
      functional_currency: "USD",
      fx_rate: 1,
      functional_statement_ending_balance: 100,
      functional_ending_book_balance: 100
    }

    attrs = Map.merge(defaults, attrs)

    case account do
      %Account{id: id} ->
        Banking.create_gl_reconciliation!(Map.put(attrs, :gl_account_id, id), tenant: tenant.id)

      %BankAccount{id: id} ->
        Banking.create_bank_reconciliation!(Map.put(attrs, :bank_account_id, id),
          tenant: tenant.id
        )
    end
  end

  def completed_reconciliation!(tenant, account, attrs \\ %{})

  def completed_reconciliation!(tenant, %Account{} = account, attrs) do
    actor = Backfill.Actor.for_api_client(tenant, scopes: ["finance:read", "finance:write"])
    attrs = Map.put_new(attrs, :beginning_balance, Map.get(attrs, :statement_ending_balance, 100))

    tenant
    |> reconciliation!(account, attrs)
    |> Banking.complete_bank_reconciliation!(tenant: tenant.id, actor: actor)
  end

  def completed_reconciliation!(tenant, %BankAccount{} = account, attrs) do
    tenant
    |> reconciliation!(account, attrs)
    |> complete_legacy_feed_statement!()
  end

  # Report fixtures include historical statements that today's completion action rejects.
  def complete_legacy_feed_statement!(%BankReconciliation{bank_account_id: id} = draft)
      when not is_nil(id) do
    Repo.with_tenant(draft.tenant_id, fn ->
      draft
      |> Ecto.Changeset.change(status: "completed", completed_at: DateTime.utc_now())
      |> Repo.update!()
    end)
  end
end

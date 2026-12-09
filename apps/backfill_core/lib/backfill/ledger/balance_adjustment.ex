# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.BalanceAdjustment do
  @moduledoc """
  Creates balance adjustment journal entries against Opening Balance Equity.

  Used by the Account Register "Set Balance" flow, COA account creation with
  opening balance, and manual bank account creation with opening balance.
  """

  alias Backfill.Resources.Finance.Account
  alias Backfill.Resources.Finance.JournalEntry

  require Ash.Query

  @doc """
  Creates a journal entry that adjusts the given account's balance by `adjustment`
  against the Opening Balance Equity account.

  For asset accounts, a positive adjustment debits the account. For liability
  accounts, a positive adjustment credits the account. All other types follow
  asset conventions (debit for positive).

  ## Options

    * `:actor` — the actor for authorization (required for policy checks)
  """
  def create_balance_adjustment(tenant, account, adjustment, as_of_date, opts \\ []) do
    actor = opts[:actor]
    opening_balance_equity = get_or_create_opening_balance_equity(tenant, actor)

    amount = Decimal.abs(adjustment)

    {bank_debit, bank_credit, equity_debit, equity_credit} =
      if debit_adjustment?(account.type, adjustment) do
        {amount, nil, nil, amount}
      else
        {nil, amount, amount, nil}
      end

    entry_params = %{
      tenant_id: tenant.id,
      entry_date: as_of_date,
      memo: "Balance adjustment for #{account.name}",
      status: :posted,
      posted_at: DateTime.utc_now(),
      lines: [
        %{
          tenant_id: tenant.id,
          line_number: 1,
          account_id: account.id,
          debit_amount: bank_debit,
          credit_amount: bank_credit,
          memo: "Balance adjustment"
        },
        %{
          tenant_id: tenant.id,
          line_number: 2,
          account_id: opening_balance_equity.id,
          debit_amount: equity_debit,
          credit_amount: equity_credit,
          memo: "Balance adjustment"
        }
      ]
    }

    changeset_opts =
      [tenant: tenant.id, actor: actor, context: opts[:context]]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    JournalEntry
    |> Ash.Changeset.for_create(:create, entry_params, changeset_opts)
    |> Ash.create()
  end

  @doc "Whether the adjustment debits the account being reconciled."
  def debit_adjustment?("liability", amount), do: not Decimal.gt?(amount, 0)
  def debit_adjustment?(_type, amount), do: Decimal.gt?(amount, 0)

  @doc """
  Finds or creates the Opening Balance Equity account for the given tenant.
  """
  def get_or_create_opening_balance_equity(tenant, actor) do
    case Account
         |> Ash.Query.filter(slot == "opening_balance_equity")
         |> Ash.read_one(tenant: tenant.id) do
      {:ok, nil} ->
        case Account
             |> Ash.Query.filter(type == "equity")
             |> Ash.Query.filter(
               name == "Opening Balance Equity" or
                 name == "Opening Bal Equity" or
                 code == "3900"
             )
             |> Ash.read_one(tenant: tenant.id) do
          {:ok, nil} ->
            {:ok, account} =
              Ash.create(
                Account,
                %{
                  tenant_id: tenant.id,
                  source_system: "manual",
                  source_id: "opening_balance_equity",
                  name: "Opening Balance Equity",
                  code: "3900",
                  type: "equity",
                  sub_type: "retained_earnings",
                  slot: "opening_balance_equity",
                  active: true
                },
                tenant: tenant.id,
                actor: actor
              )

            account

          {:ok, account} ->
            account

          {:error, _} ->
            create_opening_balance_equity_account(tenant, actor)
        end

      {:ok, account} ->
        account

      {:error, _} ->
        create_opening_balance_equity_account(tenant, actor)
    end
  end

  defp create_opening_balance_equity_account(tenant, actor) do
    {:ok, account} =
      Ash.create(
        Account,
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "opening_balance_equity_#{System.system_time(:millisecond)}",
          name: "Opening Balance Equity",
          code: "3900",
          type: "equity",
          sub_type: "retained_earnings",
          slot: "opening_balance_equity",
          active: true
        },
        tenant: tenant.id,
        actor: actor
      )

    account
  end
end

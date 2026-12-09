# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.BalanceAdjustment do
  @moduledoc """
  Creates balance adjustment journal entries against Opening Balance Equity.

  Used by the Account Register "Set Balance" flow, COA account creation with
  opening balance, and manual bank account creation with opening balance.
  """

  alias Ash.Changeset
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Domains.Banking
  alias Backfill.Ledger.Changes.EnsureGLStatementOrder
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.Reports.Reconciliation
  alias Backfill.Resources.Finance.{Account, BankReconciliation, JournalEntry}

  require Ash.Query

  @doc "Completes a GL statement under lock, optionally posting the reviewed adjustment amount."
  def complete_reconciliation(tenant, account, reconciliation_id, adjustment, opts) do
    actor = Keyword.fetch!(opts, :actor)
    read_opts = [tenant: tenant.id, actor: actor, authorize?: true]

    query =
      BankReconciliation
      |> Ash.Query.filter(
        status == "in_progress" and gl_account_id == ^account.id and is_nil(bank_account_id)
      )
      |> Ash.Query.lock(:for_update)

    Ash.transact(
      BankReconciliation,
      fn ->
        with {:ok, _account} <- EnsureGLStatementOrder.lock_account(account.id, read_opts),
             {:ok, statement} <-
               Banking.get_bank_reconciliation(
                 reconciliation_id,
                 Keyword.put(read_opts, :query, query)
               ),
             :ok <-
               BankReconciliation.validate_statement_period(
                 statement.statement_start_date,
                 statement.statement_end_date
               ),
             {:ok, progress} <- Reconciliation.progress(statement, account, actor),
             :ok <- check_difference(statement, progress, adjustment),
             {:ok, completed} <-
               complete_statement(statement, tenant, account, adjustment, opts, read_opts) do
          completed
        end
      end,
      tenant: tenant.id
    )
  end

  @doc "Checks the cleared difference against this GL statement's currency tolerances."
  def statement_balanced?(%BankReconciliation{} = statement, %{difference: difference}) do
    CurrencyReconciliation.balanced?(%{
      statement
      | difference: difference,
        functional_difference: difference
    })
  end

  def statement_balanced?(_statement, _progress), do: false

  defp check_difference(statement, progress, :without_adjustment) do
    if statement_balanced?(statement, progress), do: :ok, else: {:balance_changed, statement}
  end

  defp check_difference(statement, %{difference: current}, reviewed) do
    if Decimal.equal?(current, reviewed) and not Decimal.equal?(current, 0),
      do: :ok,
      else: {:balance_changed, statement}
  end

  defp complete_statement(statement, _tenant, _account, :without_adjustment, _opts, read_opts) do
    Banking.complete_bank_reconciliation(statement, %{}, read_opts)
  end

  defp complete_statement(statement, tenant, account, amount, opts, read_opts) do
    # The completion action checks statement order before this hook can post a journal.
    statement
    |> Changeset.for_update(:complete, %{}, read_opts)
    |> Changeset.before_action(fn changeset ->
      case create_balance_adjustment(tenant, account, amount, statement.statement_end_date, opts) do
        {:ok, entry} -> Changeset.force_change_attribute(changeset, :adjustment_je_id, entry.id)
        {:error, error} -> Changeset.add_error(changeset, error)
      end
    end)
    |> Ash.update()
  end

  @doc """
  Creates a journal entry that adjusts the given account's balance by `adjustment`
  against the Opening Balance Equity account.

  A positive adjustment debits assets and expenses and credits liabilities,
  equity, and revenue. A negative adjustment reverses those entries.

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
  def debit_adjustment?(account_type, amount) do
    if AccountBalance.debit_normal?(account_type),
      do: Decimal.gt?(amount, 0),
      else: not Decimal.gt?(amount, 0)
  end

  @doc """
  Finds or creates the Opening Balance Equity account for the given tenant.
  """
  def get_or_create_opening_balance_equity(tenant, actor) do
    case Account
         |> Ash.Query.filter(slot == "opening_balance_equity")
         |> Ash.read_one(tenant: tenant.id, actor: actor) do
      {:ok, nil} ->
        case Account
             |> Ash.Query.filter(type == "equity")
             |> Ash.Query.filter(
               name == "Opening Balance Equity" or
                 name == "Opening Bal Equity" or
                 code == "3900"
             )
             |> Ash.read_one(tenant: tenant.id, actor: actor) do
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

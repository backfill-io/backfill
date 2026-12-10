# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.ReconciliationOpening do
  @moduledoc "Builds the opening, closing and carry-forward snapshot for a GL statement."

  require Ash.Query

  alias Ash.Query
  alias Ash.Resource.Info
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Banking.Validations.StatementAmount
  alias Backfill.Domains.Banking
  alias Backfill.Ledger.{Explorer, UnresolvedCurrencyError}
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.Reports.Reconciliation
  alias Backfill.Money.Currency
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.BankReconciliation

  @doc "Starts a GL statement if the completed statement used for its opening is still current."
  def start_statement(tenant, account, actor, start_date, end_date, statement_balance) do
    opts = [tenant: tenant.id, actor: actor, authorize?: true]

    with {:ok, attrs} <- snapshot(tenant, account, actor, start_date, end_date, statement_balance) do
      Banking.create_gl_reconciliation(attrs, opts)
    end
  end

  def snapshot(
        %{id: tenant_id, functional_currency: currency} = tenant,
        %{id: account_id, tenant_id: tenant_id},
        actor,
        start_date,
        end_date,
        statement_balance
      ) do
    opening_read_at = DateTime.utc_now()

    with true <- Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read"),
         :ok <- BankReconciliation.validate_statement_period(start_date, end_date),
         {:ok, statement_balance} <- StatementAmount.cast(statement_balance, currency),
         {:ok, previous} <- previous_statement(tenant_id, account_id, actor, start_date),
         %{balance: closing, account_type: type} =
           Explorer.balance(tenant_id, actor, account_id, end_date, currency: currency),
         {:ok, opening, carried_ids} <-
           opening(previous, tenant, account_id, type, actor, start_date),
         {:ok, snapshot} <-
           CurrencyReconciliation.snapshot(
             tenant_id,
             currency,
             currency,
             end_date,
             statement_balance,
             closing
           ) do
      attrs =
        snapshot
        |> Map.take(Info.action(BankReconciliation, :create_for_gl_account).accept)
        |> Map.merge(%{
          tenant_id: tenant_id,
          gl_account_id: account_id,
          previous_statement_id: previous && previous.id,
          opening_account_type: type || "unclassified",
          opening_read_at: opening_read_at,
          statement_start_date: start_date,
          statement_end_date: end_date,
          beginning_balance: opening,
          carried_forward_entry_ids: carried_ids
        })

      {:ok, attrs}
    else
      false -> {:error, :forbidden}
      {:error, reason} -> {:error, reason}
    end
  rescue
    UnresolvedCurrencyError -> {:error, :unresolved_currency}
  end

  def snapshot(_tenant, _account, _actor, _start_date, _end_date, _balance),
    do: {:error, :forbidden}

  defp previous_statement(tenant_id, account_id, actor, start_date) do
    query =
      BankReconciliation
      |> Query.filter(statement_end_date < ^start_date)
      |> Query.select([
        :id,
        :tenant_id,
        :gl_account_id,
        :gl_account_type,
        :bank_account_id,
        :statement_start_date,
        :statement_end_date,
        :inserted_at,
        :completed_at,
        :status,
        :statement_currency,
        :statement_ending_balance,
        :functional_currency,
        :functional_statement_ending_balance,
        :carried_forward_entry_ids,
        :reconciled_transaction_ids,
        :adjustment_je_id
      ])

    Banking.last_completed_gl_reconciliation(account_id,
      query: query,
      tenant: tenant_id,
      actor: actor,
      authorize?: true
    )
  end

  defp opening(nil, tenant, account_id, type, actor, start_date) do
    case Explorer.balance(tenant.id, actor, account_id, Date.add(start_date, -1),
           currency: tenant.functional_currency
         ) do
      %{account_type: ^type, balance: opening} -> {:ok, opening, []}
      _ -> {:error, :account_type_changed}
    end
  end

  defp opening(previous, tenant, _account_id, type, actor, start_date) do
    with {:ok, balance} <- previous_ending_balance(previous, tenant.functional_currency, type),
         {:ok, ids} <- Reconciliation.outstanding_entry_ids_for_next(previous, start_date, actor) do
      {:ok, balance, ids}
    end
  end

  @doc "Returns the previous statement's ending balance in the opening currency."
  def previous_ending_balance(previous, currency, type) do
    balance =
      cond do
        Currency.normalize_code(previous.statement_currency) == {:ok, currency} ->
          previous.statement_ending_balance

        Currency.normalize_code(previous.functional_currency) == {:ok, currency} ->
          previous.functional_statement_ending_balance

        true ->
          nil
      end

    cond do
      is_nil(balance) ->
        {:error, :unresolved_currency}

      previous.gl_account_type &&
          AccountBalance.debit_normal?(previous.gl_account_type) !=
            AccountBalance.debit_normal?(type) ->
        {:ok, Decimal.negate(balance)}

      true ->
        {:ok, balance}
    end
  end
end

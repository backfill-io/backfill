# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Changes.EnsureGLStatementOrder do
  @moduledoc "Serializes GL statement periods on their account, including when no statement exists yet."
  use Ash.Resource.Change

  alias Ash.{Changeset, Query}
  alias Ash.Error.Changes.InvalidAttribute
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.ReconciliationOpening
  alias Backfill.Resources.Finance.{Account, BankReconciliation}

  require Query

  def lock_account(account_id, opts) do
    query = Account |> Query.select([:id, :type]) |> Query.lock(:for_update)
    Ledger.get_canonical_account(account_id, Keyword.put(opts, :query, query))
  end

  @impl true
  def change(changeset, _opts, context) do
    Changeset.before_action(changeset, fn changeset ->
      account_id = Changeset.get_attribute(changeset, :gl_account_id)
      opts = Ash.Scope.to_opts(context, tenant: changeset.tenant)

      with {:ok, account} <- lock_account(account_id, opts),
           :ok <- check_account_type(changeset, account.type),
           {:ok, draft} <- Banking.open_gl_reconciliation(account_id, opts),
           :ok <- check_draft(changeset, draft),
           :ok <- check_completed(changeset, account, opts) do
        # Even an unclassified account has a ledger sign. Reserve nil for unsnapshotted rows.
        Changeset.force_change_attribute(
          changeset,
          :gl_account_type,
          account.type || "unclassified"
        )
      else
        {:error, error} -> Changeset.add_error(changeset, error)
      end
    end)
  end

  defp check_account_type(changeset, type) do
    expected =
      if changeset.action_type == :create,
        do: Changeset.get_argument(changeset, :opening_account_type),
        else: changeset.data.gl_account_type

    if expected && AccountBalance.debit_normal?(expected) != AccountBalance.debit_normal?(type) do
      invalid(:gl_account_id, "The account's normal balance changed. Start a new reconciliation.")
    else
      :ok
    end
  end

  defp check_draft(%{action_type: :create}, nil), do: :ok

  defp check_draft(%{action_type: :create}, _draft),
    do:
      invalid(
        :gl_account_id,
        "Finish or discard the open reconciliation before starting another."
      )

  defp check_draft(%{data: %{id: id}}, %{id: id}), do: :ok

  defp check_draft(_changeset, _draft),
    do: invalid(:status, "Only the earliest open reconciliation can be completed.")

  defp check_completed(changeset, account, opts) do
    start_date = Changeset.get_attribute(changeset, :statement_start_date)

    query =
      Query.select(BankReconciliation, [
        :id,
        :gl_account_type,
        :statement_end_date,
        :completed_at,
        :statement_ending_balance,
        :statement_currency,
        :functional_statement_ending_balance,
        :functional_currency
      ])

    with {:ok, previous} <-
           Banking.last_completed_gl_reconciliation(account.id, Keyword.put(opts, :query, query)) do
      if previous && Date.compare(previous.statement_end_date, start_date) != :lt do
        invalid(
          :statement_start_date,
          "The statement must start after the last completed reconciliation."
        )
      else
        check_predecessor(changeset, previous, account.type)
      end
    end
  end

  defp check_predecessor(%{action_type: :create} = changeset, previous, _type) do
    if Changeset.get_argument(changeset, :previous_statement_id) == (previous && previous.id) do
      :ok
    else
      invalid(
        :statement_start_date,
        "The previous statement changed. Start again to refresh the opening balance."
      )
    end
  end

  # Older releases allowed February to be opened before January finished.
  defp check_predecessor(_changeset, nil, _type), do: :ok

  defp check_predecessor(%{data: statement}, previous, type) do
    with true <-
           is_nil(previous.completed_at) or
             DateTime.compare(previous.completed_at, statement.inserted_at) == :lt,
         {:ok, ending} <-
           ReconciliationOpening.previous_ending_balance(
             previous,
             statement.functional_currency,
             type
           ),
         true <- Decimal.equal?(statement.beginning_balance || 0, ending) do
      :ok
    else
      _ ->
        invalid(
          :statement_start_date,
          "The opening no longer matches the previous completed statement. Discard this draft and start it again."
        )
    end
  end

  defp invalid(field, message),
    do: {:error, InvalidAttribute.exception(field: field, message: message)}
end

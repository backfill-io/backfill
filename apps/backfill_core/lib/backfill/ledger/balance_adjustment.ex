# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.BalanceAdjustment do
  @moduledoc """
  Creates balance adjustment journal entries against Opening Balance Equity.

  Used by the Account Register "Set Balance" flow, COA account creation with
  opening balance, and manual bank account creation with opening balance.
  """

  alias Ash.{Changeset, Query}
  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Forbidden
  alias Backfill.Banking.CurrencyReconciliation
  alias Backfill.Banking.Validations.StatementAmount
  alias Backfill.Domains.{Banking, Ledger, Platform}
  alias Backfill.Ledger.Changes.EnsureGLStatementOrder
  alias Backfill.Ledger.Explorer
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.Reports.Reconciliation
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, BankReconciliation, JournalEntry}
  alias Backfill.Resources.Tenant

  require Query

  @doc "Completes the reviewed GL statement under lock, optionally posting its adjustment."
  def complete_reconciliation(tenant, account, %BankReconciliation{} = reviewed, adjustment, opts) do
    actor = Keyword.fetch!(opts, :actor)
    read_opts = [tenant: tenant.id, actor: actor, authorize?: true]

    query =
      BankReconciliation
      |> Query.filter(
        status == "in_progress" and gl_account_id == ^account.id and is_nil(bank_account_id)
      )
      |> Query.lock(:for_update)

    Ash.transact(
      BankReconciliation,
      fn ->
        with {:ok, _account} <- EnsureGLStatementOrder.lock_account(account.id, read_opts),
             {:ok, statement} <-
               Banking.get_bank_reconciliation(
                 reviewed.id,
                 Keyword.put(read_opts, :query, query)
               ),
             :ok <-
               BankReconciliation.validate_statement_period(
                 statement.statement_start_date,
                 statement.statement_end_date
               ),
             {:ok, progress} <- Reconciliation.progress(statement, account, actor),
             :ok <- refresh_ineligible_selections(statement, progress, read_opts),
             {:ok, checked_adjustment} <- check_difference(statement, progress, adjustment),
             :ok <- check_reviewed_statement(statement, reviewed),
             {:ok, completed} <-
               complete_statement(statement, tenant, account, checked_adjustment, opts, read_opts) do
          completed
        end
      end,
      tenant: tenant.id
    )
  end

  defp check_reviewed_statement(
         %{updated_at: version, reconciled_transaction_ids: ids},
         %{updated_at: version, reconciled_transaction_ids: ids}
       ),
       do: :ok

  defp check_reviewed_statement(current, _reviewed), do: {:selections_changed, current}

  defp refresh_ineligible_selections(statement, progress, opts) do
    if selections_eligible?(statement, progress) do
      :ok
    else
      ids = statement.reconciled_transaction_ids

      with {:ok, eligible} <- Reconciliation.eligible_ids_on_page(statement, ids, opts[:actor]),
           retained = Enum.filter(ids, &MapSet.member?(eligible, &1)),
           {:ok, updated} <-
             Banking.update_bank_reconciliation(
               statement,
               %{reconciled_transaction_ids: retained, transaction_count: length(retained)},
               opts
             ) do
        {:selections_changed, updated}
      end
    end
  end

  defp selections_eligible?(statement, progress) do
    saved = MapSet.new(Reconciliation.cleared_entry_ids(statement))
    MapSet.size(saved) == progress.cleared_count
  end

  @doc "Validates the persisted clearing and adjustment in the GL completion transaction."
  def verify_completed_statement(statement, actor) do
    opts = [tenant: statement.tenant_id, actor: actor, authorize?: true]

    with {:ok, account} <- Ledger.get_canonical_account(statement.gl_account_id, opts),
         :ok <- check_adjustment_entry(statement, actor),
         {:ok, progress} <- Reconciliation.progress(statement, account, actor) do
      cond do
        not selections_eligible?(statement, progress) ->
          {:error,
           InvalidAttribute.exception(
             field: :reconciled_transaction_ids,
             message: "A cleared journal is no longer eligible. Review the statement again."
           )}

        statement_balanced?(statement, progress) ->
          {:ok, statement}

        true ->
          {:error,
           InvalidAttribute.exception(
             field: :difference,
             message:
               "The cleared balance differs from the statement. Review the difference before completing."
           )}
      end
    else
      {:error, :unresolved_currency} ->
        {:error,
         InvalidAttribute.exception(
           field: :functional_currency,
           message: "Ledger currency is unresolved for the statement balances."
         )}

      {:error, :forbidden} ->
        {:error, Forbidden.exception([])}

      {:error, error} ->
        {:error, error}
    end
  end

  defp check_adjustment_entry(%{adjustment_je_id: nil}, _actor), do: :ok

  defp check_adjustment_entry(%{adjustment_je_id: id} = statement, actor) do
    with {:ok, eligible} <- Reconciliation.eligible_ids_on_page(statement, [id], actor) do
      if MapSet.member?(eligible, id) do
        :ok
      else
        {:error,
         InvalidAttribute.exception(
           field: :adjustment_je_id,
           message: "The adjustment must be a journal for this account and statement period."
         )}
      end
    end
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
    if statement_balanced?(statement, progress),
      do: {:ok, :without_adjustment},
      else: {:balance_changed, statement}
  end

  defp check_difference(statement, %{difference: current}, reviewed) do
    with {:ok, amount} <- cast_adjustment(statement, reviewed) do
      if Decimal.equal?(current, amount) and not Decimal.equal?(current, 0),
        do: {:ok, current},
        else: {:balance_changed, statement}
    end
  end

  @doc "Checks that a reconciliation difference can be posted exactly in the statement currency."
  def cast_adjustment(statement, amount),
    do: StatementAmount.cast(amount, statement.statement_currency, :adjustment_amount)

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

  @doc "Casts an absolute register target in the displayed functional currency."
  def cast_target_balance(value, currency),
    do: StatementAmount.cast(value, currency, :target_balance)

  @doc "Reads the exact book balance used to preview or apply a register target."
  def target_book_balance(tenant, actor, account_id, date) do
    exact_amount(fn ->
      %{balance: balance} =
        Explorer.balance(tenant.id, actor, account_id, date, currency: tenant.functional_currency)

      balance
    end)
  rescue
    error in Forbidden -> {:error, error}
    UnresolvedCurrencyError -> {:error, :unresolved_currency}
  end

  @doc "Calculates the adjustment from an exact book balance to a validated target."
  def target_delta(target, current), do: exact_amount(fn -> Decimal.sub(target, current) end)

  defp exact_amount(calculate) do
    Decimal.Context.with(%{Decimal.Context.get() | flags: []}, fn ->
      amount = calculate.()

      if :inexact in Decimal.Context.get().flags do
        {:error,
         InvalidAttribute.exception(
           field: :target_balance,
           message: "The adjustment cannot be represented exactly."
         )}
      else
        {:ok, amount}
      end
    end)
  end

  @doc "Sets the posted balance as of the given date, returning the journal or :unchanged."
  def set_balance(tenant, account, value, %Date{} = as_of_date, opts) do
    actor = opts[:actor]
    Permissions.authorize_tenant!(actor, tenant.id, "finance:read")
    Permissions.authorize_tenant!(actor, tenant.id, "ledger:write")
    read_opts = [tenant: tenant.id, actor: actor, authorize?: true]

    with {:ok, target} <- cast_target_balance(value, tenant.functional_currency) do
      Ash.transact(
        JournalEntry,
        fn -> apply_locked_target(tenant, account.id, target, as_of_date, read_opts, opts) end,
        tenant: tenant.id
      )
    end
  rescue
    error in Forbidden -> {:error, error}
  end

  defp apply_locked_target(tenant, account_id, target, as_of_date, read_opts, opts) do
    # A waiting setter must read the balance only after the previous setter commits.
    query = Query.lock(Account, :for_update)

    with {:ok, account} <-
           Ledger.get_canonical_account(account_id, Keyword.put(read_opts, :query, query)),
         :ok <- check_target_currency(tenant, read_opts) do
      apply_target(tenant, account, target, as_of_date, read_opts, opts)
    end
  end

  defp apply_target(tenant, account, target, date, read_opts, opts) do
    with {:ok, current} <- target_book_balance(tenant, read_opts[:actor], account.id, date),
         {:ok, delta} <- target_delta(target, current) do
      if Decimal.equal?(delta, 0) do
        :unchanged
      else
        post_with_offset(tenant, account, delta, date, read_opts, opts)
      end
    end
  end

  defp check_target_currency(tenant, opts) do
    query = Tenant |> Query.select(:functional_currency) |> Query.lock("FOR SHARE")

    with {:ok, current} <- Platform.get_tenant(tenant.id, Keyword.put(opts, :query, query)) do
      if current.functional_currency == tenant.functional_currency do
        :ok
      else
        {:error,
         InvalidAttribute.exception(
           field: :functional_currency,
           message:
             "The ledger currency changed. Refresh the register before setting the balance."
         )}
      end
    end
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
    read_opts = [tenant: tenant.id, actor: opts[:actor], authorize?: true]

    Ash.transact(
      JournalEntry,
      fn ->
        # Keep account types and active status stable until both lines are posted.
        locked = Query.lock(Account, "FOR SHARE")

        with {:ok, target} <-
               Ledger.get_canonical_account(account.id, Keyword.put(read_opts, :query, locked)) do
          post_with_offset(tenant, target, adjustment, as_of_date, read_opts, opts)
        end
      end,
      tenant: tenant.id
    )
  end

  defp post_with_offset(tenant, target, adjustment, as_of_date, read_opts, opts) do
    post_opts = Keyword.merge(read_opts, Keyword.take(opts, [:context]))

    with {:ok, offset} <- opening_balance_equity(Query.lock(Account, "FOR SHARE"), read_opts),
         :ok <- validate_offset(target, offset),
         {:ok, entry} <-
           post_adjustment(tenant, target, offset, adjustment, as_of_date, post_opts) do
      entry
    end
  end

  defp post_adjustment(tenant, account, opening_balance_equity, adjustment, as_of_date, opts) do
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

    Ledger.create_journal_entry(entry_params, opts)
  end

  @doc "Whether the adjustment debits the account being reconciled."
  def debit_adjustment?(account_type, amount) do
    if AccountBalance.debit_normal?(account_type),
      do: Decimal.gt?(amount, 0),
      else: not Decimal.gt?(amount, 0)
  end

  defp opening_balance_equity(locked, opts) do
    # Existing offsets only need their row lock. If missing, recheck both the slot and
    # legacy candidates after waiting for any other initializer in this tenant to commit.
    with {:ok, nil} <- find_opening_balance_equity(locked, opts),
         :ok <- Repo.advisory_xact_lock("opening_balance_equity", opts[:tenant]),
         {:ok, nil} <- find_opening_balance_equity(locked, opts) do
      Ledger.create_canonical_account(
        %{
          tenant_id: opts[:tenant],
          source_system: "manual",
          source_id: Ash.UUID.generate(),
          name: "Opening Balance Equity",
          code: "3900",
          type: "equity",
          sub_type: "opening_balance",
          slot: "opening_balance_equity",
          active: true
        },
        opts
      )
    end
  end

  defp find_opening_balance_equity(locked, opts) do
    # The slot is unique among active accounts. An archived assignment can coexist with it.
    configured =
      locked
      |> Query.filter(slot == "opening_balance_equity")
      |> Query.sort(active: :desc_nils_last, id: :asc)
      |> Query.limit(1)

    case Ash.read_one(configured, opts) do
      {:ok, nil} -> legacy_opening_balance_equity(locked, opts)
      result -> result
    end
  end

  defp legacy_opening_balance_equity(locked, opts) do
    candidates =
      locked
      |> Query.filter(
        active == true and type == "equity" and
          (name in ["Opening Balance Equity", "Opening Bal Equity"] or code == "3900")
      )
      |> Query.limit(2)

    case Ash.read(candidates, opts) do
      {:ok, []} ->
        {:ok, nil}

      {:ok, [account]} ->
        {:ok, account}

      {:ok, [_, _]} ->
        invalid_offset(
          "Multiple equity accounts match. Assign the Opening Balance Equity slot to the intended account."
        )

      {:error, error} ->
        {:error, error}
    end
  end

  defp validate_offset(%{id: id}, %{id: id}),
    do:
      invalid_offset(
        "An account cannot offset itself. Choose a different Opening Balance Equity account."
      )

  defp validate_offset(_target, %{active: true, type: "equity"}), do: :ok

  defp validate_offset(_target, _offset),
    do: invalid_offset("Opening Balance Equity must be an active equity account.")

  defp invalid_offset(message),
    do: {:error, InvalidAttribute.exception(field: :offset_account_id, message: message)}
end

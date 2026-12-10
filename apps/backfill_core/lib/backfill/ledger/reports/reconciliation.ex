# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Reconciliation do
  @moduledoc "Cleared and outstanding GL lines for a reconciliation's full statement period."

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Query
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Permissions
  alias Backfill.Resources.Finance.{BankReconciliation, JournalEntry, JournalEntryLine}

  import Ash.Expr, only: [expr: 1]

  require Query

  def generate(tenant_id, actor, %BankReconciliation{} = reconciliation) do
    opts = [tenant: tenant_id, actor: actor, authorize?: true, lazy?: true]

    with :ok <- validate_statement(tenant_id, actor, reconciliation),
         :ok <- validate_balance_currency(reconciliation),
         {:ok, %{gl_account: %{type: type}}} <- Ash.load(reconciliation, :gl_account, opts),
         {:ok, entries} <- statement_entries(reconciliation, actor) do
      {:ok, summarize(reconciliation, reconciliation.gl_account_type || type, entries)}
    else
      {:ok, _} -> {:error, :missing_gl_account}
      {:error, _} = error -> error
    end
  end

  @doc "Reads the cleared balance and distinct entry counts for the whole GL statement."
  def progress(
        %BankReconciliation{tenant_id: tenant_id, gl_account_id: account_id} = reconciliation,
        %{tenant_id: tenant_id, id: account_id, type: type},
        actor
      ) do
    with :ok <- validate_statement(tenant_id, actor, reconciliation),
         :ok <- validate_balance_currency(reconciliation),
         {:ok, totals} <- progress_totals(reconciliation, actor) do
      ensure_resolved!(reconciliation, totals.unresolved_count)

      net =
        AccountBalance.calculate_balance(
          reconciliation.gl_account_type || type,
          totals.debits,
          totals.credits
        )

      {cleared_balance, difference} = balances(reconciliation, net)

      {:ok,
       %{
         cleared_balance: cleared_balance,
         difference: difference,
         cleared_count: totals.cleared_count,
         total_count: totals.total_count
       }}
    end
  rescue
    UnresolvedCurrencyError -> {:error, :unresolved_currency}
  end

  def progress(_reconciliation, _account, _actor), do: {:error, :missing_gl_account}

  @doc "Returns the entries on a register page that can be cleared on this GL statement."
  def eligible_ids_on_page(%BankReconciliation{} = statement, entry_ids, actor) do
    query =
      statement_query(statement)
      |> Query.filter(id in ^entry_ids)
      |> Query.select([:id])

    with {:ok, entries} <- read_entries(statement, actor, query) do
      {:ok, MapSet.new(entries, & &1.id)}
    end
  end

  @doc "Visible register journals that appear as cleared in a completed GL statement's report."
  def previously_cleared_ids_on_page(_account, [], _actor), do: {:ok, MapSet.new()}

  def previously_cleared_ids_on_page(account, entry_ids, actor) do
    query =
      BankReconciliation
      |> Query.filter(
        status == "completed" and is_nil(bank_account_id) and
          (adjustment_je_id in ^entry_ids or intersects(reconciled_transaction_ids, ^entry_ids))
      )
      |> Query.select([
        :gl_account_id,
        :tenant_id,
        :bank_account_id,
        :status,
        :statement_start_date,
        :statement_end_date,
        :inserted_at,
        :completed_at,
        :reconciled_transaction_ids,
        :carried_forward_entry_ids,
        :adjustment_je_id
      ])

    with {:ok, statements} <-
           Banking.list_gl_reconciliations_for_account(account.id,
             tenant: account.tenant_id,
             actor: actor,
             authorize?: true,
             query: query
           ),
         {:ok, entries} <- previously_cleared_entries(statements, entry_ids, actor) do
      {:ok, MapSet.new(entries, & &1.id)}
    end
  end

  defp previously_cleared_entries([], _entry_ids, _actor), do: {:ok, []}

  defp previously_cleared_entries([first | _] = statements, entry_ids, actor) do
    # Legacy statements can retain IDs excluded from the report at completion.
    cleared =
      Enum.reduce(statements, false, fn statement, filter ->
        eligible = eligible_entry(statement)
        expr(^filter or (id in ^cleared_entry_ids(statement) and ^eligible))
      end)

    query =
      JournalEntry
      |> Query.filter(
        id in ^entry_ids and ^cleared and exists(lines, account_id == ^first.gl_account_id)
      )
      |> Query.select(:id)

    read_entries(first, actor, query)
  end

  defp validate_statement(tenant_id, actor, reconciliation) do
    cond do
      reconciliation.tenant_id != tenant_id or
          not Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") ->
        {:error, :forbidden}

      not is_nil(reconciliation.bank_account_id) ->
        {:error, :not_gl_reconciliation}

      is_nil(reconciliation.gl_account_id) ->
        {:error, :missing_gl_account}

      true ->
        :ok
    end
  end

  defp validate_balance_currency(%{statement_currency: code, functional_currency: code})
       when is_binary(code),
       do: :ok

  defp validate_balance_currency(_statement), do: {:error, :unresolved_currency}

  defp eligible_entry(reconciliation) do
    period =
      period_entry(
        reconciliation.statement_start_date,
        reconciliation.statement_end_date,
        completion_snapshot(reconciliation)
      )

    carried = carried_entry(reconciliation)
    expr(^period or ^carried)
  end

  defp carried_entry(statement) do
    late = recorded_after(statement.inserted_at)
    visible = visible_at_completion(completion_snapshot(statement))

    expr(
      (id in ^statement.carried_forward_entry_ids or ^late) and
        entry_date < ^statement.statement_start_date and
        status in [:posted, :pending_reversal, :reversed] and ^visible
    )
  end

  # A posted import can carry an old posted_at; a draft can be posted long after insertion.
  defp recorded_after(nil), do: false

  defp recorded_after(time),
    do: expr(inserted_at > ^time or (not is_nil(posted_at) and posted_at > ^time))

  @doc "Checks for postings between reading the opening and saving the draft in its create transaction."
  def verify_opening(statement, nil, _opts), do: {:ok, statement}

  def verify_opening(statement, read_at, opts) do
    after_read = recorded_after(read_at)
    after_open = recorded_after(statement.inserted_at)

    query =
      Query.filter(
        JournalEntry,
        entry_date < ^statement.statement_start_date and
          status in [:posted, :pending_reversal, :reversed] and
          ^after_read and not (^after_open) and
          exists(lines, account_id == ^statement.gl_account_id)
      )

    case Ash.exists(query, Keyword.put(opts, :tenant, statement.tenant_id)) do
      {:ok, false} ->
        {:ok, statement}

      {:ok, true} ->
        {:error,
         InvalidAttribute.exception(
           field: :statement_start_date,
           message:
             "An earlier posting changed while the statement was opening. Start again to refresh the opening."
         )}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp completion_snapshot(%{status: "completed", completed_at: %DateTime{} = time} = statement),
    do: {time, cleared_entry_ids(statement)}

  defp completion_snapshot(_statement), do: {nil, []}

  defp visible_at_completion({nil, _cleared_ids}), do: true

  defp visible_at_completion({time, cleared_ids}) do
    late = recorded_after(time)
    # The completion action can post its own journal immediately after stamping completed_at.
    expr(not (^late) or id in ^cleared_ids)
  end

  defp period_entry(start_date, end_date, snapshot) do
    visible = visible_at_completion(snapshot)
    in_period = expr(entry_date >= ^start_date and entry_date <= ^end_date and ^visible)
    posted_reversal = expr(status in [:posted, :pending_reversal, :reversed])
    posted = posted_entry(posted_reversal)
    unmatched = unmatched_reversal(start_date, end_date, snapshot)

    expr(
      ^in_period and ^posted and not exists(reversal_entries, ^posted_reversal and ^in_period) and
        (is_nil(reverses_entry_id) or ^unmatched)
    )
  end

  defp posted_entry(posted_reversal) do
    expr(
      status == :posted or
        (status in [:reversed, :pending_reversal] and exists(reversal_entries, ^posted_reversal)) or
        (status == :pending_reversal and exists(reversal_entries, status == :draft))
    )
  end

  # Each reversal offsets its parent. Pair legs from the start of this period's
  # visible chain: only its final journal can survive, and only at an odd length.
  # Walk parent IDs in the query so page filters and aggregates see the same journal.
  defp unmatched_reversal(start_date, end_date, {completed_at, cleared_ids}) do
    expr(
      fragment(
        """
        WITH RECURSIVE chain(id, parent_id) AS (
          SELECT ?, ?
          UNION
          SELECT parent.id, parent.reverses_entry_id
          FROM chain
          JOIN finance_journal_entries AS parent ON parent.id = chain.parent_id
          WHERE parent.tenant_id = ?
            AND parent.entry_date BETWEEN ? AND ?
            AND parent.status IN ('posted', 'pending_reversal', 'reversed')
            AND (GREATEST(parent.inserted_at, parent.posted_at) <= COALESCE(?, 'infinity'::timestamp)
                 OR parent.id = ANY(?))
        )
        SELECT count(*) % 2 = 1 FROM chain
        """,
        id,
        reverses_entry_id,
        tenant_id,
        type(^start_date, :date),
        type(^end_date, :date),
        type(^completed_at, :utc_datetime_usec),
        type(^cleared_ids, {:array, :uuid})
      )
    )
  end

  @doc "Returns the prior statement's outstanding entries and activity in any intervening gap."
  def outstanding_entry_ids_for_next(previous, next_start, actor) do
    prior = eligible_entry(previous)
    after_close = recorded_after(previous.completed_at)

    backdated =
      expr(
        ^after_close and entry_date <= ^previous.statement_end_date and
          status in [:posted, :pending_reversal, :reversed]
      )

    gap =
      period_entry(Date.add(previous.statement_end_date, 1), Date.add(next_start, -1), {nil, []})

    cleared_ids = cleared_entry_ids(previous)
    account_id = previous.gl_account_id

    query =
      JournalEntry
      |> Query.filter(
        (^prior or ^backdated or ^gap) and id not in ^cleared_ids and
          exists(lines, account_id == ^account_id)
      )
      |> Query.select(:id)
      |> Query.sort(:id)

    with {:ok, entries} <- read_entries(previous, actor, query) do
      {:ok, Enum.map(entries, & &1.id)}
    end
  end

  @doc "Pages earlier outstanding journal entries, summing this account's lines once per entry."
  def carried_entries(
        statement,
        %{id: id, tenant_id: tenant_id, type: type},
        actor,
        page,
        per_page
      )
      when id == statement.gl_account_id and tenant_id == statement.tenant_id and
             page > 0 and per_page > 0 do
    account_lines = Query.filter(JournalEntryLine, account_id == ^id)
    resolved_line = resolved_line_currency(statement.statement_currency)
    resolved_entry = resolved_entry_currency(statement.statement_currency)

    carried = carried_entry(statement)

    query =
      JournalEntry
      |> Query.filter(^carried and exists(lines, account_id == ^id))
      |> Query.select([:entry_date, :memo])
      |> Query.sort([:entry_date, :id])
      |> Query.limit(per_page + 1)
      |> Query.offset((page - 1) * per_page)
      |> Query.aggregate(:debits, :sum, :lines,
        field: :functional_debit_amount,
        query: account_lines
      )
      |> Query.aggregate(:credits, :sum, :lines,
        field: :functional_credit_amount,
        query: account_lines
      )
      |> Query.aggregate(:line_memo, :first, :lines,
        field: :memo,
        query: Query.sort(account_lines, [:line_number, :id])
      )
      |> Query.calculate(
        :currency_resolved?,
        :boolean,
        expr(^resolved_entry and not exists(lines, account_id == ^id and not (^resolved_line)))
      )

    with {:ok, entries} <- read_entries(statement, actor, query),
         :ok <- validate_balance_currency(statement) do
      {entries, rest} = Enum.split(entries, per_page)
      ensure_resolved!(statement, Enum.count(entries, &unresolved_currency?/1))

      {:ok,
       %{
         entries: Enum.map(entries, &carried_row(&1, statement.gl_account_type || type)),
         more?: rest != []
       }}
    end
  rescue
    UnresolvedCurrencyError -> {:error, :unresolved_currency}
  end

  defp carried_row(entry, type) do
    %{debits: debits, credits: credits, line_memo: memo} = entry.aggregates

    %{
      entry_id: entry.id,
      entry_date: entry.entry_date,
      entry_memo: entry.memo,
      line_memo: memo,
      amount: AccountBalance.calculate_balance(type, debits, credits)
    }
  end

  defp resolved_entry_currency(currency) do
    expr(
      functional_currency == ^currency and
        currency_conversion_status in [:complete, :not_required]
    )
  end

  defp resolved_line_currency(currency) do
    expr(
      not is_nil(functional_currency) and functional_currency == ^currency and
        (is_nil(debit_amount) or not is_nil(functional_debit_amount)) and
        (is_nil(credit_amount) or not is_nil(functional_credit_amount))
    )
  end

  defp progress_totals(reconciliation, actor) do
    account_id = reconciliation.gl_account_id
    entry = eligible_entry(reconciliation)

    query =
      Query.filter(JournalEntryLine, account_id == ^account_id and exists(journal_entry, ^entry))

    selected_ids = cleared_entry_ids(reconciliation)
    selected = Query.filter(JournalEntryLine, journal_entry_id in ^selected_ids)
    resolved_line = resolved_line_currency(reconciliation.statement_currency)
    resolved_entry = resolved_entry_currency(reconciliation.statement_currency)

    unresolved =
      Query.filter(
        JournalEntryLine,
        not (^resolved_line) or not exists(journal_entry, ^resolved_entry)
      )

    aggregates = [
      {:debits, :sum, field: :functional_debit_amount, query: selected},
      {:credits, :sum, field: :functional_credit_amount, query: selected},
      {:cleared_count, :count, field: :journal_entry_id, uniq?: true, query: selected},
      {:total_count, :count, field: :journal_entry_id, uniq?: true},
      {:unresolved_count, :count, field: :journal_entry_id, uniq?: true, query: unresolved}
    ]

    Ash.aggregate(query, aggregates,
      tenant: reconciliation.tenant_id,
      actor: actor,
      authorize?: true
    )
  end

  defp statement_query(reconciliation) do
    account_id = reconciliation.gl_account_id
    entry = eligible_entry(reconciliation)

    Query.filter(JournalEntry, ^entry and exists(lines, account_id == ^account_id))
  end

  defp statement_entries(reconciliation, actor) do
    query =
      reconciliation
      |> statement_query()
      |> Query.select([:entry_date, :memo])
      |> Query.calculate(
        :currency_resolved?,
        :boolean,
        resolved_entry_currency(reconciliation.statement_currency)
      )
      |> Query.sort([:entry_date, :inserted_at, :id])
      |> Query.load(lines: account_lines(reconciliation))

    with {:ok, entries} <- read_entries(reconciliation, actor, query) do
      unresolved_count =
        Enum.count(entries, fn entry ->
          unresolved_currency?(entry) or Enum.any?(entry.lines, &unresolved_currency?/1)
        end)

      ensure_resolved!(reconciliation, unresolved_count)

      {:ok, entries}
    end
  end

  defp read_entries(statement, actor, query) do
    with :ok <- validate_statement(statement.tenant_id, actor, statement) do
      Ledger.list_journal_entries(
        tenant: statement.tenant_id,
        actor: actor,
        authorize?: true,
        query: query
      )
    end
  end

  defp account_lines(%{gl_account_id: account_id, statement_currency: currency}) do
    JournalEntryLine
    |> Query.filter(account_id == ^account_id)
    |> Query.select([:memo, :functional_debit_amount, :functional_credit_amount])
    |> Query.calculate(:currency_resolved?, :boolean, resolved_line_currency(currency))
    |> Query.sort([:line_number, :id])
  end

  defp unresolved_currency?(record), do: record.calculations.currency_resolved? != true

  defp ensure_resolved!(reconciliation, count) do
    CurrencyResolution.ensure_resolved_count!(
      reconciliation.tenant_id,
      reconciliation.statement_start_date,
      reconciliation.statement_end_date,
      count
    )
  end

  defp statement_line(entry, line, account_type) do
    %{
      entry_id: entry.id,
      entry_date: entry.entry_date,
      entry_memo: entry.memo,
      line_memo: line.memo,
      amount:
        AccountBalance.calculate_balance(
          account_type,
          line.functional_debit_amount,
          line.functional_credit_amount
        )
    }
  end

  defp summarize(reconciliation, account_type, entries) do
    lines =
      for entry <- entries, line <- entry.lines, do: statement_line(entry, line, account_type)

    cleared_ids = MapSet.new(cleared_entry_ids(reconciliation))
    {cleared, outstanding} = Enum.split_with(lines, &MapSet.member?(cleared_ids, &1.entry_id))

    zero = Decimal.new(0)

    cleared_total = Enum.reduce(cleared, zero, &Decimal.add(&1.amount, &2))
    {cleared_balance, difference} = balances(reconciliation, cleared_total)

    %{
      cleared: cleared,
      outstanding: outstanding,
      cleared_total: cleared_total,
      opening: reconciliation.beginning_balance || zero,
      cleared_balance: cleared_balance,
      statement_balance: reconciliation.statement_ending_balance,
      difference: difference
    }
  end

  @doc "Journal entries cleared by a GL statement, including its adjustment."
  def cleared_entry_ids(reconciliation) do
    List.wrap(reconciliation.adjustment_je_id) ++
      (reconciliation.reconciled_transaction_ids || [])
  end

  defp balances(reconciliation, cleared_total) do
    balance = Decimal.add(reconciliation.beginning_balance || 0, cleared_total)
    {balance, Decimal.sub(reconciliation.statement_ending_balance, balance)}
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.AccountBalance do
  @moduledoc """
  Query helpers for account balances and transaction history.

  Provides functions to:
  - Calculate account balance as of a specific date
  - Retrieve transaction history with running balances
  - Support pagination for high-volume accounts
  """

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}
  alias Backfill.TenantContext

  # All statuses that appear in the GL (for display/listing)
  @gl_statuses [:posted, :pending_reversal, :reversed]
  # Reversed originals and their posted reversal entries both remain part of the
  # immutable GL; their entry dates determine when they net to zero.
  @active_gl_statuses @gl_statuses
  @default_page_size 50
  @max_page_size 200

  @doc """
  Calculate the balance for an account as of a specific date.

  Returns a map with:
  - `:account_id` - The account UUID
  - `:account_code` - The optional display account code
  - `:account_name` - The account name (if account exists)
  - `:account_type` - The account type (asset, liability, equity, revenue, expense)
  - `:debit_total` - Sum of all debits up to and including as_of_date
  - `:credit_total` - Sum of all credits up to and including as_of_date
  - `:balance` - Net balance (debit - credit for assets/expenses, credit - debit for others)
  - `:as_of_date` - The as-of date used

  ## Options
  - `:include_draft` - Include draft entries (default: false)

  Note: This legacy wrapper now expects an account UUID as its second argument and delegates
  to `balance_as_of_by_id/4`. Account codes are optional display metadata and are not used
  for lookup.
  """
  def balance_as_of(tenant_id, account_ref, %Date{} = as_of_date, opts \\ [])
      when is_binary(tenant_id) and is_binary(account_ref) do
    case cast_account_id(account_ref) do
      nil ->
        %{
          account_id: nil,
          account_code: nil,
          account_name: nil,
          account_type: nil,
          debit_total: Decimal.new(0),
          credit_total: Decimal.new(0),
          balance: Decimal.new(0),
          as_of_date: as_of_date
        }

      account_id ->
        balance_as_of_by_id(tenant_id, account_id, as_of_date, opts)
    end
  end

  @doc """
  Get transaction history for an account within a date range.

  Returns a map with:
  - `:account_id` - The account UUID
  - `:account_code` - The optional display account code
  - `:account_name` - The account name
  - `:account_type` - The account type
  - `:start_date` - Start of the date range
  - `:end_date` - End of the date range
  - `:opening_balance` - Balance as of start_date - 1
  - `:transactions` - List of transactions with running balances
  - `:closing_balance` - Balance as of end_date
  - `:total_count` - Total number of transactions (for pagination)
  - `:page` - Current page number
  - `:page_size` - Number of transactions per page

  Each transaction includes:
  - `:entry_id` - Journal entry ID
  - `:entry_number` - Journal entry number
  - `:entry_date` - Entry date
  - `:entry_memo` - Entry memo
  - `:entry_status` - Entry status (posted, draft, etc.)
  - `:line_memo` - Line memo
  - `:debit_amount` - Debit amount (or nil)
  - `:credit_amount` - Credit amount (or nil)
  - `:running_balance` - Balance after this transaction
  - `:source_version_id` - Link to canonical document version
  - `:canonical_document_id` - Link to source document (for navigation)

  ## Options
  - `:page` - Page number (default: 1)
  - `:page_size` - Items per page (default: 50, max: 200)
  - `:include_draft` - Include draft entries (default: false)

  Note: This legacy wrapper now expects an account UUID as its second argument and delegates
  to `transactions_by_id/5`. Account codes are optional display metadata and are not used
  for lookup.
  """
  def transactions(tenant_id, account_ref, %Date{} = start_date, %Date{} = end_date, opts \\ [])
      when is_binary(tenant_id) and is_binary(account_ref) do
    page_size = min(opts[:page_size] || @default_page_size, @max_page_size)

    case cast_account_id(account_ref) do
      nil ->
        %{
          account_id: nil,
          account_code: nil,
          account_name: nil,
          account_type: nil,
          start_date: start_date,
          end_date: end_date,
          opening_balance: Decimal.new(0),
          transactions: [],
          closing_balance: Decimal.new(0),
          total_count: 0,
          page: 1,
          page_size: page_size,
          total_pages: 0
        }

      account_id ->
        transactions_by_id(tenant_id, account_id, start_date, end_date, opts)
    end
  end

  @doc """
  Get period activity summary for an account.

  Returns debit/credit totals and net change for the period.

  Note: This legacy wrapper now expects an account UUID as its second argument and delegates
  to `period_activity_by_id/5`. Account codes are optional display metadata and are not used
  for lookup.
  """
  def period_activity(
        tenant_id,
        account_ref,
        %Date{} = start_date,
        %Date{} = end_date,
        opts \\ []
      )
      when is_binary(tenant_id) and is_binary(account_ref) do
    case cast_account_id(account_ref) do
      nil ->
        %{
          account_id: nil,
          account_code: nil,
          account_name: nil,
          account_type: nil,
          start_date: start_date,
          end_date: end_date,
          debit_total: Decimal.new(0),
          credit_total: Decimal.new(0),
          net_change: Decimal.new(0),
          transaction_count: 0
        }

      account_id ->
        period_activity_by_id(tenant_id, account_id, start_date, end_date, opts)
    end
  end

  @doc """
  Get period activity summary for an account by ID.

  Returns debit/credit totals and net change for the period.
  Preferred over period_activity/5 since account_code is optional.
  """
  def period_activity_by_id(
        tenant_id,
        account_id,
        %Date{} = start_date,
        %Date{} = end_date,
        opts \\ []
      )
      when is_binary(tenant_id) and is_binary(account_id) do
    TenantContext.with(tenant_id, fn ->
      CurrencyResolution.ensure_account_resolved!(tenant_id, account_id, start_date, end_date)

      statuses =
        if opts[:include_draft], do: [:draft | @active_gl_statuses], else: @active_gl_statuses

      query =
        from(l in JournalEntryLine,
          join: e in JournalEntry,
          on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
          join: a in Account,
          on: a.id == l.account_id,
          where: l.tenant_id == ^tenant_id,
          where: l.account_id == ^account_id,
          where: e.status in ^statuses,
          where: e.entry_date >= ^start_date,
          where: e.entry_date <= ^end_date,
          group_by: [l.account_id, a.code, a.name, a.type],
          select: %{
            account_id: l.account_id,
            account_code: a.code,
            account_name: a.name,
            account_type: a.type,
            debit_total: fragment("COALESCE(SUM(?), 0)", l.functional_debit_amount),
            credit_total: fragment("COALESCE(SUM(?), 0)", l.functional_credit_amount),
            transaction_count: count(l.id)
          }
        )

      case Repo.one(query) do
        nil ->
          account = get_account_info_by_id(tenant_id, account_id)

          %{
            account_id: account_id,
            account_code: account[:code],
            account_name: account[:name],
            account_type: account[:type],
            start_date: start_date,
            end_date: end_date,
            debit_total: Decimal.new(0),
            credit_total: Decimal.new(0),
            net_change: Decimal.new(0),
            transaction_count: 0
          }

        row ->
          debit_total = ensure_decimal(row.debit_total)
          credit_total = ensure_decimal(row.credit_total)
          net_change = calculate_balance(row.account_type, debit_total, credit_total)

          %{
            account_id: row.account_id,
            account_code: row.account_code,
            account_name: row.account_name,
            account_type: row.account_type,
            start_date: start_date,
            end_date: end_date,
            debit_total: debit_total,
            credit_total: credit_total,
            net_change: net_change,
            transaction_count: row.transaction_count
          }
      end
    end)
  end

  # ============================================================================
  # ID-based functions (preferred - account_code is optional)
  # ============================================================================

  @doc """
  Calculate the balance for an account by ID as of a specific date.
  Preferred over balance_as_of/4 since account_code is optional.
  """
  def balance_as_of_by_id(tenant_id, account_id, %Date{} = as_of_date, opts \\ [])
      when is_binary(tenant_id) and is_binary(account_id) do
    TenantContext.with(tenant_id, fn ->
      CurrencyResolution.ensure_account_resolved!(tenant_id, account_id, nil, as_of_date)

      statuses =
        if opts[:include_draft], do: [:draft | @active_gl_statuses], else: @active_gl_statuses

      query =
        from(l in JournalEntryLine,
          join: e in JournalEntry,
          on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
          join: a in Account,
          on: a.id == l.account_id,
          where: l.tenant_id == ^tenant_id,
          where: l.account_id == ^account_id,
          where: e.status in ^statuses,
          where: e.entry_date <= ^as_of_date,
          group_by: [l.account_id, a.name, a.type, a.code],
          select: %{
            account_id: l.account_id,
            account_code: a.code,
            account_name: a.name,
            account_type: a.type,
            debit_total: fragment("COALESCE(SUM(?), 0)", l.functional_debit_amount),
            credit_total: fragment("COALESCE(SUM(?), 0)", l.functional_credit_amount)
          }
        )

      case Repo.one(query) do
        nil ->
          account = get_account_info_by_id(tenant_id, account_id)

          %{
            account_id: account_id,
            account_code: account[:code],
            account_name: account[:name],
            account_type: account[:type],
            debit_total: Decimal.new(0),
            credit_total: Decimal.new(0),
            balance: Decimal.new(0),
            as_of_date: as_of_date
          }

        row ->
          debit_total = ensure_decimal(row.debit_total)
          credit_total = ensure_decimal(row.credit_total)
          balance = calculate_balance(row.account_type, debit_total, credit_total)

          %{
            account_id: row.account_id,
            account_code: row.account_code,
            account_name: row.account_name,
            account_type: row.account_type,
            debit_total: debit_total,
            credit_total: credit_total,
            balance: balance,
            as_of_date: as_of_date
          }
      end
    end)
  end

  @doc """
  Get paginated transaction history for an account by ID with running balances.
  Preferred over transactions/5 since account_code is optional.
  """
  def transactions_by_id(
        tenant_id,
        account_id,
        %Date{} = start_date,
        %Date{} = end_date,
        opts \\ []
      )
      when is_binary(tenant_id) and is_binary(account_id) do
    TenantContext.with(tenant_id, fn ->
      CurrencyResolution.ensure_account_resolved!(tenant_id, account_id, nil, end_date)

      page = max(1, opts[:page] || 1)
      page_size = min(opts[:page_size] || @default_page_size, @max_page_size)
      sort_order = opts[:sort_order] || :asc
      statuses = if opts[:include_draft], do: [:draft | @gl_statuses], else: @gl_statuses

      # Get account info
      account = get_account_info_by_id(tenant_id, account_id)
      account_type = account[:type]

      # Calculate opening balance (day before start_date)
      opening_date = Date.add(start_date, -1)
      opening = balance_as_of_by_id(tenant_id, account_id, opening_date, opts)
      opening_balance = opening.balance

      # Get total count for pagination
      total_count =
        count_transactions_by_id(tenant_id, account_id, start_date, end_date, statuses)

      # Get paginated transactions
      # When descending, use desc SQL ordering so page 1 gets the most recent rows
      sql_offset = (page - 1) * page_size

      order_clause =
        if sort_order == :desc do
          [
            desc: dynamic([l, e], e.entry_date),
            desc: dynamic([l, e], e.inserted_at),
            desc: dynamic([l, e], l.line_number)
          ]
        else
          [
            asc: dynamic([l, e], e.entry_date),
            asc: dynamic([l, e], e.inserted_at),
            asc: dynamic([l, e], l.line_number)
          ]
        end

      lines =
        from(l in JournalEntryLine,
          join: e in JournalEntry,
          on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
          left_join: cv in "canonical_versions",
          on: cv.id == e.canonical_document_version_id,
          where: l.tenant_id == ^tenant_id,
          where: l.account_id == ^account_id,
          where: e.status in ^statuses,
          where: e.entry_date >= ^start_date,
          where: e.entry_date <= ^end_date,
          order_by: ^order_clause,
          offset: ^sql_offset,
          limit: ^page_size,
          select: %{
            entry_id: e.id,
            entry_number: e.entry_number,
            entry_date: e.entry_date,
            entry_memo: e.memo,
            entry_status: e.status,
            reverses_entry_id: e.reverses_entry_id,
            line_memo: l.memo,
            debit_amount: l.functional_debit_amount,
            credit_amount: l.functional_credit_amount,
            transaction_currency: l.transaction_currency,
            transaction_debit_amount: l.transaction_debit_amount,
            transaction_credit_amount: l.transaction_credit_amount,
            functional_currency: l.functional_currency,
            functional_debit_amount: l.functional_debit_amount,
            functional_credit_amount: l.functional_credit_amount,
            source_version_id: l.source_version_id,
            canonical_document_id: e.canonical_document_id,
            document_type: cv.document_type
          }
        )
        |> Repo.all()

      # For running balance calculation, we always need chronological order.
      # When desc, sort fetched rows back to ascending, compute running balances,
      # then reverse for display.
      chronological_lines =
        if sort_order == :desc, do: Enum.reverse(lines), else: lines

      # Calculate the chronological offset (how many rows come before these
      # chronologically) so we can compute the correct starting balance.
      chrono_offset =
        if sort_order == :desc do
          max(0, total_count - page * page_size)
        else
          sql_offset
        end

      starting_balance =
        if chrono_offset == 0 do
          opening_balance
        else
          balance_before_page_by_id(
            tenant_id,
            account_id,
            account_type,
            opening_balance,
            start_date,
            end_date,
            chrono_offset,
            statuses
          )
        end

      transactions_with_running =
        add_running_balances(chronological_lines, account_type, starting_balance)

      # Reverse back to descending for display
      display_transactions =
        if sort_order == :desc,
          do: Enum.reverse(transactions_with_running),
          else: transactions_with_running

      # Closing balance = opening + net of ALL entries in the range.
      # Uses the same statuses as the transaction query for consistency.
      closing = balance_as_of_by_id(tenant_id, account_id, end_date, opts)

      %{
        account_id: account_id,
        account_code: account[:code],
        account_name: account[:name],
        account_type: account_type,
        start_date: start_date,
        end_date: end_date,
        opening_balance: opening_balance,
        transactions: display_transactions,
        closing_balance: closing.balance,
        total_count: total_count,
        page: page,
        page_size: page_size,
        total_pages: ceil(total_count / page_size)
      }
    end)
  end

  # Private helpers

  defp get_account_info_by_id(tenant_id, account_id) do
    query =
      from(a in Account,
        where: a.tenant_id == ^tenant_id,
        where: a.id == ^account_id,
        select: %{name: a.name, type: a.type, code: a.code}
      )

    Repo.one(query) || %{name: nil, type: nil, code: nil}
  end

  defp count_transactions_by_id(tenant_id, account_id, start_date, end_date, statuses) do
    from(l in JournalEntryLine,
      join: e in JournalEntry,
      on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
      where: l.tenant_id == ^tenant_id,
      where: l.account_id == ^account_id,
      where: e.status in ^statuses,
      where: e.entry_date >= ^start_date,
      where: e.entry_date <= ^end_date,
      select: count(l.id)
    )
    |> Repo.one() || 0
  end

  defp balance_before_page_by_id(
         tenant_id,
         account_id,
         account_type,
         opening_balance,
         start_date,
         end_date,
         offset,
         statuses
       ) do
    # Fetch all GL entries up to the page offset. Reversed originals and posted
    # reversal entries both affect the running balance on their entry dates.
    lines =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        where: l.tenant_id == ^tenant_id,
        where: l.account_id == ^account_id,
        where: e.status in ^statuses,
        where: e.entry_date >= ^start_date,
        where: e.entry_date <= ^end_date,
        order_by: [asc: e.entry_date, asc: e.inserted_at, asc: l.line_number],
        limit: ^offset,
        select: %{
          debit_amount: l.functional_debit_amount,
          credit_amount: l.functional_credit_amount,
          entry_status: e.status,
          reverses_entry_id: e.reverses_entry_id
        }
      )
      |> Repo.all()

    Enum.reduce(lines, opening_balance, fn line, acc ->
      debit = ensure_decimal(line.debit_amount)
      credit = ensure_decimal(line.credit_amount)
      change = calculate_balance(account_type, debit, credit)
      Decimal.add(acc, change)
    end)
  end

  defp cast_account_id(account_ref) do
    case Ecto.UUID.cast(account_ref) do
      {:ok, account_id} -> account_id
      :error -> nil
    end
  end

  defp add_running_balances(lines, account_type, starting_balance) do
    {transactions, _final} =
      Enum.map_reduce(lines, starting_balance, fn line, acc ->
        debit = ensure_decimal(line.debit_amount)
        credit = ensure_decimal(line.credit_amount)

        change = calculate_balance(account_type, debit, credit)
        new_balance = Decimal.add(acc, change)

        transaction =
          Map.merge(line, %{
            debit_amount: if(Decimal.gt?(debit, 0), do: debit, else: nil),
            credit_amount: if(Decimal.gt?(credit, 0), do: credit, else: nil),
            running_balance: new_balance
          })

        {transaction, new_balance}
      end)

    transactions
  end

  @doc "Whether debits increase this account type's normal balance."
  def debit_normal?(account_type), do: account_type in ["asset", "expense"]

  @doc "Returns the signed change to an account's normal balance."
  def calculate_balance(account_type, debit_total, credit_total) do
    if debit_normal?(account_type) do
      Decimal.sub(debit_total || 0, credit_total || 0)
    else
      Decimal.sub(credit_total || 0, debit_total || 0)
    end
  end

  defp ensure_decimal(%Decimal{} = decimal), do: decimal
  defp ensure_decimal(nil), do: Decimal.new(0)
  defp ensure_decimal(other), do: Decimal.new(other)
end

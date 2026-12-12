# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.AccountBalance do
  @moduledoc """
  Query helpers for account balances and transaction history.

  Provides functions to:
  - Calculate account balance as of a specific date
  - Retrieve transaction history with running balances
  - Support pagination for high-volume accounts
  """

  import Ecto.Query, only: [from: 1, from: 2, subquery: 1]

  alias Backfill.Csv.ExportFile
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Reports.DimensionFilter
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}
  alias Backfill.TenantContext

  # Both sides of a reversal affect the books on their respective entry dates.
  @gl_statuses [:posted, :pending_reversal, :reversed]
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

      statuses = balance_statuses(opts)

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
  Returns functional balances by UUID for a list of already authorized accounts.

  Accounts without activity have no key, so callers can distinguish them from a
  posted zero balance. An account with unresolved currency has a nil balance.
  """
  def balances_as_of(_tenant_id, [], _as_of_date), do: %{}

  def balances_as_of(tenant_id, accounts, %Date{} = as_of_date) when is_binary(tenant_id) do
    types = Map.new(accounts, &{&1.id, &1.type})

    query =
      from(e in JournalEntry,
        join: l in JournalEntryLine,
        on: l.journal_entry_id == e.id and l.tenant_id == ^tenant_id,
        where: e.tenant_id == ^tenant_id,
        where: l.account_id in ^Map.keys(types),
        where: e.status in ^@gl_statuses and e.entry_date <= ^as_of_date,
        group_by: l.account_id,
        select: %{
          account_id: l.account_id,
          debit_total: sum(l.functional_debit_amount),
          credit_total: sum(l.functional_credit_amount)
        },
        select_merge: ^%{unresolved_count: CurrencyResolution.unresolved_entry_count()}
      )

    Repo.with_tenant(tenant_id, fn ->
      Map.new(Repo.all(query), fn row ->
        type = Map.fetch!(types, row.account_id)
        {row.account_id, grouped_balance(tenant_id, as_of_date, type, row)}
      end)
    end)
  end

  defp grouped_balance(tenant_id, as_of_date, type, row) do
    CurrencyResolution.ensure_resolved_count!(tenant_id, nil, as_of_date, row.unresolved_count)
    calculate_balance(type, row.debit_total, row.credit_total)
  rescue
    UnresolvedCurrencyError -> nil
  end

  @doc """
  Calculate the balance for an account by ID as of a specific date.
  Preferred over balance_as_of/4 since account_code is optional.
  """
  def balance_as_of_by_id(tenant_id, account_id, %Date{} = as_of_date, opts \\ [])
      when is_binary(tenant_id) and is_binary(account_id) do
    TenantContext.with(tenant_id, fn ->
      CurrencyResolution.ensure_account_resolved!(
        tenant_id,
        account_id,
        nil,
        as_of_date,
        opts[:currency]
      )

      statuses = balance_statuses(opts)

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

      case Repo.one(DimensionFilter.apply_dimension_filter(query, opts[:dimensions])) do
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
  The register's status filter controls which lines appear on each page. Running
  and closing balances include posted activity across all pages and statuses.
  Pass `:include_draft` to include draft activity in the balances as well.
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
      page = max(1, opts[:page] || 1)
      page_size = min(opts[:page_size] || @default_page_size, @max_page_size)
      opening = balance_as_of_by_id(tenant_id, account_id, Date.add(start_date, -1), opts)
      closing = balance_as_of_by_id(tenant_id, account_id, end_date, opts)
      period = register_period_lines(tenant_id, account_id, start_date, end_date, opts)
      total_count = register_line_count(period, opts[:status_filter])
      visible = register_rows(period, opts)

      transactions =
        from(row in visible,
          offset: ^((page - 1) * page_size),
          limit: ^page_size
        )
        |> Repo.all()
        |> Enum.map(&register_transaction(&1, opening))

      %{
        account_id: account_id,
        account_code: opening.account_code,
        account_name: opening.account_name,
        account_type: opening.account_type,
        start_date: start_date,
        end_date: end_date,
        opening_balance: opening.balance,
        transactions: transactions,
        closing_balance: closing.balance,
        total_count: total_count,
        page: page,
        page_size: page_size,
        total_pages: ceil(total_count / page_size)
      }
    end)
  end

  @doc """
  Consume the full register inside one tenant snapshot. The stream has the same
  date, status, sort and book-balance semantics as the paged register.
  """
  def with_transaction_stream(tenant_id, account_id, start_date, end_date, opts, fun) do
    ExportFile.snapshot(tenant_id, fn ->
      opening = balance_as_of_by_id(tenant_id, account_id, Date.add(start_date, -1), opts)

      CurrencyResolution.ensure_account_resolved!(
        tenant_id,
        account_id,
        start_date,
        end_date,
        opts[:currency]
      )

      transactions =
        register_period_lines(tenant_id, account_id, start_date, end_date, opts)
        |> register_rows(opts)
        |> Repo.stream(max_rows: ExportFile.batch_size())
        |> Stream.map(&register_transaction(&1, opening))

      {:ok, fun.(transactions)}
    end)
  end

  defp register_rows(period_lines, opts) do
    book_statuses = balance_statuses(opts)
    sort_order = if opts[:sort_order] == :desc, do: :desc, else: :asc
    # Compute the book balance before applying the display filter or pagination.
    # A draft can be visible in the register without changing a posted balance.
    lines =
      from([l, e] in period_lines,
        left_join: cv in CanonicalVersion,
        on: cv.id == e.canonical_document_version_id and cv.tenant_id == e.tenant_id,
        windows: [
          chronological: [order_by: [e.entry_date, e.inserted_at, e.id, l.line_number, l.id]]
        ],
        select: %{
          position: over(row_number(), :chronological),
          entry_id: e.id,
          inserted_at: e.inserted_at,
          line_number: l.line_number,
          line_id: l.id,
          running_debits:
            over(
              filter(sum(l.functional_debit_amount), e.status in ^book_statuses),
              :chronological
            ),
          running_credits:
            over(
              filter(sum(l.functional_credit_amount), e.status in ^book_statuses),
              :chronological
            ),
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
          source_document_id: cv.document_id,
          document_type: cv.document_type
        }
      )

    visible = filter_register_lines(from(row in subquery(lines)), opts[:status_filter])

    if opts[:group_reversals] && opts[:status_filter] not in ["posted", "draft"] do
      order_reversal_pairs(visible, sort_order)
    else
      order =
        Enum.map(
          [:entry_date, :inserted_at, :entry_id, :line_number, :line_id],
          &{sort_order, &1}
        )

      from(row in visible, order_by: ^order)
    end
  end

  # Match the register's expanded single-line pairs, even when the two rows
  # fall in different cursor batches. Move only the reversal to its original's
  # position, leaving the balance calculated at each line's own posting date.
  defp order_reversal_pairs(visible, sort_order) do
    from(row in visible,
      windows: [pair: [partition_by: coalesce(row.reverses_entry_id, row.entry_id)]],
      order_by: [
        {^sort_order,
         fragment(
           "CASE WHEN ? THEN COALESCE(?, ?) ELSE ? END",
           not is_nil(row.reverses_entry_id) and row.entry_status in [:posted, :draft] and
             over(count(), :pair) == 2 and
             over(min(row.line_number), :pair) == over(max(row.line_number), :pair),
           over(
             filter(
               max(row.position),
               is_nil(row.reverses_entry_id) and
                 row.entry_status in [:reversed, :pending_reversal]
             ),
             :pair
           ),
           row.position,
           row.position
         )},
        desc: is_nil(row.reverses_entry_id)
      ]
    )
  end

  defp register_transaction(row, opening) do
    change = calculate_balance(opening.account_type, row.running_debits, row.running_credits)

    row
    |> Map.drop([:running_debits, :running_credits, :position, :inserted_at, :line_id])
    |> Map.merge(%{
      running_balance: Decimal.add(opening.balance, change),
      debit_amount: positive_amount(row.debit_amount),
      credit_amount: positive_amount(row.credit_amount)
    })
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

  defp balance_statuses(opts) do
    if opts[:include_draft], do: [:draft | @gl_statuses], else: @gl_statuses
  end

  defp register_period_lines(tenant_id, account_id, start_date, end_date, opts) do
    display_statuses =
      if opts[:status_filter] in ["", "draft"],
        do: [:draft | @gl_statuses],
        else: balance_statuses(opts)

    from(l in JournalEntryLine,
      join: e in JournalEntry,
      on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
      where: l.tenant_id == ^tenant_id and l.account_id == ^account_id,
      where: e.status in ^display_statuses,
      where: e.entry_date >= ^start_date and e.entry_date <= ^end_date
    )
    |> DimensionFilter.apply_dimension_filter(opts[:dimensions])
  end

  defp register_line_count(period_lines, status_filter) do
    # A window in the count subquery would keep PostgreSQL from pushing down the status filter.
    statuses =
      from([_line, e] in period_lines,
        select: %{entry_status: e.status, reverses_entry_id: e.reverses_entry_id}
      )

    statuses
    |> subquery()
    |> filter_register_lines(status_filter)
    |> Repo.aggregate(:count)
  end

  defp filter_register_lines(query, "posted"),
    do: from(row in query, where: row.entry_status == :posted and is_nil(row.reverses_entry_id))

  defp filter_register_lines(query, "reversed"),
    do:
      from(row in query,
        where: row.entry_status == :reversed or not is_nil(row.reverses_entry_id)
      )

  defp filter_register_lines(query, "draft"),
    do: from(row in query, where: row.entry_status == :draft)

  defp filter_register_lines(query, _), do: query

  defp positive_amount(nil), do: nil
  defp positive_amount(amount), do: if(Decimal.gt?(amount, 0), do: amount)

  defp cast_account_id(account_ref) do
    case Ecto.UUID.cast(account_ref) do
      {:ok, account_id} -> account_id
      :error -> nil
    end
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

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Dashboard.DashboardData do
  @moduledoc """
  Data aggregation for the financial dashboard.

  Call widget queries inside `Backfill.Repo.with_tenant/2`. Each dashboard
  loader and digest scopes the whole batch so raw Ecto reads share one checkout.

  Dashboard widgets include
  - Cash balance and trends
  - Cash flow (inflow/outflow)
  - Bank accounts with balances
  - Connector status
  - Invoices (AR) aging and overdue
  - Bills (AP) aging and overdue
  - Inbox task summary
  """

  import Ecto.Query

  require Ash.Query

  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Reports.{ApAging, ArAging, BalanceSheet, IncomeStatement}
  alias Backfill.Ledger.UnresolvedCurrencyError
  alias Backfill.Permissions
  alias Backfill.Repo

  alias Backfill.Resources.Finance.{
    Account,
    BankAccount,
    BankTransaction,
    Customer,
    Expense,
    Invoice,
    JournalEntry,
    JournalEntryLine,
    Payment,
    Vendor,
    VendorBill
  }

  alias Backfill.Finance.BankTransactionPostingService

  alias Backfill.Resources.{
    CanonicalVersion,
    ImportJob,
    TenantConnection
  }

  alias Backfill.Domains.Inbox
  alias Decimal

  @gl_statuses [:posted, :pending_reversal, :reversed]
  @invoice_document_types ["finance.invoice", "invoice"]

  # ============================================================================
  # Cash Balance
  # ============================================================================

  @doc """
  Returns the total cash balance from the general ledger.
  Calculates balance from journal entries on cash/bank accounts (by slot).
  """
  def total_cash_balance(tenant_id) do
    today = Date.utc_today()
    CurrencyResolution.ensure_resolved!(tenant_id, nil, today)

    query =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        join: a in Account,
        on: a.id == l.account_id,
        where: l.tenant_id == ^tenant_id,
        where: e.status in ^@gl_statuses,
        where: e.entry_date <= ^today,
        where: a.type == "asset",
        where: a.slot in ["cash", "bank"] or a.sub_type == "bank",
        where: a.active == true,
        select: %{
          debit_total: coalesce(sum(l.functional_debit_amount), 0),
          credit_total: coalesce(sum(l.functional_credit_amount), 0)
        }
      )

    case Repo.one(query) do
      nil ->
        Decimal.new("0.00")

      %{debit_total: debit, credit_total: credit} ->
        # Assets have normal debit balance: debits - credits
        debit = ensure_decimal(debit)
        credit = ensure_decimal(credit)
        Decimal.sub(debit, credit)
    end
  end

  defp ensure_decimal(%Decimal{} = decimal), do: decimal
  defp ensure_decimal(nil), do: Decimal.new(0)
  defp ensure_decimal(other), do: Decimal.new(other)

  @doc """
  Returns daily cash balance trend for the last N days.
  Uses journal entry history to calculate running balance.

  Returns a list of maps: %{date: Date, balance: Decimal}
  """
  def cash_balance_trend(tenant_id, days \\ 30) do
    end_date = Date.utc_today()
    start_date = Date.add(end_date, -days)

    # Get current total balance
    current_balance = total_cash_balance(tenant_id)

    # Get daily net changes from journal entries (working backwards)
    # For assets: net_change = debits - credits (positive means balance increased)
    daily_changes_query =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        join: a in Account,
        on: a.id == l.account_id,
        where: l.tenant_id == ^tenant_id,
        where: e.status in ^@gl_statuses,
        where: e.entry_date >= ^start_date,
        where: e.entry_date <= ^end_date,
        where: a.type == "asset",
        where: a.slot in ["cash", "bank"] or a.sub_type == "bank",
        where: a.active == true,
        group_by: e.entry_date,
        select: %{
          date: e.entry_date,
          net_change:
            fragment(
              "COALESCE(SUM(?), 0) - COALESCE(SUM(?), 0)",
              l.functional_debit_amount,
              l.functional_credit_amount
            )
        },
        order_by: [desc: e.entry_date]
      )

    daily_changes = Repo.all(daily_changes_query)

    changes_map =
      Enum.reduce(daily_changes, %{}, fn %{date: date, net_change: change}, acc ->
        Map.put(acc, date, ensure_decimal(change))
      end)

    # Generate all dates in range and calculate running balance
    dates = Date.range(start_date, end_date) |> Enum.to_list() |> Enum.reverse()

    {trend, _} =
      Enum.reduce(dates, {[], current_balance}, fn date, {acc, balance} ->
        change = Map.get(changes_map, date, Decimal.new("0"))
        # Subtract the change to get the balance at start of day
        prev_balance = Decimal.sub(balance, change)
        {[%{date: date, balance: balance} | acc], prev_balance}
      end)

    trend
  end

  # ============================================================================
  # Cash Flow
  # ============================================================================

  @doc """
  Returns cash flow (inflow/outflow) grouped by month from the general ledger.

  Inflow = debits to cash accounts (money received)
  Outflow = credits to cash accounts (money paid out)

  Returns a list of maps: %{period: "Jan 2025", inflow: Decimal, outflow: Decimal, net: Decimal}
  """
  def cash_flow_by_period(tenant_id, months \\ 6) do
    end_date = Date.utc_today()
    start_date = Date.add(end_date, -(months * 30))
    CurrencyResolution.ensure_resolved!(tenant_id, start_date, end_date)

    query =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        join: a in Account,
        on: a.id == l.account_id,
        where: l.tenant_id == ^tenant_id,
        where: e.status in ^@gl_statuses,
        where: e.entry_date >= ^start_date,
        where: e.entry_date <= ^end_date,
        where: a.type == "asset",
        where: a.slot in ["cash", "bank"] or a.sub_type == "bank",
        where: a.active == true,
        select: %{
          year: fragment("EXTRACT(YEAR FROM ?)::integer", e.entry_date),
          month: fragment("EXTRACT(MONTH FROM ?)::integer", e.entry_date),
          # Debits to cash = money coming in (inflow)
          inflow: coalesce(sum(l.functional_debit_amount), 0),
          # Credits to cash = money going out (outflow)
          outflow: coalesce(sum(l.functional_credit_amount), 0)
        },
        group_by: [
          fragment("EXTRACT(YEAR FROM ?)", e.entry_date),
          fragment("EXTRACT(MONTH FROM ?)", e.entry_date)
        ],
        order_by: [
          asc: fragment("EXTRACT(YEAR FROM ?)", e.entry_date),
          asc: fragment("EXTRACT(MONTH FROM ?)", e.entry_date)
        ]
      )

    Repo.all(query)
    |> Enum.map(fn row ->
      period = format_month_year(row.year, row.month)
      inflow = ensure_decimal(row.inflow)
      outflow = ensure_decimal(row.outflow)

      %{
        period: period,
        inflow: inflow,
        outflow: outflow,
        net: Decimal.sub(inflow, outflow)
      }
    end)
  end

  defp format_month_year(year, month) do
    year |> Date.new!(month, 1) |> Calendar.strftime("%b %Y")
  end

  # ============================================================================
  # Bank Accounts
  # ============================================================================

  @doc """
  Returns active feed accounts and bank/credit-card GL accounts visible to the caller.
  A ledger balance, when readable and available, takes precedence over the feed balance.
  """
  def bank_accounts_with_balances(tenant_id, actor) do
    feeds =
      if Permissions.permitted_in_tenant?(actor, tenant_id, "banking:read"),
        do: active_bank_accounts(tenant_id),
        else: []

    accounts =
      if Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read"),
        do: add_gl_balances(tenant_id, feeds, actor),
        else: feeds

    accounts
    |> Enum.map(&Map.delete(&1, :gl_account_id))
    |> Enum.sort_by(fn account -> {account.institution_name || "", account.name || ""} end)
  end

  defp active_bank_accounts(tenant_id) do
    Repo.all(
      from(ba in BankAccount,
        where: ba.tenant_id == ^tenant_id and ba.status == :active,
        select: %{
          id: ba.id,
          gl_account_id: ba.gl_account_id,
          institution_name: ba.institution_name,
          name: ba.name,
          mask: ba.mask,
          account_type: ba.account_type,
          current_balance: ba.current_balance,
          currency: ba.currency,
          last_import_at: ba.last_import_at,
          source: "bank_account"
        }
      )
    )
  end

  defp add_gl_balances(tenant_id, feeds, actor) do
    today = Date.utc_today()
    CurrencyResolution.ensure_resolved!(tenant_id, nil, today)

    functional_currency =
      Platform.get_tenant!(tenant_id, tenant: tenant_id, actor: actor).functional_currency

    linked_ids = feeds |> Enum.map(& &1.gl_account_id) |> Enum.reject(&is_nil/1)

    query =
      Account
      |> Ash.Query.filter(
        id in ^linked_ids or
          (active and (slot in ["bank", "credit_card"] or sub_type in ["bank", "credit_card"]))
      )
      |> Ash.Query.select([:id, :name, :type, :slot, :sub_type])

    gl_accounts = Ledger.list_canonical_accounts!(tenant: tenant_id, actor: actor, query: query)

    balances = batch_gl_balances(tenant_id, gl_accounts, today)

    enriched_feeds =
      Enum.map(feeds, fn feed ->
        case Map.fetch(balances, feed.gl_account_id) do
          {:ok, balance} -> %{feed | current_balance: balance, currency: functional_currency}
          :error -> feed
        end
      end)

    linked = MapSet.new(linked_ids)

    manual =
      for account <- gl_accounts, not MapSet.member?(linked, account.id) do
        %{
          id: account.id,
          institution_name: "Manual",
          name: account.name,
          mask: nil,
          account_type:
            if((account.sub_type || account.slot) == "credit_card",
              do: "credit_card",
              else: "checking"
            ),
          current_balance: Map.get(balances, account.id),
          currency: functional_currency,
          last_import_at: nil,
          source: "gl_account"
        }
      end

    enriched_feeds ++ manual
  rescue
    UnresolvedCurrencyError -> feeds
  end

  defp batch_gl_balances(_tenant_id, [], _as_of_date), do: %{}

  defp batch_gl_balances(tenant_id, gl_accounts, as_of_date) do
    type_map = Map.new(gl_accounts, &{&1.id, &1.type})
    gl_account_ids = Map.keys(type_map)

    query =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        where: l.tenant_id == ^tenant_id,
        where: l.account_id in ^gl_account_ids,
        where: e.status in ^@gl_statuses,
        where: e.entry_date <= ^as_of_date,
        group_by: l.account_id,
        select: %{
          account_id: l.account_id,
          debit_total: coalesce(sum(l.functional_debit_amount), 0),
          credit_total: coalesce(sum(l.functional_credit_amount), 0)
        }
      )

    Repo.all(query)
    |> Map.new(fn %{account_id: id, debit_total: debit, credit_total: credit} ->
      debit = ensure_decimal(debit)
      credit = ensure_decimal(credit)
      account_type = Map.get(type_map, id)

      balance =
        if account_type in ["asset", "expense"] do
          Decimal.sub(debit, credit)
        else
          Decimal.sub(credit, debit)
        end

      {id, balance}
    end)
  end

  # ============================================================================
  # Connectors
  # ============================================================================

  @doc """
  Returns connectors that need attention: enabled connections whose health
  status is failing or whose last successful sync is older than
  `staleness_hours` (default 24).
  """
  def unhealthy_connectors(tenant_id, staleness_hours \\ 24) do
    cutoff = DateTime.add(DateTime.utc_now(), -staleness_hours * 3600, :second)

    tenant_id
    |> connectors_with_status()
    |> Enum.filter(fn conn ->
      last_success_at = latest_datetime(conn.last_success_at, conn.last_import_completed_at)
      failing? = conn.health_status in [:degraded, :unhealthy, :setup_failed]

      never_synced_stale? =
        conn.health_status == :unknown and is_nil(last_success_at) and
          not is_nil(conn.inserted_at) and DateTime.compare(conn.inserted_at, cutoff) == :lt

      conn.enabled and
        (failing? or
           never_synced_stale? or
           (not is_nil(last_success_at) and DateTime.compare(last_success_at, cutoff) == :lt))
    end)
  end

  @doc """
  Returns canonical connection health and native import activity for a tenant.
  Excludes archived connections and first-party API and CSV pseudo-connections
  which are accessible via dedicated UI. Future scheduled occurrences do not
  count as active imports.
  """
  def connectors_with_status(tenant_id) do
    native_imports =
      from(job in ImportJob,
        where: job.tenant_id == ^tenant_id,
        where: fragment("?->>'source' = 'native_connector'", job.config),
        where: job.status in [:pending, :running, :paused, :completed],
        group_by: fragment("?->>'nativeConnectionId'", job.config),
        select: %{
          connection_id: fragment("?->>'nativeConnectionId'", job.config),
          last_completed_at: filter(max(job.completed_at), job.status == :completed),
          active_count: filter(count(job.id), job.status in [:pending, :running, :paused])
        }
      )

    query =
      from(tc in TenantConnection,
        left_join: imports in subquery(native_imports),
        on: imports.connection_id == type(tc.id, :string),
        where: tc.tenant_id == ^tenant_id,
        where: tc.connector not in ["api", "csv_upload", "csv_export"],
        where: fragment("COALESCE(?->>'nativeArchived', 'false') <> 'true'", tc.config),
        select: %{
          id: tc.id,
          connector: tc.connector,
          label: tc.label,
          enabled: tc.enabled,
          health_status: tc.health_status,
          inserted_at: tc.inserted_at,
          last_success_at: tc.last_success_at,
          last_failure_at: tc.last_failure_at,
          last_sync_error: tc.last_sync_error,
          last_import_completed_at: imports.last_completed_at,
          active_import_count: coalesce(imports.active_count, 0)
        },
        order_by: [asc: tc.label]
      )

    Repo.all(query)
  end

  defp latest_datetime(left, right) do
    left = to_datetime(left)
    right = to_datetime(right)

    case {left, right} do
      {nil, nil} ->
        nil

      {%DateTime{} = datetime, nil} ->
        datetime

      {nil, %DateTime{} = datetime} ->
        datetime

      {%DateTime{} = left, %DateTime{} = right} ->
        if DateTime.compare(left, right) == :lt, do: right, else: left
    end
  end

  defp to_datetime(nil), do: nil
  defp to_datetime(%DateTime{} = datetime), do: datetime

  defp to_datetime(%NaiveDateTime{} = datetime) do
    DateTime.from_naive!(datetime, "Etc/UTC")
  end

  # ============================================================================
  # Invoices (AR)
  # ============================================================================

  @doc """
  Returns invoice aging summary.
  """
  def invoice_summary(tenant_id) do
    report = ArAging.generate(tenant_id, Date.utc_today())
    invoices = Enum.flat_map(report.rows, & &1.invoices)

    %{
      total_count: length(invoices),
      total_amount: report.functional_total_outstanding,
      overdue_count: Enum.count(invoices, &(&1.days_outstanding > 0)),
      overdue_amount: report.functional_total_overdue,
      currency: report.functional_currency,
      totals_by_currency: report.totals_by_currency,
      functional_totals_complete?: report.functional_totals_complete?
    }
  end

  @doc """
  Returns recent overdue invoices.
  """
  def overdue_invoices(tenant_id, limit \\ 5) do
    today = Date.utc_today()

    invoices =
      from(i in Invoice,
        left_join: v in CanonicalVersion,
        on:
          v.tenant_id == i.tenant_id and v.document_id == i.id and v.latest == true and
            v.document_type in ^@invoice_document_types,
        where: i.tenant_id == ^tenant_id,
        where:
          i.approval_status == ^:approved and i.payment_status in ^[:unpaid, :partially_paid],
        select: %{
          id: i.id,
          document_number: i.document_number,
          customer_id: i.customer_id,
          total_amount: i.total_amount,
          currency: i.currency,
          document_date: i.document_date,
          due_date:
            fragment(
              "COALESCE(NULLIF(LEFT(?->>'due_at', 10), '')::date, ?, ?)",
              v.payload,
              v.effective_date,
              i.effective_date
            )
        }
      )

    query =
      from(i in subquery(invoices),
        where: i.due_date < ^today,
        order_by: [asc: i.due_date],
        limit: ^limit,
        select_merge: %{days_overdue: fragment("? - ?", ^today, i.due_date)}
      )

    Repo.all(query)
  end

  @doc """
  Returns the most recent invoices (any status) with customer names resolved,
  ordered by document date (falling back to record creation).
  """
  def recent_invoices(tenant_id, limit \\ 8) do
    query =
      from(i in Invoice,
        left_join: c in Customer,
        on: c.id == i.customer_id and c.tenant_id == i.tenant_id,
        where: i.tenant_id == ^tenant_id,
        select: %{
          id: i.id,
          document_number: i.document_number,
          customer_name: c.name,
          total_amount: i.total_amount,
          currency: i.currency,
          approval_status: i.approval_status,
          payment_status: i.payment_status,
          document_date: i.document_date,
          inserted_at: i.inserted_at
        },
        order_by: [
          desc: coalesce(i.document_date, fragment("?::date", i.inserted_at)),
          desc: i.inserted_at
        ],
        limit: ^limit
      )

    Repo.all(query)
  end

  @doc """
  Returns the most recent customer payments with customer names resolved,
  ordered by when the payment occurred (falling back to record creation).
  """
  def recent_payments(tenant_id, limit \\ 8) do
    query =
      from(p in Payment,
        left_join: c in Customer,
        on: c.id == p.customer_id and c.tenant_id == p.tenant_id,
        where: p.tenant_id == ^tenant_id,
        select: %{
          id: p.id,
          customer_name: c.name,
          amount: p.amount,
          currency: p.currency,
          status: p.status,
          payment_method: p.payment_method,
          occurred_at: coalesce(p.occurred_at, p.inserted_at)
        },
        order_by: [desc: coalesce(p.occurred_at, p.inserted_at)],
        limit: ^limit
      )

    Repo.all(query)
  end

  @doc """
  Returns the most recent vendor bills with vendor names resolved via the
  `Vendor.source_id` join (bill `vendor_id` is a source-system string).
  """
  def recent_bills(tenant_id, limit \\ 8) do
    query =
      from(b in VendorBill,
        left_join: v in Vendor,
        on: v.source_id == b.vendor_id and v.tenant_id == b.tenant_id,
        where: b.tenant_id == ^tenant_id,
        select: %{
          id: b.id,
          document_number: b.document_number,
          vendor_name: v.name,
          total_amount: b.total_amount,
          currency: b.currency,
          approval_status: b.approval_status,
          payment_status: b.payment_status,
          document_date: coalesce(b.document_date, b.bill_date),
          due_date: b.due_date,
          inserted_at: b.inserted_at
        },
        order_by: [
          desc: fragment("COALESCE(?, ?, ?::date)", b.document_date, b.bill_date, b.inserted_at),
          desc: b.inserted_at
        ],
        limit: ^limit
      )

    Repo.all(query)
  end

  # ============================================================================
  # Bills (AP)
  # ============================================================================

  @doc """
  Returns bill aging summary.
  """
  def bill_summary(tenant_id) do
    report = ApAging.generate(tenant_id, Date.utc_today())
    bills = Enum.flat_map(report.rows, & &1.bills)

    %{
      total_count: length(bills),
      total_amount: report.functional_total_outstanding,
      overdue_count: Enum.count(bills, &(&1.days_outstanding > 0)),
      overdue_amount: report.functional_total_overdue,
      currency: report.functional_currency,
      totals_by_currency: report.totals_by_currency,
      functional_totals_complete?: report.functional_totals_complete?
    }
  end

  @doc """
  Returns overdue bills.
  """
  def overdue_bills(tenant_id, limit \\ 5) do
    today = Date.utc_today()

    query =
      from(b in VendorBill,
        where: b.tenant_id == ^tenant_id,
        where:
          b.approval_status == ^:approved and b.payment_status in ^[:unpaid, :partially_paid],
        where: b.due_date < ^today,
        select: %{
          id: b.id,
          document_number: b.document_number,
          vendor_id: b.vendor_id,
          total_amount: b.total_amount,
          currency: b.currency,
          due_date: b.due_date,
          days_overdue: fragment("? - ?", ^today, b.due_date)
        },
        order_by: [asc: b.due_date],
        limit: ^limit
      )

    Repo.all(query)
  end

  # ============================================================================
  # Inbox Summary
  # ============================================================================

  @doc """
  Returns inbox task summary.
  """
  def inbox_summary(tenant_id) do
    case Inbox.count_open_tasks(tenant: tenant_id, authorize?: false) do
      {:ok, count} ->
        recent_tasks = if count > 0, do: load_recent_tasks(tenant_id), else: []
        %{open_count: count, recent_tasks: recent_tasks}

      _ ->
        %{open_count: 0, recent_tasks: []}
    end
  end

  defp load_recent_tasks(tenant_id) do
    case Inbox.list_open_tasks(tenant: tenant_id, authorize?: false) do
      {:ok, tasks} -> Enum.take(tasks, 10)
      _ -> []
    end
  end

  # ============================================================================
  # Pending Bank Transactions (action queue)
  # ============================================================================

  @doc """
  Returns the caller's most recent pending transactions and suggested GL account names.
  Includes the feed account name when the caller can read bank accounts.
  """
  def pending_bank_transactions(tenant_id, actor, limit \\ 5) do
    if Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") do
      rows =
        tenant_id
        |> pending_transactions_query(limit)
        |> with_bank_account_name(tenant_id, actor)
        |> Repo.all()

      attach_suggested_account_names(tenant_id, rows)
    else
      []
    end
  end

  defp pending_transactions_query(tenant_id, limit) do
    from(t in BankTransaction,
      where: t.tenant_id == ^tenant_id,
      where: t.status == ^:pending,
      select: %{
        id: t.id,
        bank_account_id: t.bank_account_id,
        bank_account_name: nil,
        description: t.description,
        merchant_name: t.merchant_name,
        amount: t.amount,
        currency: t.currency,
        posted_at: t.posted_at,
        transaction_type: t.transaction_type,
        category: t.category,
        expense_account_id: t.expense_account_id,
        revenue_account_id: t.revenue_account_id,
        transfer_account_id: t.transfer_account_id,
        vendor_id: t.vendor_id,
        customer_id: t.customer_id
      },
      order_by: [desc: t.posted_at],
      limit: ^limit
    )
  end

  defp with_bank_account_name(query, tenant_id, actor) do
    if Permissions.permitted_in_tenant?(actor, tenant_id, "banking:read") do
      from(t in query,
        left_join: ba in BankAccount,
        on: ba.id == t.bank_account_id and ba.tenant_id == t.tenant_id,
        select_merge: %{bank_account_name: ba.name}
      )
    else
      query
    end
  end

  defp attach_suggested_account_names(tenant_id, rows) do
    account_ids =
      rows
      |> Enum.map(&BankTransactionPostingService.suggested_account_id/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    names =
      if account_ids == [] do
        %{}
      else
        from(a in Account,
          where: a.tenant_id == ^tenant_id,
          where: a.id in ^account_ids,
          select: {a.id, a.name}
        )
        |> Repo.all()
        |> Map.new()
      end

    Enum.map(rows, fn row ->
      account_id = BankTransactionPostingService.suggested_account_id(row)
      Map.put(row, :suggested_account_name, account_id && Map.get(names, account_id))
    end)
  end

  # ============================================================================
  # Top Vendors
  # ============================================================================

  @doc """
  Returns vendor-and-currency spend over a trailing window, aggregated from
  vendor bills and expenses (journal entries don't carry vendor identity).

  Vendor names resolve via the `Vendor.source_id` join — `vendor_id` on these
  documents is a source-system string, not a Vendor UUID. Expenses fall back
  to their denormalized `vendor_name`, and unresolved rows show "Unassigned".

  Options: `:days` (default 90), `:limit` (default 8). When more vendors than
  `limit` have spend, an "Everything else" rollup row is appended so the list
  sums to total window spend in that currency. Each row carries `:share`, its
  fraction of the same-currency total. Unlike currencies are never combined.
  """
  def top_vendors(tenant_id, opts \\ []) do
    days = Keyword.get(opts, :days, 90)
    limit = Keyword.get(opts, :limit, 8)
    end_date = Date.utc_today()
    start_date = Date.add(end_date, -days)

    bill_rows =
      from(b in VendorBill,
        left_join: v in Vendor,
        on: v.source_id == b.vendor_id and v.tenant_id == b.tenant_id,
        where: b.tenant_id == ^tenant_id,
        where: not is_nil(b.vendor_id),
        where: b.approval_status not in ^[:rejected, :void],
        where: coalesce(b.document_date, b.bill_date) >= ^start_date,
        where: coalesce(b.document_date, b.bill_date) <= ^end_date,
        group_by: [b.vendor_id, v.id, v.name, b.currency],
        select: %{
          vendor_key: coalesce(fragment("?::text", v.id), b.vendor_id),
          vendor_uuid: v.id,
          vendor_name: v.name,
          currency: b.currency,
          total: coalesce(sum(b.total_amount), 0),
          count: count(b.id)
        }
      )
      |> Repo.all()

    expense_rows =
      from(e in Expense,
        left_join: v in Vendor,
        on: v.source_id == e.vendor_id and v.tenant_id == e.tenant_id,
        where: e.tenant_id == ^tenant_id,
        where: not is_nil(e.vendor_id) or not is_nil(e.vendor_name),
        where: e.approval_status not in ^[:rejected, :void],
        where: e.expense_date >= ^start_date,
        where: e.expense_date <= ^end_date,
        group_by: [e.vendor_id, e.vendor_name, v.id, v.name, e.currency],
        select: %{
          vendor_key: coalesce(fragment("?::text", v.id), coalesce(e.vendor_id, e.vendor_name)),
          vendor_uuid: v.id,
          vendor_name: coalesce(v.name, e.vendor_name),
          currency: e.currency,
          total: coalesce(sum(coalesce(e.total_amount, e.amount)), 0),
          count: count(e.id)
        }
      )
      |> Repo.all()

    (bill_rows ++ expense_rows)
    |> Enum.group_by(&{&1.vendor_key, &1.currency})
    |> Enum.map(fn {{_key, currency}, rows} ->
      named = Enum.find(rows, & &1.vendor_name) || hd(rows)

      %{
        vendor_uuid: named.vendor_uuid,
        vendor_name: named.vendor_name || "Unassigned",
        currency: currency,
        total: sum_decimals(Enum.map(rows, & &1.total)),
        count: rows |> Enum.map(& &1.count) |> Enum.sum(),
        rollup: false
      }
    end)
    |> Enum.filter(fn row -> Decimal.positive?(row.total) end)
    |> Enum.sort_by(& &1.total, {:desc, Decimal})
    |> with_vendor_shares(limit)
  end

  defp with_vendor_shares(rows, limit) do
    rows
    |> Enum.group_by(& &1.currency)
    |> Enum.sort_by(fn {currency, _rows} -> currency end)
    |> Enum.flat_map(fn {_currency, currency_rows} ->
      with_currency_vendor_shares(currency_rows, limit)
    end)
  end

  defp with_currency_vendor_shares(rows, limit) do
    grand_total = sum_decimals(Enum.map(rows, & &1.total))
    {top, rest} = Enum.split(rows, limit)

    rollup =
      if rest == [] do
        []
      else
        [
          %{
            vendor_uuid: nil,
            vendor_name: "Everything else",
            currency: hd(rows).currency,
            total: sum_decimals(Enum.map(rest, & &1.total)),
            count: rest |> Enum.map(& &1.count) |> Enum.sum(),
            rollup: true
          }
        ]
      end

    Enum.map(top ++ rollup, fn row ->
      Map.put(row, :share, share_of(row.total, grand_total))
    end)
  end

  defp share_of(amount, grand_total) do
    if Decimal.positive?(grand_total) do
      Decimal.div(amount, grand_total) |> Decimal.to_float()
    else
      0.0
    end
  end

  defp sum_decimals(values) do
    Enum.reduce(values, Decimal.new("0"), fn value, acc ->
      Decimal.add(acc, ensure_decimal(value))
    end)
  end

  # ============================================================================
  # Expenses by Category (for chart)
  # ============================================================================

  @doc """
  Returns expenses grouped by account from the general ledger.
  Uses journal entries on expense-type accounts.
  """
  def expenses_by_category(tenant_id, months \\ 1) do
    end_date = Date.utc_today()
    start_date = Date.add(end_date, -(months * 30))
    CurrencyResolution.ensure_resolved!(tenant_id, start_date, end_date)

    # Use journal entries on expense accounts
    # Expenses have normal debit balance, so we calculate debits - credits
    query =
      from(l in JournalEntryLine,
        join: e in JournalEntry,
        on: e.id == l.journal_entry_id and e.tenant_id == ^tenant_id,
        join: a in Account,
        on: a.id == l.account_id,
        where: l.tenant_id == ^tenant_id,
        where: e.status in ^@gl_statuses,
        where: e.entry_date >= ^start_date,
        where: e.entry_date <= ^end_date,
        where: a.type == "expense",
        where: a.active == true,
        group_by: [a.id, a.name],
        select: %{
          category: a.name,
          debit_total: coalesce(sum(l.functional_debit_amount), 0),
          credit_total: coalesce(sum(l.functional_credit_amount), 0)
        },
        order_by: [
          desc:
            fragment(
              "COALESCE(SUM(?), 0) - COALESCE(SUM(?), 0)",
              l.functional_debit_amount,
              l.functional_credit_amount
            )
        ]
      )

    Repo.all(query)
    |> Enum.map(fn row ->
      # Expenses have normal debit balance: debits - credits
      debit = ensure_decimal(row.debit_total)
      credit = ensure_decimal(row.credit_total)
      amount = Decimal.sub(debit, credit)

      %{
        category: row.category || "Uncategorized",
        amount: amount
      }
    end)
    # Only include positive expense amounts
    |> Enum.filter(fn row -> Decimal.positive?(row.amount) end)
  end

  # ============================================================================
  # Financial Reports Summary
  # ============================================================================

  @doc """
  Returns a summary P&L report for the current month.
  """
  def income_statement_summary(tenant_id) do
    today = Date.utc_today()
    start_date = Date.beginning_of_month(today)
    end_date = Date.end_of_month(today)

    try do
      report = IncomeStatement.generate(tenant_id, start_date, end_date)

      %{
        start_date: report.start_date,
        end_date: report.end_date,
        total_revenue: report.total_revenue,
        total_expenses: report.total_expenses,
        net_income: report.net_income,
        revenue_count: length(report.revenue),
        expense_count: length(report.expenses)
      }
    rescue
      error in Backfill.Ledger.UnresolvedCurrencyError ->
        reraise error, __STACKTRACE__

      _ ->
        %{
          start_date: start_date,
          end_date: end_date,
          total_revenue: Decimal.new("0"),
          total_expenses: Decimal.new("0"),
          net_income: Decimal.new("0"),
          revenue_count: 0,
          expense_count: 0
        }
    end
  end

  @doc """
  Returns a summary Balance Sheet as of today.
  """
  def balance_sheet_summary(tenant_id) do
    today = Date.utc_today()

    try do
      # Don't assert balanced - we want to show the data even if unbalanced
      report =
        BalanceSheet.generate(tenant_id, today, assert_balanced?: false)

      %{
        as_of_date: report.as_of_date,
        total_assets: report.total_assets,
        total_liabilities: report.total_liabilities,
        total_equity: report.total_equity,
        is_balanced: report.balanced?
      }
    rescue
      error in Backfill.Ledger.UnresolvedCurrencyError ->
        reraise error, __STACKTRACE__

      _ ->
        %{
          as_of_date: today,
          total_assets: Decimal.new("0"),
          total_liabilities: Decimal.new("0"),
          total_equity: Decimal.new("0"),
          is_balanced: true
        }
    end
  end
end

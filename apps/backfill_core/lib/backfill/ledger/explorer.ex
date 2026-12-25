# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Explorer do
  @moduledoc "Tenant-authorized reads for journal exploration, account registers and the trial balance."
  import Ecto.Query

  alias Backfill.Csv.ExportFile
  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.CurrencyResolution
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.Ledger.Reports.TrialBalance
  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.Finance.{JournalEntry, JournalEntryLine}

  def entries(tenant_id, actor, filters, page_size) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")

    Repo.with_tenant(tenant_id, fn ->
      base = entry_query(tenant_id, filters)

      entries =
        base
        |> limit(^page_size)
        |> offset(^((filters.page - 1) * page_size))
        |> Repo.all()
        |> load_lines(tenant_id, actor)

      {entries, Repo.aggregate(base, :count)}
    end)
  end

  @doc "Returns the ID of every entry matching the filters."
  def entry_ids(tenant_id, actor, filters) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")

    Repo.with_tenant(tenant_id, fn ->
      tenant_id |> entry_query(filters) |> select([e], e.id) |> Repo.all()
    end)
  end

  @doc "Consume all matching entries and their lines in bounded batches in one tenant snapshot."
  def with_entry_stream(tenant_id, actor, filters, fun) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")

    ExportFile.snapshot(tenant_id, fn ->
      size = ExportFile.batch_size()

      entries =
        tenant_id
        |> entry_query(filters)
        |> Repo.stream(max_rows: size)
        |> Stream.chunk_every(size)
        |> Stream.flat_map(&load_lines(&1, tenant_id, actor))

      {:ok, fun.(entries)}
    end)
  end

  defp entry_query(tenant_id, filters) do
    order = Enum.map([filters.sort_by, :inserted_at, :id], &{filters.sort_order, &1})

    JournalEntry
    |> where([e], e.tenant_id == ^tenant_id)
    |> apply_filters(filters)
    |> order_by(^order)
  end

  defp load_lines(entries, tenant_id, actor) do
    lines = Ash.Query.sort(JournalEntryLine, line_number: :asc, id: :asc)
    Ash.load!(entries, [lines: lines], tenant: tenant_id, actor: actor)
  end

  def entry(tenant_id, actor, id, load) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")

    case Ledger.read_one_journal_entry(id, tenant: tenant_id, actor: actor, load: load) do
      {:ok, entry} -> entry
      {:error, _reason} -> nil
    end
  end

  def trial_balance(tenant_id, actor, date, opts) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")
    TrialBalance.generate(tenant_id, date, opts)
  end

  def transactions(tenant_id, actor, account_id, start_date, end_date, opts) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")
    AccountBalance.transactions_by_id(tenant_id, account_id, start_date, end_date, opts)
  end

  def with_transaction_stream(tenant_id, actor, account_id, start_date, end_date, opts, fun) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")
    AccountBalance.with_transaction_stream(tenant_id, account_id, start_date, end_date, opts, fun)
  end

  def balance(tenant_id, actor, account_id, date, opts \\ []) do
    Permissions.authorize_tenant!(actor, tenant_id, "finance:read")
    AccountBalance.balance_as_of_by_id(tenant_id, account_id, date, opts)
  end

  @doc "Apply the Explorer filters to a tenant-scoped journal entry query."
  def apply_filters(query, filters) do
    from(e in query, as: :entry, where: e.status != :deleted)
    |> filter_by_date_from(filters.date_from)
    |> filter_by_date_to(filters.date_to)
    |> filter_by_account(filters.account_filter)
    |> filter_by_status(filters.status_filter)
    |> filter_by_import_job_id(filters[:import_job_id])
    |> filter_by_memo(filters[:search])
    |> filter_by_functional_currency(filters[:functional_currency])
    |> filter_by_transaction_currency(filters[:transaction_currency])
    |> filter_by_currency_status(filters[:currency_status])
  end

  defp filter_by_currency_status(query, "unresolved"),
    do: CurrencyResolution.filter_unresolved(query)

  defp filter_by_currency_status(query, _status), do: query

  defp filter_by_memo(query, search) when is_binary(search) and search != "" do
    where(query, [entry], ilike(entry.memo, ^"%#{search}%"))
  end

  defp filter_by_memo(query, _search), do: query

  defp filter_by_functional_currency(query, currency)
       when is_binary(currency) and currency != "" do
    where(query, [entry], entry.functional_currency == ^String.upcase(currency))
  end

  defp filter_by_functional_currency(query, _currency), do: query

  defp filter_by_transaction_currency(query, currency)
       when is_binary(currency) and currency != "" do
    filter_by_line(query, :transaction_currency, String.upcase(currency))
  end

  defp filter_by_transaction_currency(query, _currency), do: query

  defp filter_by_date_from(query, nil), do: query
  defp filter_by_date_from(query, ""), do: query

  defp filter_by_date_from(query, date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> where(query, [e], e.entry_date >= ^date)
      _ -> query
    end
  end

  defp filter_by_date_to(query, nil), do: query
  defp filter_by_date_to(query, ""), do: query

  defp filter_by_date_to(query, date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, date} -> where(query, [e], e.entry_date <= ^date)
      _ -> query
    end
  end

  defp filter_by_account(query, ""), do: query
  defp filter_by_account(query, nil), do: query

  defp filter_by_account(query, account_id) do
    case Ecto.UUID.cast(account_id) do
      {:ok, id} -> filter_by_line(query, :account_id, id)
      :error -> where(query, false)
    end
  end

  # Match the whole entry once, even when multiple lines meet a condition.
  defp filter_by_line(query, column, value) do
    matching_lines =
      from(l in JournalEntryLine,
        where: l.tenant_id == parent_as(:entry).tenant_id,
        where: l.journal_entry_id == parent_as(:entry).id,
        where: field(l, ^column) == ^value,
        select: 1
      )

    where(query, exists(matching_lines))
  end

  defp filter_by_status(query, ""), do: query
  defp filter_by_status(query, nil), do: query
  defp filter_by_status(query, status), do: where(query, [e], e.status == ^status)

  defp filter_by_import_job_id(query, nil), do: query
  defp filter_by_import_job_id(query, ""), do: query

  defp filter_by_import_job_id(query, id) do
    where(query, [e], fragment("?->>'import_job_id' = ?", e.metadata, ^id))
  end
end

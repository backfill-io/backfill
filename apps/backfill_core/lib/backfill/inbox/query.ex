# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbox.Query do
  @moduledoc """
  Pages the Finance Inbox across tasks and transactions needing attention.

  Status counts cover the whole authorized inbox. Category counts reflect the
  selected status, before search. Only the page and total use every filter.
  """
  import Ecto.Query

  alias Backfill.Domains.{Banking, Inbox}
  alias Backfill.Money.Currency
  alias Backfill.{Permissions, Repo}

  @categories %{
    transactions: [:uncategorized_transaction, :needs_account, :bank_amount_change],
    document_review: [:document_review],
    drafts: [:journal_entry_review, :payment_review, :invoice_import_review],
    errors: [:import_error, :policy_failure]
  }
  @statuses %{open: [:open, :in_progress], resolved: [:resolved], dismissed: [:dismissed]}

  @doc "Display currency used by the existing Finance Inbox transaction labels."
  def display_currency, do: "USD"

  def empty_page do
    %{
      items: [],
      page: 1,
      total_pages: 1,
      total_count: 0,
      counts_by_type: %{all: 0, transactions: 0, document_review: 0, drafts: 0, errors: 0},
      status_counts: %{all: 0, open: 0, resolved: 0, dismissed: 0}
    }
  end

  def page(tenant_id, actor, opts \\ []) do
    scope = [tenant: tenant_id, actor: actor, authorize?: true]
    surface = Keyword.get(opts, :surface, :web)

    # Ash prepares both action filters and actor policies before we combine
    # the projections. In particular, :needs_attention stays owned by Banking.
    with :ok <- authorize(tenant_id, actor),
         {:ok, %{query: tasks}} <- Ash.data_layer_query(Inbox.query_to_list_tasks(scope), scope),
         {:ok, %{query: transactions}} <-
           Ash.data_layer_query(
             Banking.query_to_list_bank_transactions_needing_attention(scope),
             scope
           ) do
      rows = union_all(task_rows(tasks), ^transaction_rows(transactions, surface))

      Repo.with_tenant(tenant_id, fn ->
        {:ok, read_page(subquery(rows), surface, opts)}
      end)
    end
  end

  defp authorize(tenant_id, %{is_system_admin: true}) when is_binary(tenant_id), do: :ok

  defp authorize(tenant_id, actor) do
    if Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read"),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp task_rows(query) do
    query
    |> exclude(:select)
    |> where([t], t.task_type != :uncategorized_transaction)
    |> select([t], %{
      id: t.id,
      source: fragment("'inbox_task'::text"),
      task_type: t.task_type,
      status: t.status,
      priority: t.priority,
      date: t.inserted_at,
      title: t.title,
      description: t.description,
      transaction_type: type(^nil, :string),
      origin: fragment("?->>'origin'", t.metadata),
      batch_id: fragment("?->>'batch_id'", t.metadata),
      workflow: fragment("?->>'workflow'", t.metadata),
      document_type: fragment("?->>'document_type'", t.metadata)
    })
  end

  defp transaction_rows(query, surface) do
    fallback = if surface == :assistant, do: "Bank transaction", else: "Uncategorized Transaction"

    query
    |> exclude(:select)
    |> select([t], %{
      id: t.id,
      source: fragment("'bank_transaction'::text"),
      task_type:
        fragment(
          "CASE WHEN coalesce(?, '') IN ('', 'other') THEN 'uncategorized_transaction' ELSE 'needs_account' END",
          t.transaction_type
        ),
      status: "open",
      priority:
        fragment(
          "CASE WHEN coalesce(?, '') IN ('', 'other') THEN 'high' ELSE 'normal' END",
          t.transaction_type
        ),
      date: t.posted_at,
      title: coalesce(t.merchant_name, coalesce(t.description, ^fallback))
    })
    |> select_merge(^%{description: transaction_description(surface)})
    |> select_merge([t], %{
      transaction_type: t.transaction_type,
      origin: type(^nil, :string),
      batch_id: type(^nil, :string),
      workflow: type(^nil, :string),
      document_type: type(^nil, :string)
    })
  end

  defp transaction_description(:assistant) do
    dynamic([t], fragment("concat(?, ' ', ?, ' · needs categorization')", t.currency, t.amount))
  end

  # Keep the existing USD label and half-even rounding for searches. For
  # other currencies preserve the amount and identify its actual unit.
  defp transaction_description(:web) do
    digits = Currency.exponent!(display_currency())
    scale = Integer.pow(10, digits)
    suffix = if digits > 0, do: "990." <> String.duplicate("0", digits), else: "990"

    dynamic(
      [t],
      fragment(
        """
        (CASE WHEN ? <> ? THEN concat(?, ' ', trim_scale(?))
         ELSE (CASE WHEN ? < 0 THEN '-$' ELSE '$' END) ||
        to_char(CASE WHEN mod(abs(?) * ?::int, 2) = 0.5 THEN trunc(abs(?), ?::int)
                     ELSE round(abs(?), ?::int) END,
                'FM' || repeat('999,', length(trunc(abs(?))::text) / 3) || ?) END) ||
        (CASE coalesce(?, '')
           WHEN '' THEN '' WHEN 'other' THEN ''
           WHEN 'credit_card_payment' THEN ' · CC Payment'
           WHEN 'credit_card_credit' THEN ' · CC Credit'
           ELSE ' · ' || initcap(replace(?, '_', ' '))
         END) || ' · Needs categorization'
        """,
        t.currency,
        ^display_currency(),
        t.currency,
        t.amount,
        t.amount,
        t.amount,
        ^scale,
        t.amount,
        ^digits,
        t.amount,
        ^digits,
        t.amount,
        ^suffix,
        t.transaction_type,
        t.transaction_type
      )
    )
  end

  defp read_page(rows, surface, opts) do
    status = Keyword.get(opts, :status, "open")
    statuses = statuses(status)

    matches =
      search(surface, opts[:search])
      |> filter_by(:status, statuses)
      |> filter_by(:task_type, types(opts[:category]))

    per_page = Keyword.get(opts, :per_page, 50)

    query =
      from(i in rows)
      |> where(^matches)
      |> sort(opts[:sort], status)
      |> order_by([i], asc: i.source, asc: i.id)
      |> limit(^per_page)

    if surface == :assistant and Keyword.get(opts, :page, 1) == 1 do
      assistant_results(query, per_page)
    else
      counts = counts(rows, statuses, matches)
      total_pages = max(1, div(counts.total_count + per_page - 1, per_page))
      page = opts |> Keyword.get(:page, 1) |> max(1) |> min(total_pages)
      items = query |> offset(^((page - 1) * per_page)) |> Repo.all() |> Enum.map(&add_source/1)
      %{counts | items: items, page: page, total_pages: total_pages}
    end
  end

  # Chat only uses the matching total and first page. Count over the
  # filtered rows before LIMIT and avoid computing badges for every category.
  defp assistant_results(query, per_page) do
    rows = query |> select([i], {i, over(count())}) |> Repo.all()

    case rows do
      [] ->
        empty_page()

      [{_, total} | _] ->
        items = Enum.map(rows, fn {item, _} -> add_source(item) end)

        %{
          empty_page()
          | items: items,
            total_count: total,
            total_pages: div(total + per_page - 1, per_page)
        }
    end
  end

  defp add_source(%{source: "bank_transaction"} = row), do: %{row | source: :bank_transaction}
  defp add_source(%{source: "inbox_task"} = row), do: %{row | source: :inbox_task}

  defp statuses("all"), do: :all
  defp statuses("resolved"), do: @statuses.resolved
  defp statuses("dismissed"), do: @statuses.dismissed
  defp statuses(_), do: @statuses.open

  defp types("transactions"), do: @categories.transactions
  defp types("document_review"), do: @categories.document_review
  defp types("drafts"), do: @categories.drafts
  defp types("errors"), do: @categories.errors
  defp types(_), do: :all

  defp filter_by(matches, _, :all), do: matches

  defp filter_by(matches, field, values),
    do: dynamic([i], field(i, ^field) in ^values and ^matches)

  defp search(_, text) when text in [nil, ""], do: dynamic(true)

  defp search(:assistant, text) do
    dynamic(
      [i],
      fragment("strpos(lower(concat(?, ' ', ?)), lower(?)) > 0", i.title, i.description, ^text)
    )
  end

  defp search(:web, text) do
    dynamic(
      [i],
      fragment("strpos(lower(?), lower(?)) > 0", i.title, ^text) or
        fragment("strpos(lower(?), lower(?)) > 0", i.description, ^text) or
        fragment("strpos(lower(?), lower(?)) > 0", i.batch_id, ^text)
    )
  end

  defp counts(rows, statuses, matches) do
    from(i in rows,
      group_by: [i.status, i.task_type],
      select: %{status: i.status, type: i.task_type, count: count()}
    )
    |> select_merge(^%{matching: dynamic(filter(count(), ^matches))})
    |> Repo.all()
    |> Enum.reduce(empty_page(), fn group, result ->
      type_counts =
        if statuses == :all or group.status in statuses do
          increment(result.counts_by_type, @categories, group.type, group.count)
        else
          result.counts_by_type
        end

      %{
        result
        | status_counts: increment(result.status_counts, @statuses, group.status, group.count),
          counts_by_type: type_counts,
          total_count: result.total_count + group.matching
      }
    end)
  end

  defp increment(counts, groups, value, count) do
    counts = %{counts | all: counts.all + count}

    case Enum.find(groups, fn {_key, values} -> value in values end) do
      {key, _} -> Map.update!(counts, key, &(&1 + count))
      nil -> counts
    end
  end

  defp sort(query, {"title", dir}, _) when dir in [:asc, :desc],
    do: order_by(query, [i], [{^dir, fragment("lower(?) COLLATE \"C\"", i.title)}])

  defp sort(query, {"type", dir}, _) when dir in [:asc, :desc],
    do: order_by(query, [i], [{^dir, fragment("? COLLATE \"C\"", i.task_type)}])

  defp sort(query, {"status", dir}, _) when dir in [:asc, :desc],
    do: order_by(query, [i], [{^dir, fragment("? COLLATE \"C\"", i.status)}])

  defp sort(query, {field, dir}, _) when is_binary(field) and dir in [:asc, :desc],
    do: order_by(query, [i], [{^dir, i.date}])

  defp sort(query, _, status) when status in ["resolved", "dismissed"],
    do: order_by(query, [i], desc: i.date)

  defp sort(query, _, _) do
    order_by(query, [i],
      asc: fragment("CASE ? WHEN 'high' THEN 0 WHEN 'low' THEN 2 ELSE 1 END", i.priority),
      asc: i.date
    )
  end
end

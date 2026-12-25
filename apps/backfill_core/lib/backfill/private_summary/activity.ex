# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PrivateSummary.Activity do
  @moduledoc "Narrow, tenant-scoped pages with result ordinals and no stable record IDs."

  import Ash.Query

  alias Backfill.PrivateSummary, as: Summary

  alias Backfill.Resources.Finance.{
    BankTransaction,
    Invoice,
    JournalEntry,
    JournalEntryLine,
    Payment
  }

  @resources %{
    bank: BankTransaction,
    invoices: Invoice,
    payments: Payment,
    journals: JournalEntry
  }

  def fetch(actor, client, resource, params) do
    with :ok <- Summary.authorize(actor, client, "finance:activity"),
         true <- is_map_key(@resources, resource),
         :ok <- Summary.only(params, ~w(start_date end_date page limit)),
         {:ok, first, last} <- Summary.range(params),
         {:ok, page} <- positive(Map.get(params, "page", "1")),
         {:ok, limit} when limit <= 200 <- positive(Map.get(params, "limit", "50")) do
      actor = %{actor | bookkeeping_operation: {:summary_activity, @resources[resource]}}
      opts = [actor: actor, tenant: actor.tenant.id, authorize?: true]
      read(resource, first, last, page, limit, opts)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid}
    end
  rescue
    _ in ArgumentError -> {:error, :unavailable}
  end

  defp positive(value) when is_binary(value) and byte_size(value) <= 16 do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, :invalid}
    end
  end

  defp positive(_), do: {:error, :invalid}

  defp read(resource, first, last, page, limit, opts) do
    start = (page - 1) * limit
    {query, coverage} = query(resource, first, last)
    count_query = unset(query, [:sort, :load])
    page_query = query |> offset(start) |> limit(limit)

    with {:ok, count} <- Ash.count(count_query, opts),
         {:ok, rows} <- Ash.read(page_query, opts) do
      data = Enum.with_index(rows, fn record, i -> Map.put(row(record), :row, start + i + 1) end)

      result = %{
        object: "list",
        resource: Atom.to_string(resource),
        start_date: Date.to_iso8601(first),
        end_date: Date.to_iso8601(last),
        pagination: %{
          page: page,
          limit: limit,
          total_count: count,
          has_more: start + length(rows) < count
        },
        data: data
      }

      {:ok, Map.merge(result, coverage)}
    else
      {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
      _ -> {:error, :unavailable}
    end
  end

  defp query(:invoices, first, last) do
    query =
      Invoice
      |> filter(document_date >= ^first and document_date <= ^last)
      |> sort(inserted_at: :desc, id: :desc)
      |> select([:document_date, :approval_status, :payment_status, :total_amount, :currency])

    {query, %{}}
  end

  defp query(:payments, first, last) do
    # Match the existing payments list's inclusive, whole-second cutoff.
    from = DateTime.new!(first, ~T[00:00:00], "Etc/UTC")
    through = DateTime.new!(last, ~T[23:59:59], "Etc/UTC")

    query =
      Payment
      |> filter(occurred_at >= ^from and occurred_at <= ^through)
      |> sort(inserted_at: :desc, id: :desc)
      |> select([:occurred_at, :status, :amount, :currency])

    {query, %{through_inclusive: DateTime.to_iso8601(through)}}
  end

  defp query(:bank, first, last) do
    from = DateTime.new!(first, ~T[00:00:00], "Etc/UTC")
    through = DateTime.new!(last, ~T[23:59:59.999999], "Etc/UTC")

    query =
      BankTransaction
      |> filter(status == :pending and posted_at >= ^from and posted_at <= ^through)
      |> sort(posted_at: :desc, id: :desc)
      |> select([:posted_at, :status, :amount, :currency])

    {query, %{status: "pending"}}
  end

  defp query(:journals, first, last) do
    lines =
      select(JournalEntryLine, [
        :journal_entry_id,
        :functional_currency,
        :functional_debit_amount,
        :functional_credit_amount
      ])

    query =
      JournalEntry
      |> filter(entry_date >= ^first and entry_date <= ^last)
      |> sort(inserted_at: :desc, id: :desc)
      |> select([:entry_date, :status, :functional_currency, :currency_conversion_status])
      |> load(lines: lines)

    {query, %{}}
  end

  defp row(%Invoice{} = invoice)
       when invoice.approval_status in [:draft, :pending_approval, :approved, :rejected, :void] and
              invoice.payment_status in [nil, :unpaid, :partially_paid, :paid, :uncollectible] do
    %{
      date: Date.to_iso8601(invoice.document_date),
      approval_status: invoice.approval_status,
      payment_status: invoice.payment_status,
      currency: Summary.currency(invoice.currency),
      amount: Summary.amount(invoice.total_amount)
    }
  end

  defp row(%BankTransaction{status: :pending} = txn), do: cash_row(txn, txn.posted_at)

  defp row(%Payment{status: status} = payment)
       when status in [:pending, :completed, :failed, :refunded, :void],
       do: cash_row(payment, payment.occurred_at)

  defp row(%JournalEntry{status: status} = entry)
       when status in [:draft, :posted, :pending_reversal, :reversed, :superseded, :deleted] do
    Map.merge(%{date: Date.to_iso8601(entry.entry_date), status: status}, totals(entry))
  end

  defp row(_), do: raise(ArgumentError, "Invalid activity status")

  defp cash_row(record, time) do
    %{
      date: Date.to_iso8601(DateTime.to_date(time)),
      status: record.status,
      currency: Summary.currency(record.currency),
      amount: Summary.amount(record.amount)
    }
  end

  defp totals(%{currency_conversion_status: state, lines: [_ | _] = lines} = entry)
       when state in [:complete, :not_required] do
    if Enum.all?(lines, &valued?(&1, entry.functional_currency)) do
      %{
        available: true,
        functional_currency: Summary.currency(entry.functional_currency),
        debits: sum(lines, :functional_debit_amount),
        credits: sum(lines, :functional_credit_amount)
      }
    else
      %{available: false}
    end
  end

  defp totals(_), do: %{available: false}

  defp valued?(line, currency) do
    line.functional_currency == currency and is_binary(currency) and
      (not is_nil(line.functional_debit_amount) or not is_nil(line.functional_credit_amount))
  end

  defp sum(lines, field) do
    lines
    |> Enum.reduce(Decimal.new(0), fn line, total ->
      Decimal.add(total, Map.fetch!(line, field) || 0)
    end)
    |> Summary.amount()
  end
end

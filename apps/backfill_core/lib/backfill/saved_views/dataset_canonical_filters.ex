# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetCanonicalFilters do
  @moduledoc false

  alias Backfill.Contracts.Canonical.CreditMemoStatus
  alias Backfill.Ledger.Explorer

  import Backfill.SavedViews.DatasetFilters, only: [filter_value: 2, maybe_filter_source: 3]
  import Ecto.Query

  @payment_statuses ~w(paid unpaid partially_paid uncollectible)a
  @approval_statuses ~w(draft pending_approval approved rejected void)a
  @expense_approval_statuses ~w(draft pending_approval approved rejected void)

  def apply_document_filters(query, filters) do
    query
    |> maybe_filter_document_search(filters, "search")
    |> maybe_filter_document_type(filters, "subtype_filter")
    |> maybe_filter_status(filters, "status_filter")
    |> maybe_filter_document_date_from(filters, "date_from")
    |> maybe_filter_document_date_to(filters, "date_to")
  end

  def apply_ledger_entry_filters(query, filters) do
    query
    |> maybe_filter_ledger_search(filters, "search")
    |> Explorer.apply_filters(%{
      date_from: filter_value(filters, ["date_from", "from"]),
      date_to: filter_value(filters, ["date_to", "to"]),
      account_filter: filter_value(filters, ["account_filter", "account"]),
      status_filter: filter_value(filters, ["status_filter", "status"]),
      import_job_id: filters["import_job_id"]
    })
    |> maybe_filter_ledger_functional_currency(filters)
    |> maybe_filter_ledger_transaction_currency(filters)
  end

  def apply_invoice_filters(query, filters) do
    query
    |> maybe_filter_number_or_source_id(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_payment_or_approval_status(filters)
    |> filter_date_from(:document_date, filter_value(filters, ["from", "date_from"]))
    |> filter_date_to(:document_date, filter_value(filters, ["to", "date_to"]))
    |> maybe_filter_customer(filters)
    |> maybe_filter_import_job(filters)
  end

  def apply_credit_memo_filters(query, filters) do
    query
    |> maybe_filter_number_or_source_id(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_credit_memo_status(filters)
    |> maybe_filter_credit_memo_date_from(filters)
    |> maybe_filter_credit_memo_date_to(filters)
  end

  def apply_payment_filters(query, filters) do
    query
    |> maybe_filter_payment_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_payment_status(filters)
    |> maybe_filter_payment_date_from(filters)
    |> maybe_filter_payment_date_to(filters)
    |> maybe_filter_customer(filters)
    |> maybe_filter_import_job(filters)
  end

  def apply_refund_receipt_filters(query, filters) do
    query
    |> maybe_filter_refund_receipt_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_refund_receipt_status(filters)
    |> maybe_filter_refund_receipt_date_from(filters)
    |> maybe_filter_refund_receipt_date_to(filters)
  end

  def apply_bill_payment_filters(query, filters) do
    query
    |> maybe_filter_bill_payment_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_bill_payment_status(filters)
    |> filter_date_from(:payment_date, filter_value(filters, ["from", "date_from"]))
    |> filter_date_to(:payment_date, filter_value(filters, ["to", "date_to"]))
  end

  def apply_transfer_filters(query, filters) do
    query
    |> maybe_filter_transfer_search(filters)
    |> maybe_filter_transfer_from_account(filters)
    |> maybe_filter_transfer_to_account(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_transfer_status(filters)
    |> filter_date_from(:transfer_date, filter_value(filters, ["from", "date_from"]))
    |> filter_date_to(:transfer_date, filter_value(filters, ["to", "date_to"]))
  end

  def apply_deposit_filters(query, filters) do
    query
    |> maybe_filter_deposit_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_deposit_status(filters)
    |> filter_date_from(:deposit_date, filter_value(filters, ["from", "date_from"]))
    |> filter_date_to(:deposit_date, filter_value(filters, ["to", "date_to"]))
  end

  def apply_sales_receipt_filters(query, filters) do
    query
    |> maybe_filter_sales_receipt_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_sales_receipt_status(filters)
    |> maybe_filter_sales_receipt_category(filters)
    |> filter_date_from(:receipt_date, filter_value(filters, ["from", "date_from"]))
    |> filter_date_to(:receipt_date, filter_value(filters, ["to", "date_to"]))
  end

  def apply_vendor_bill_filters(query, filters) do
    query
    |> maybe_filter_vendor_bill_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_payment_or_approval_status(filters)
    |> filter_date_from(:bill_date, filter_value(filters, ["from", "date_from"]))
    |> filter_date_to(:bill_date, filter_value(filters, ["to", "date_to"]))
  end

  def apply_expense_filters(query, filters) do
    query
    |> maybe_filter_expense_search(filters)
    |> maybe_filter_source(filters, ["source", "source_filter"])
    |> maybe_filter_expense_status(filters)
    |> maybe_filter_expense_category(filters)
    |> filter_date_from(:expense_date, filter_value(filters, ["from", "date_from"]))
    |> filter_date_to(:expense_date, filter_value(filters, ["to", "date_to"]))
  end

  defp maybe_filter_document_search(query, filters, key) do
    case Map.get(filters, key) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.document_type, ^"%#{search}%") or ilike(r.subtype, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_ledger_search(query, filters, key) do
    case Map.get(filters, key) do
      nil -> query
      "" -> query
      search -> where(query, [r], ilike(r.memo, ^"%#{search}%"))
    end
  end

  defp maybe_filter_ledger_functional_currency(query, filters) do
    case filter_value(filters, ["functional_currency", "functional_currency_filter"]) do
      currency when is_binary(currency) and currency != "" ->
        where(query, [entry], entry.functional_currency == ^String.upcase(currency))

      _currency ->
        query
    end
  end

  defp maybe_filter_ledger_transaction_currency(query, filters) do
    case filter_value(filters, ["transaction_currency", "currency_filter"]) do
      currency when is_binary(currency) and currency != "" ->
        currency = String.upcase(currency)

        where(
          query,
          [entry],
          fragment(
            "EXISTS (SELECT 1 FROM finance_journal_entry_lines AS line WHERE line.journal_entry_id = ? AND line.tenant_id = ? AND line.transaction_currency = ?)",
            entry.id,
            entry.tenant_id,
            ^currency
          )
        )

      _currency ->
        query
    end
  end

  defp maybe_filter_customer(query, filters) do
    case filter_value(filters, ["customer_id", "customer_filter"]) do
      nil ->
        query

      id ->
        case Ecto.UUID.cast(id) do
          {:ok, uuid} -> where(query, [r], r.customer_id == ^uuid)
          :error -> where(query, false)
        end
    end
  end

  defp maybe_filter_import_job(query, filters) do
    case filters["import_job_id"] do
      value when value in [nil, ""] -> query
      id -> where(query, [r], fragment("?->>'import_job_id' = ?", r.metadata, ^id))
    end
  end

  defp maybe_filter_payment_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.source_id, ^"%#{search}%") or ilike(r.invoice_id, ^"%#{search}%") or
            ilike(fragment("?::text", r.customer_id), ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_payment_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_payment_status(status) do
          nil -> query
          status_atom -> where(query, [r], r.status == ^status_atom)
        end
    end
  end

  defp maybe_filter_bill_payment_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.source_id, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.payment_number), ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.bill_id), ^"%#{search}%") or
            ilike(r.vendor_id, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_refund_receipt_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.document_number, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.reason), ^"%#{search}%") or
            ilike(r.source_id, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_refund_receipt_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_existing_atom(status) do
          nil -> query
          status_atom -> where(query, [r], r.status == ^status_atom)
        end
    end
  end

  defp maybe_filter_refund_receipt_date_from(query, filters) do
    case filter_value(filters, ["date_from", "from"]) do
      nil ->
        query

      "" ->
        query

      value ->
        case Date.from_iso8601(value) do
          {:ok, date} ->
            day_start = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
            where(query, [r], r.refund_date >= ^day_start)

          _ ->
            query
        end
    end
  end

  defp maybe_filter_refund_receipt_date_to(query, filters) do
    case filter_value(filters, ["date_to", "to"]) do
      nil ->
        query

      "" ->
        query

      value ->
        case Date.from_iso8601(value) do
          {:ok, date} ->
            day_end = DateTime.new!(date, ~T[23:59:59], "Etc/UTC")
            where(query, [r], r.refund_date <= ^day_end)

          _ ->
            query
        end
    end
  end

  defp maybe_filter_bill_payment_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_bill_payment_status(status) do
          nil -> query
          status_atom -> where(query, [r], r.status == ^status_atom)
        end
    end
  end

  defp maybe_filter_deposit_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.source_id, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.document_number), ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_deposit_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_deposit_status(status) do
          nil -> query
          status_atom -> where(query, [r], r.status == ^status_atom)
        end
    end
  end

  defp maybe_filter_transfer_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.source_id, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.transfer_number), ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.memo), ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_transfer_from_account(query, filters) do
    case filter_value(filters, ["from_acct", "from_account_id"]) do
      nil -> query
      "" -> query
      account_id -> where(query, [r], r.from_account_id == ^account_id)
    end
  end

  defp maybe_filter_transfer_to_account(query, filters) do
    case filter_value(filters, ["to_acct", "to_account_id"]) do
      nil -> query
      "" -> query
      account_id -> where(query, [r], r.to_account_id == ^account_id)
    end
  end

  defp maybe_filter_transfer_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_transfer_status(status) do
          nil -> query
          status_atom -> where(query, [r], r.status == ^status_atom)
        end
    end
  end

  defp maybe_filter_sales_receipt_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.source_id, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.document_number), ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.customer_name), ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.description), ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_sales_receipt_status(query, filters) do
    case filter_value(filters, ["status", "approval_status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        case parse_sales_receipt_status(status) do
          nil -> query
          status_atom -> where(query, [r], r.approval_status == ^status_atom)
        end
    end
  end

  defp maybe_filter_sales_receipt_category(query, filters) do
    case filter_value(filters, ["category", "category_filter"]) do
      nil ->
        query

      "" ->
        query

      category ->
        where(query, [r], r.category == ^category)
    end
  end

  defp maybe_filter_number_or_source_id(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.document_number, ^"%#{search}%") or ilike(r.source_id, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_credit_memo_status(query, filters) do
    case filter_value(filters, ["status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        apply_credit_memo_status_filter(query, status)
    end
  end

  defp apply_credit_memo_status_filter(query, status) do
    cond do
      CreditMemoStatus.approval_filter?(status) ->
        apply_credit_memo_approval_status_filter(query, status)

      CreditMemoStatus.application_filter?(status) ->
        apply_credit_memo_application_status_filter(query, status)

      true ->
        query
    end
  end

  defp apply_credit_memo_approval_status_filter(query, status) do
    case CreditMemoStatus.parse_approval_status(status) do
      nil -> query
      status_atom -> where(query, [r], r.approval_status == ^status_atom)
    end
  end

  defp apply_credit_memo_application_status_filter(query, status) do
    case CreditMemoStatus.parse_application_status(status) do
      nil ->
        query

      status_atom ->
        where(
          query,
          [r],
          r.approval_status == ^:approved and r.application_status == ^status_atom
        )
    end
  end

  defp maybe_filter_vendor_bill_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.document_number, ^"%#{search}%") or ilike(r.source_id, ^"%#{search}%") or
            ilike(r.vendor_id, ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_payment_or_approval_status(query, filters) do
    case parse_existing_atom(filter_value(filters, ["status", "status_filter"])) do
      status when status in @payment_statuses -> where(query, [r], r.payment_status == ^status)
      status when status in @approval_statuses -> where(query, [r], r.approval_status == ^status)
      _ -> query
    end
  end

  defp maybe_filter_expense_search(query, filters) do
    case filter_value(filters, ["q", "search"]) do
      nil ->
        query

      "" ->
        query

      search ->
        where(
          query,
          [r],
          ilike(r.source_id, ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.vendor_name), ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.description), ^"%#{search}%") or
            ilike(fragment("coalesce(?, '')", r.category), ^"%#{search}%")
        )
    end
  end

  defp maybe_filter_expense_status(query, filters) do
    case filter_value(filters, ["status", "approval_status", "status_filter"]) do
      nil ->
        query

      "" ->
        query

      status ->
        if status in @expense_approval_statuses do
          status_atom = String.to_existing_atom(status)
          where(query, [r], r.approval_status == ^status_atom)
        else
          query
        end
    end
  end

  defp maybe_filter_expense_category(query, filters) do
    case filter_value(filters, ["category", "category_filter"]) do
      nil -> query
      "" -> query
      category -> where(query, [r], r.category == ^category)
    end
  end

  defp maybe_filter_document_type(query, filters, key) do
    case Map.get(filters, key) do
      nil -> query
      "" -> query
      subtype -> where(query, [r], r.subtype == ^subtype)
    end
  end

  defp maybe_filter_document_date_from(query, filters, key) do
    case Map.get(filters, key) do
      nil ->
        query

      "" ->
        query

      date_str ->
        case Date.from_iso8601(date_str) do
          {:ok, date} -> where(query, [r], r.document_date >= ^date)
          _ -> query
        end
    end
  end

  defp maybe_filter_document_date_to(query, filters, key) do
    case Map.get(filters, key) do
      nil ->
        query

      "" ->
        query

      date_str ->
        case Date.from_iso8601(date_str) do
          {:ok, date} -> where(query, [r], r.document_date <= ^date)
          _ -> query
        end
    end
  end

  defp maybe_filter_status(query, filters, key) when is_binary(key) do
    case Map.get(filters, key) do
      nil -> query
      "" -> query
      status -> where(query, [r], r.status == ^status)
    end
  end

  defp maybe_filter_status(query, filters, keys) when is_list(keys) do
    case filter_value(filters, keys) do
      nil -> query
      "" -> query
      status -> where(query, [r], r.status == ^status)
    end
  end

  defp maybe_filter_payment_date_from(query, filters) do
    case filter_value(filters, ["from", "date_from"]) do
      nil ->
        query

      "" ->
        query

      date_str ->
        case Date.from_iso8601(date_str) do
          {:ok, date} ->
            datetime = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
            where(query, [r], coalesce(r.occurred_at, r.inserted_at) >= ^datetime)

          _ ->
            query
        end
    end
  end

  defp maybe_filter_payment_date_to(query, filters) do
    case filter_value(filters, ["to", "date_to"]) do
      nil ->
        query

      "" ->
        query

      date_str ->
        case Date.from_iso8601(date_str) do
          {:ok, date} ->
            next_day = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")
            where(query, [r], coalesce(r.occurred_at, r.inserted_at) < ^next_day)

          _ ->
            query
        end
    end
  end

  defp maybe_filter_credit_memo_date_from(query, filters) do
    case filter_value(filters, ["date_from"]) do
      nil ->
        query

      "" ->
        query

      date_str ->
        case Date.from_iso8601(date_str) do
          {:ok, date} ->
            datetime = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
            where(query, [r], coalesce(r.issued_at, r.inserted_at) >= ^datetime)

          _ ->
            query
        end
    end
  end

  defp maybe_filter_credit_memo_date_to(query, filters) do
    case filter_value(filters, ["date_to"]) do
      nil ->
        query

      "" ->
        query

      date_str ->
        case Date.from_iso8601(date_str) do
          {:ok, date} ->
            datetime = DateTime.new!(date, ~T[23:59:59], "Etc/UTC")
            where(query, [r], coalesce(r.issued_at, r.inserted_at) <= ^datetime)

          _ ->
            query
        end
    end
  end

  defp parse_payment_status("pending"), do: :pending
  defp parse_payment_status("completed"), do: :completed
  defp parse_payment_status("failed"), do: :failed
  defp parse_payment_status("refunded"), do: :refunded
  defp parse_payment_status("void"), do: :void
  defp parse_payment_status(_), do: nil

  defp parse_bill_payment_status("pending"), do: :pending
  defp parse_bill_payment_status("completed"), do: :completed
  defp parse_bill_payment_status("void"), do: :void
  defp parse_bill_payment_status(_), do: nil

  defp parse_transfer_status("draft"), do: :draft
  defp parse_transfer_status("approved"), do: :approved
  defp parse_transfer_status("void"), do: :void
  defp parse_transfer_status(_), do: nil

  defp parse_deposit_status("pending"), do: :pending
  defp parse_deposit_status("deposited"), do: :deposited
  defp parse_deposit_status("void"), do: :void
  defp parse_deposit_status(_), do: nil

  defp parse_sales_receipt_status("closed"), do: :approved
  defp parse_sales_receipt_status("approved"), do: :approved
  defp parse_sales_receipt_status("pending"), do: :pending_approval
  defp parse_sales_receipt_status("pending_approval"), do: :pending_approval
  defp parse_sales_receipt_status("draft"), do: :draft
  defp parse_sales_receipt_status("rejected"), do: :rejected
  defp parse_sales_receipt_status("void"), do: :void
  defp parse_sales_receipt_status(_), do: nil

  defp parse_existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  defp parse_existing_atom(_value), do: nil

  defp filter_date_from(query, field, value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> where(query, [r], field(r, ^field) >= ^date)
      _ -> query
    end
  end

  defp filter_date_from(query, _field, _value), do: query

  defp filter_date_to(query, field, value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> where(query, [r], field(r, ^field) <= ^date)
      _ -> query
    end
  end

  defp filter_date_to(query, _field, _value), do: query
end

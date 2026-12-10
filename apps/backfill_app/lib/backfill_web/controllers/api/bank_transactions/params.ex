# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BankTransactions.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias BackfillWeb.Api.ControllerHelpers, as: H

  @statuses ~w(pending posted reconciled excluded)
  @sort_fields %{
    "amount" => :amount,
    "created_at" => :inserted_at,
    "posted_at" => :posted_at,
    "status" => :status
  }

  def parse_index(params) do
    with {:ok, limit} <- parse_limit(params["limit"], 50, 200),
         {:ok, page} <- parse_page(params["page"], 1),
         {:ok, status} <- parse_status(params["status"]),
         {:ok, start_date} <- parse_datetime_param(params["start_date"], :start_date),
         {:ok, end_date} <- parse_datetime_param(params["end_date"], :end_date),
         {:ok, sort} <- H.sort_param(params, @sort_fields, posted_at: :desc) do
      {:ok,
       %{
         limit: limit,
         page: page,
         offset: (page - 1) * limit,
         status: status,
         start_date: start_date,
         end_date: end_date,
         sort: sort
       }}
    end
  end

  def parse_pending(params) do
    with {:ok, limit} <- parse_limit(params["limit"], 50, 200),
         {:ok, page} <- parse_page(params["page"], 1),
         {:ok, sort} <- H.sort_param(params, @sort_fields, posted_at: :desc) do
      {:ok, %{limit: limit, page: page, offset: (page - 1) * limit, sort: sort}}
    end
  end

  def categorization_attrs(params) do
    attrs = %{}

    attrs = maybe_put(attrs, :transaction_type, params["transaction_type"])
    attrs = maybe_put(attrs, :category, params["category"])
    attrs = maybe_put(attrs, :customer_id, params["customer_id"])
    attrs = maybe_put(attrs, :vendor_id, params["vendor_id"])

    attrs =
      attrs
      |> maybe_put(:expense_account_id, params["expense_account_id"])
      |> maybe_put(:revenue_account_id, params["revenue_account_id"])
      |> maybe_put(:transfer_account_id, params["transfer_account_id"])

    {:ok, attrs}
  end

  def lifecycle_error(%Ash.Error.Invalid{} = error) do
    errors = H.format_ash_error(error)

    case Map.fetch(errors, :status) do
      {:ok, message} -> {:error, {:conflict, message}}
      :error -> {:error, {:invalid_payload, errors}}
    end
  end

  def lifecycle_error(:bank_transaction_successor_reconcile_requires_posted),
    do: {:error, {:conflict, "can only reconcile posted bank transactions"}}

  def lifecycle_error(:bank_transaction_successor_unreconcile_requires_reconciled),
    do: {:error, {:conflict, "can only unreconcile reconciled bank transactions"}}

  def lifecycle_error(:bank_transaction_successor_reconciliation_invalid),
    do:
      {:error,
       {:conflict, "cannot undo a selection held by a completed statement or multiple statements"}}

  def lifecycle_error(:bank_transaction_successor_not_posted),
    do: {:error, {:conflict, "bank transaction is not posted"}}

  def lifecycle_error(error), do: {:error, {:server_error, inspect(error)}}

  defp parse_datetime(date_str) when is_binary(date_str) do
    case DateTime.from_iso8601(date_str) do
      {:ok, dt, _} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(date_str) do
          {:ok, date} -> {:ok, DateTime.new!(date, ~T[00:00:00], "Etc/UTC")}
          error -> error
        end
    end
  end

  defp parse_datetime(_), do: {:error, :invalid}

  defp parse_datetime_param(nil, _field), do: {:ok, nil}

  defp parse_datetime_param(value, field) do
    case parse_datetime(value) do
      {:ok, datetime} ->
        {:ok, datetime}

      _ ->
        {:error, {:invalid_payload, %{field => "invalid date format, expected ISO 8601"}}}
    end
  end

  defp parse_status(nil), do: {:ok, nil}

  defp parse_status(status) when status in @statuses do
    {:ok, String.to_existing_atom(status)}
  end

  defp parse_status(_status) do
    {:error, {:invalid_payload, %{status: "must be one of #{Enum.join(@statuses, ", ")}"}}}
  end

  defp parse_limit(nil, default, _max), do: {:ok, default}

  defp parse_limit(val, _default, max) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> validate_int(int, "limit", min: 1, max: max)
      _ -> {:error, {:invalid_payload, %{limit: "must be an integer"}}}
    end
  end

  defp parse_limit(val, _default, max) when is_integer(val) do
    validate_int(val, "limit", min: 1, max: max)
  end

  defp parse_limit(_val, _default, _max),
    do: {:error, {:invalid_payload, %{limit: "must be an integer"}}}

  defp parse_page(nil, default), do: {:ok, default}

  defp parse_page(val, _default) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} -> validate_int(int, "page", min: 1)
      _ -> {:error, {:invalid_payload, %{page: "must be an integer"}}}
    end
  end

  defp parse_page(val, _default) when is_integer(val), do: validate_int(val, "page", min: 1)

  defp parse_page(_val, _default), do: {:error, {:invalid_payload, %{page: "must be an integer"}}}

  defp validate_int(value, field, opts) do
    min = Keyword.fetch!(opts, :min)
    max = Keyword.get(opts, :max)

    cond do
      value < min ->
        {:error, {:invalid_payload, %{field => "must be greater than or equal to #{min}"}}}

      max && value > max ->
        {:error, {:invalid_payload, %{field => "must be less than or equal to #{max}"}}}

      true ->
        {:ok, value}
    end
  end
end

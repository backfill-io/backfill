# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Connectors.Csv.Exports do
  @moduledoc "Streaming CSV exports for journal entries and account register transactions."

  alias Backfill.Csv.ExportFile

  # Standard FP&A dimension columns included in CSV exports
  @dimension_columns ~w(class location project cost_center region segment channel)

  @doc """
  Default export filename used by `export_journal_entries!/3`.
  """
  def file_name_for_export_id(export_id) when is_binary(export_id) do
    "journal_entries_export_#{export_id}.csv"
  end

  @doc """
  Returns candidate file paths for a given export id.

  Intended for download endpoints so we can support both a configured base dir
  and the fallback default dir.
  """
  def file_paths_for_export_id(tenant_id, export_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(export_id) do
    file_name = Keyword.get(opts, :file_name) || file_name_for_export_id(export_id)

    Enum.map(ExportFile.base_dirs(opts), &Path.join([&1, tenant_id, file_name]))
  end

  @doc """
  Returns the first existing export file path, or `nil` if none exist yet.
  """
  def find_existing_file_path(tenant_id, export_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(export_id) do
    tenant_id
    |> file_paths_for_export_id(export_id, opts)
    |> Enum.find(&File.exists?/1)
  end

  @doc """
  Exports one row per journal line. Set :include_empty_entries? to also emit
  entry fields for journals with no lines, leaving the line columns empty.

  Returns `{export_id, file_path, count}`. With `:skip_empty?` enabled, an empty
  stream returns `:empty` without publishing a file.
  """
  def export_journal_entries!(tenant, entries, opts \\ []) do
    id = Ecto.UUID.generate()
    name = opts[:file_name] || file_name_for_export_id(id)
    include_empty? = Keyword.get(opts, :include_empty_entries?, false)
    groups = Stream.map(entries, &entry_rows(&1, include_empty?))

    write_export!(tenant, id, name, csv_headers(), groups, opts)
  end

  @doc """
  Exports register transactions with their running balances.
  Returns `{export_id, file_path, count}`. With `:skip_empty?` enabled, an empty
  stream returns `:empty` without publishing a file.
  """
  def export_account_register!(tenant, transactions, opts \\ []) do
    id = Ecto.UUID.generate()
    name = opts[:file_name] || "account_register_export_#{id}.csv"

    currency =
      opts[:functional_currency] ||
        case tenant do
          %{functional_currency: currency} -> currency
          _ -> nil
        end

    groups = Stream.map(transactions, &[format_register_row(&1, currency)])

    write_export!(tenant, id, name, register_csv_headers(), groups, opts)
  end

  defp write_export!(tenant, id, name, headers, groups, opts) do
    case ExportFile.write_groups!(resolve_tenant_id(tenant), name, headers, groups, opts) do
      :empty -> :empty
      {path, count} -> {id, path, count}
    end
  end

  defp register_csv_headers do
    [
      "date",
      "entry_number",
      "memo",
      "status",
      "debit_amount",
      "credit_amount",
      "running_balance",
      "transaction_currency",
      "functional_currency",
      "functional_debit_amount",
      "functional_credit_amount",
      "functional_running_balance"
    ]
  end

  defp format_register_row(txn, functional_currency) do
    [
      txn.entry_date,
      txn.entry_number,
      first_present(txn, [:line_memo, :entry_memo], ""),
      txn.entry_status,
      first_present(txn, [:transaction_debit_amount, :debit_amount]),
      first_present(txn, [:transaction_credit_amount, :credit_amount]),
      txn.running_balance,
      Map.get(txn, :transaction_currency),
      functional_currency,
      first_present(txn, [:functional_debit_amount, :debit_amount]),
      first_present(txn, [:functional_credit_amount, :credit_amount]),
      txn.running_balance
    ]
  end

  defp first_present(map, keys, default \\ nil) do
    Enum.find_value(keys, default, &Map.get(map, &1))
  end

  defp resolve_tenant_id(%{id: id}) when is_binary(id), do: id
  defp resolve_tenant_id(id) when is_binary(id), do: id

  defp entry_rows(%{lines: lines} = entry, true) when lines in [nil, []],
    do: [format_csv_row(entry, %{})]

  defp entry_rows(entry, _include_empty?),
    do: Stream.map(entry.lines || [], &format_csv_row(entry, &1))

  defp csv_headers do
    base_headers = [
      "entry_date",
      "memo",
      "account_code",
      "debit_amount",
      "credit_amount",
      "currency",
      "functional_currency",
      "primary_transaction_currency",
      "currency_schema_version",
      "currency_conversion_status",
      "transaction_currency",
      "transaction_debit_amount",
      "transaction_credit_amount",
      "line_functional_currency",
      "functional_debit_amount",
      "functional_credit_amount",
      "exchange_rate",
      "exchange_rate_date",
      "exchange_rate_source",
      "valuation_basis",
      "description"
    ]

    base_headers ++ @dimension_columns
  end

  defp format_csv_row(entry, line) do
    dimensions = extract_line_dimensions(line)

    base_values = [
      line_value(entry, :entry_date),
      line_value(entry, :memo),
      line_value(line, :account_code),
      line_value(line, :debit_amount),
      line_value(line, :credit_amount),
      line_value(entry, :currency),
      line_value(entry, :functional_currency),
      line_value(entry, :primary_transaction_currency),
      line_value(entry, :currency_schema_version),
      line_value(entry, :currency_conversion_status),
      line_value(line, :transaction_currency),
      line_value(line, :transaction_debit_amount),
      line_value(line, :transaction_credit_amount),
      line_value(line, :functional_currency),
      line_value(line, :functional_debit_amount),
      line_value(line, :functional_credit_amount),
      line_value(line, :exchange_rate),
      line_value(line, :exchange_rate_date),
      line_value(line, :exchange_rate_source),
      line_value(line, :valuation_basis),
      line_value(line, :memo)
    ]

    base_values ++ Enum.map(@dimension_columns, &Map.get(dimensions, &1))
  end

  defp extract_line_dimensions(line) do
    case Map.get(line, :dimensions) || Map.get(line, "dimensions") do
      dims when is_map(dims) -> dims
      _ -> %{}
    end
  end

  defp line_value(value, field), do: Map.get(value, field) || Map.get(value, to_string(field))
end

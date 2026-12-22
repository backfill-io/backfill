# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Csv.ExportFile do
  @moduledoc """
  Writes one header and an enumerable of CSV rows to a private staging file.
  Publishes only after the query, all writes and the file close have succeeded.
  """

  alias Backfill.{Csv, Repo, StoragePath}

  @default_base_dir "/tmp/exports"
  @batch_size 500

  def batch_size, do: @batch_size

  def base_dirs(opts) do
    [
      opts[:base_dir],
      Application.get_env(:backfill_core, :csv_export_base_dir) ||
        System.get_env("CSV_EXPORTS_PATH"),
      @default_base_dir
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def write(table, headers, rows, tenant_id, opts) do
    publish(table, tenant_id, opts, &write_rows(&1, headers, rows, opts))
  end

  @doc "Resolve a published CSV using the writer's path rules and require its exact header."
  def resolve_with_header(tenant_id, name, headers) do
    header = Csv.encode_row(headers) <> "\n"

    with {:ok, path} <- safe_path(hd(base_dirs([])), tenant_id, name),
         true <- File.regular?(path) do
      case File.open(path, [:read, :binary], &IO.binread(&1, byte_size(header))) do
        {:ok, ^header} -> {:ok, path}
        _ -> {:error, :invalid_header}
      end
    else
      false -> :not_found
      {:error, _} = error -> error
    end
  end

  @doc "Consume lazy query results and their projections inside the same tenant snapshot."
  def write_query(table, headers, tenant_id, opts, fetch) do
    publish(table, tenant_id, opts, fn file ->
      snapshot(tenant_id, fn -> write_query_rows(fetch, file, headers, opts) end)
    end)
  end

  defp write_query_rows(fetch, file, headers, opts) do
    with {:ok, rows} <- fetch.() do
      write_rows(file, headers, rows, opts)
    end
  end

  @doc "Run a streaming export inside a tenant-scoped read snapshot."
  def snapshot(tenant_id, fun) do
    # An outer transaction (including a sandbox savepoint) owns its isolation level.
    standalone? =
      not Repo.in_transaction?() and
        Ecto.Adapter.lookup_meta(Repo.get_dynamic_repo()).opts[:pool] ==
          DBConnection.ConnectionPool

    Repo.transaction(
      fn ->
        if standalone?,
          do: Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")

        Repo.with_tenant(tenant_id, fun)
      end,
      timeout: :timer.minutes(15)
    )
    |> Repo.unwrap_transaction()
  end

  defp publish(table, tenant_id, opts, write) do
    id = Keyword.get_lazy(opts, :export_id, &Ecto.UUID.generate/0)
    name = "#{table}_#{id}.csv"

    with {:ok, _path, count} <- stage(tenant_id, name, opts, write) do
      {:ok, id, name, count}
    end
  end

  @doc "Write groups of CSV rows, counting each source record once even if it has many lines."
  def write_groups!(tenant_id, name, headers, groups, opts) do
    write = fn file ->
      write_line(file, headers)

      count =
        Enum.reduce(groups, 0, fn group, count ->
          Enum.each(group, &write_line(file, &1))
          count + 1
        end)

      if count == 0 and Keyword.get(opts, :skip_empty?, false), do: :empty, else: {:ok, count}
    end

    case stage(tenant_id, name, opts, write) do
      :empty -> :empty
      {:ok, path, count} -> {path, count}
    end
  end

  defp write_line(file, values), do: :ok = IO.binwrite(file, [Csv.encode_row(values), "\n"])

  defp stage(tenant_id, name, opts, write) do
    root = hd(base_dirs(opts))
    path = safe_path!(root, tenant_id, name)
    File.mkdir_p!(Path.dirname(path))
    temp = safe_path!(root, tenant_id, "#{name}.#{Ecto.UUID.generate()}.part")
    file = File.open!(temp, [:write, :exclusive, :raw, :binary, :delayed_write])

    try do
      with {:ok, count} <- write_and_close(file, write) do
        File.rename!(temp, path)
        {:ok, path, count}
      end
    after
      File.rm(temp)
    end
  end

  defp safe_path!(root, tenant_id, name) do
    case safe_path(root, tenant_id, name) do
      {:ok, path} -> path
      {:error, _} -> raise ArgumentError, "invalid CSV export path"
    end
  end

  defp safe_path(root, tenant_id, name) do
    if Path.basename(tenant_id) == tenant_id and Path.basename(name) == name do
      StoragePath.resolve(root, [tenant_id, name])
    else
      {:error, :invalid_storage_path}
    end
  end

  defp write_and_close(file, write) do
    write.(file)
  after
    :ok = File.close(file)
  end

  defp write_rows(file, headers, rows, opts) do
    :ok = IO.binwrite(file, Csv.encode_row(headers))
    max_rows = opts[:max_rows]

    result =
      Enum.reduce_while(rows, {:ok, 0}, fn
        _row, {:ok, ^max_rows} ->
          {:halt, {:error, :max_rows_exceeded}}

        row, {:ok, count} ->
          :ok = IO.binwrite(file, ["\n", Csv.encode_row(values(row, headers))])
          {:cont, {:ok, count + 1}}
      end)

    if Keyword.get(opts, :trailing_newline?, true), do: :ok = IO.binwrite(file, "\n")
    result
  end

  defp values(row, _headers) when is_list(row), do: row
  defp values(row, headers) when is_map(row), do: Enum.map(headers, &Map.get(row, &1))
end

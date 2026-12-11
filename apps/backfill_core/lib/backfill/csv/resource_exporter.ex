# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Csv.ResourceExporter do
  @moduledoc """
  Writes authorized Ash queries to CSV using contract or batch projection functions.
  Returns `{:ok, export_id, file_name, count}` for the signed download flow.
  """

  alias Ash.Query
  alias Ash.Resource.Info
  alias Backfill.Csv.ExportFile

  @doc """
  Export all matching records using the contract's headers and serializer.

  The actor may be on the query or supplied as `:actor`. Authorization is enabled
  by default. Only trusted internal callers may explicitly disable it. An explicit
  `:max_rows` fails with `{:error, :max_rows_exceeded}` instead of publishing a
  partial file. `:base_dir` overrides the configured export directory.
  """
  def export(contract, query, tenant_id, opts \\ []) do
    export_projected(
      contract.table_name(),
      contract.csv_headers(),
      query,
      tenant_id,
      opts,
      fn records -> Enum.map(records, &contract.to_csv_row/1) end
    )
  end

  @doc "Project each bounded batch, including any related payloads, in query order."
  def export_projected(table, headers, query, tenant_id, opts, project) do
    query = Query.new(query)

    if query.tenant && query.tenant != tenant_id do
      raise ArgumentError, "export tenant differs from query tenant"
    end

    batch_size = ExportFile.batch_size()

    read_opts =
      opts
      |> Keyword.take([:actor, :authorize?])
      |> Keyword.put_new(:authorize?, true)
      |> Keyword.merge(tenant: tenant_id, batch_size: batch_size, allow_stream_with: :offset)

    ExportFile.write_query(table, headers, tenant_id, opts, fn ->
      rows =
        query
        |> Query.sort(Info.primary_key(query.resource))
        |> Ash.stream!(read_opts)
        |> Stream.chunk_every(batch_size)
        |> Stream.flat_map(project)

      {:ok, rows}
    end)
  end

  @doc "Export an enumerable of header-keyed maps or lists in header order."
  def export_rows(table_name, headers, rows, tenant_id, opts \\ []) do
    ExportFile.write(table_name, headers, rows, tenant_id, opts)
  end

  @doc "Return candidate paths for the existing download flow."
  def file_paths_for_export(tenant_id, export_id, table_name, opts \\ []) do
    file_name = Keyword.get(opts, :file_name) || "#{table_name}_#{export_id}.csv"
    Enum.map(ExportFile.base_dirs(opts), &Path.join([&1, tenant_id, file_name]))
  end
end

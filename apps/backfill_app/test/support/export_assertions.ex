# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ExportAssertions do
  @moduledoc "Assertions for CSV downloads from lists, saved datasets and financial reports."

  import ExUnit.Assertions
  import Phoenix.ConnTest
  import Plug.Conn

  alias Backfill.Connectors.Csv.Parser
  alias BackfillWeb.ExportPath

  @endpoint BackfillWeb.Endpoint

  def cleanup_exports(tenant) do
    dir = Path.join(ExportPath.base_dir(), tenant.id)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
  end

  def reports_conn(tenant) do
    client =
      Backfill.ApiClientsFixtures.api_client_fixture(%{tenant: tenant, scopes: ["reports:read"]})

    build_conn()
    |> Map.put(:host, "api.localhost")
    |> put_req_header("authorization", "Bearer #{client.token}")
    |> put_req_header("content-type", "application/json")
  end

  def assert_dataset_export(conn, view, headers) do
    assert %{"data" => %{"dataset_id" => id, "download_url" => url, "row_count" => count}} =
             conn |> post("/v1/datasets/#{view.id}/export") |> json_response(201)

    assert id == view.id
    rows = build_conn() |> get(url) |> response(200) |> assert_csv(headers)
    assert length(rows) == count
    rows
  end

  @doc "Compare each CSV page and the empty page past the end with a verified full export."
  def assert_dataset_pages(conn, view, headers, full, limit) do
    pages = Enum.chunk_every(full, limit) ++ [[]]

    for {expected, index} <- Enum.with_index(pages) do
      page =
        conn
        |> get("/v1/datasets/#{view.id}/data", format: "csv", limit: limit, offset: index * limit)
        |> response(200)
        |> assert_csv(headers)

      assert page == expected
    end
  end

  @doc """
  Parse every single-line record, skipping blank report separators. Check widths
  before zipping so a missing or extra cell cannot silently disappear.
  """
  def assert_csv(csv, headers, metadata \\ []) do
    {actual, records} = Parser.preview(csv, limit: byte_size(csv))
    assert actual == headers
    assert Enum.uniq(actual) == actual

    {rows, footer} = Enum.split(records, length(records) - length(metadata))
    assert footer == metadata

    rows
    |> Enum.with_index(1)
    |> Enum.map(fn {cells, index} ->
      assert length(cells) == length(headers),
             "Wrong column count in row #{index} #{inspect(cells)}"

      headers |> Enum.zip(cells) |> Map.new()
    end)
  end

  def assert_ordered_ids(rows, key, expected) do
    ids = Enum.map(rows, &Map.fetch!(&1, key))
    assert length(ids) == length(expected)
    assert Enum.uniq(ids) == ids
    assert ids == expected
  end

  def amount(cell) do
    assert cell =~ ~r/\A-?\d+(?:\.\d+)?\z/
    Decimal.new(cell)
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.ApiClientSnapshotTest do
  use ExUnit.Case, async: true

  alias Backfill.OpenAPI.Builder

  test "the compiled specification matches the current contracts and routes" do
    assert Backfill.OpenAPI.spec() == Builder.build_spec()
  end

  test "generated TypeScript API client covers every OpenAPI operation" do
    expected_operation_ids =
      Builder.build_spec()
      |> Map.fetch!("paths")
      |> Enum.flat_map(fn {_path, operations} ->
        Enum.map(operations, fn {_method, operation} -> Map.fetch!(operation, "operationId") end)
      end)
      |> MapSet.new()

    generated_operation_ids =
      generated_client_path()
      |> File.read!()
      |> then(
        &Regex.scan(~r/^\s+([A-Za-z_$][A-Za-z0-9_$]*|"[^"]+"):\s+\{\s+method:/m, &1,
          capture: :all_but_first
        )
      )
      |> List.flatten()
      |> Enum.map(&String.trim(&1, ~s(")))
      |> MapSet.new()

    assert generated_operation_ids == expected_operation_ids
  end

  defp generated_client_path do
    Path.expand("../../../../../packages/api-client/src/generated/openapi.ts", __DIR__)
  end
end

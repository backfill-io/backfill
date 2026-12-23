# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.Rules.PutTenantWithoutTransaction do
  @moduledoc """
  BF009: Flags `Repo.put_tenant` followed by raw Ecto mutations without a
  wrapping `Repo.transaction` or `Repo.transact`.

  `Repo.put_tenant` uses transaction-local `set_config` which evaporates
  immediately without an enclosing transaction. Raw Ecto mutations
  (`Repo.insert/update/delete`) after `put_tenant` will silently bypass RLS.

  Analysis is function-scoped: each `def`/`defp` is checked independently so
  files with a mix of safe and unsafe functions only flag the unsafe ones.
  """

  @behaviour Backfill.Harness.Rule

  alias Backfill.Harness.{Finding, Rule}

  @impl true
  def id, do: "BF009"

  @impl true
  def description, do: "Repo.put_tenant without enclosing transaction before raw Ecto mutation"

  @impl true
  def severity, do: :error

  @excluded_paths ["/migrations/", "/seeds/", "/test/", "/harness/", "/repo.ex", "/repo/"]

  @put_tenant_pattern ~r/Repo\.put_tenant\(/
  @mutation_patterns [~r/Repo\.insert/, ~r/Repo\.update/, ~r/Repo\.delete/]
  @safe_patterns [~r/Repo\.transact(?:ion)?\b/]

  @impl true
  def check(file, contents) do
    if excluded?(file) do
      []
    else
      contents
      |> Rule.code_lines()
      |> Rule.chunk_by_function()
      |> Enum.flat_map(&check_chunk(file, &1))
    end
  end

  defp excluded?(file) do
    Enum.any?(@excluded_paths, &String.contains?(file, &1))
  end

  defp check_chunk(file, chunk) do
    has_put_tenant = Enum.any?(chunk, fn {line, _} -> Regex.match?(@put_tenant_pattern, line) end)

    has_mutation =
      Enum.any?(chunk, fn {line, _} -> Enum.any?(@mutation_patterns, &Regex.match?(&1, line)) end)

    has_transaction =
      Enum.any?(chunk, fn {line, _} -> Enum.any?(@safe_patterns, &Regex.match?(&1, line)) end)

    if has_put_tenant and has_mutation and not has_transaction do
      chunk
      |> Enum.filter(fn {line, _} -> Regex.match?(@put_tenant_pattern, line) end)
      |> Enum.map(fn {_line, num} ->
        %Finding{
          rule: id(),
          severity: severity(),
          file: file,
          line: num,
          message: "Repo.put_tenant without Repo.transaction before raw Ecto mutation",
          suggestion:
            "Wrap the mutation in Repo.transaction/1 so the transaction-local set_config persists"
        }
      end)
    else
      []
    end
  end
end

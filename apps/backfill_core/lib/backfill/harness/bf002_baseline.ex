# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.BF002Baseline do
  @moduledoc """
  Each JSONL entry covers one BF002 warning at the given file, module, function
  head and Ash call. Matching uses normalized Elixir expressions so moving a
  call down a few lines does not change its identity. Remove an entry when
  its warning is fixed. Use `mix backfill.ai.verify --only BF002 --include-baseline`
  to inspect the full inventory.
  """

  def entries do
    :backfill_core
    |> Application.app_dir("priv/harness/bf002_baseline.jsonl")
    |> File.stream!()
    |> Enum.map(&String.trim_trailing/1)
  end

  def new_findings(findings, entries \\ entries()) do
    counts = Enum.frequencies(entries)

    {new, _remaining} =
      Enum.reduce(findings, {[], counts}, fn
        %{rule: "BF002", severity: :warning, baseline_key: key} = finding, {new, remaining} ->
          case Map.get(remaining, key, 0) do
            0 -> {[finding | new], remaining}
            count -> {new, Map.put(remaining, key, count - 1)}
          end

        finding, {new, remaining} ->
          {[finding | new], remaining}
      end)

    Enum.reverse(new)
  end
end

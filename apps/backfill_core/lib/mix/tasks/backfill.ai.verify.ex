# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Mix.Tasks.Backfill.Ai.Verify do
  @moduledoc """
  Runs the Backfill dev harness against all `.ex` files in the repo.

  ## Usage

      cd apps/backfill_core && mix backfill.ai.verify
      cd apps/backfill_core && mix backfill.ai.verify --json
      cd apps/backfill_core && mix backfill.ai.verify --only BF001,BF003
      cd apps/backfill_core && mix backfill.ai.verify --fail-on warning

  ## Options

  - `--json` — Output JSONL instead of human-readable text
  - `--only` — Comma-separated list of rule IDs to run
  - `--include-baseline` — Include previously recorded BF002 warnings in output and exit status
  - `--fail-on` — Minimum severity to cause non-zero exit (default: `error`)
  """
  use Mix.Task
  use Boundary, check: [in: false, out: false]

  alias Backfill.Harness.{Output, RuleRunner}

  @impl true
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args,
        strict: [json: :boolean, only: :string, fail_on: :string, include_baseline: :boolean]
      )

    json? = Keyword.get(opts, :json, false)
    fail_on = parse_fail_on(Keyword.get(opts, :fail_on, "error"))

    runner_opts =
      case Keyword.get(opts, :only) do
        nil -> []
        ids -> [only: String.split(ids, ",", trim: true)]
      end

    start = System.monotonic_time(:millisecond)
    findings = RuleRunner.run_all([exclude_baseline: !opts[:include_baseline]] ++ runner_opts)
    elapsed = (System.monotonic_time(:millisecond) - start) / 1000

    if json? do
      output = Output.format_json(findings)
      if output != "", do: Mix.shell().info(output)
    else
      Mix.shell().info(Output.format_human(findings, elapsed))
    end

    if Output.should_fail?(findings, fail_on) do
      System.at_exit(fn _ -> :ok end)
      exit({:shutdown, 1})
    end
  end

  defp parse_fail_on("warning"), do: :warning
  defp parse_fail_on(_), do: :error
end

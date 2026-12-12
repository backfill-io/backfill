# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Mix.Tasks.Backfill.Check do
  @shortdoc "Runs the repository quality gates shared by local development and CI"

  @moduledoc """
  Runs the routine repository quality gates through one command.

      mix backfill.check
      mix backfill.check --base origin/main

  The base defaults to `HEAD`, which checks uncommitted local changes. CI passes
  `HEAD^1` so the same command checks the pull request merge commit against its
  base parent.
  """

  use Mix.Task
  use Boundary, check: [in: false, out: false]

  alias Backfill.Harness.Diff

  @switches [base: :string]

  @impl true
  def run(args) do
    Application.load(:hex)
    hex_version = to_string(Application.spec(:hex, :vsn) || "0.0.0")

    unless Version.match?(hex_version, ">= 2.5.1") do
      Mix.raise("Security advisory checks require Hex >= 2.5.1; run mix local.hex --force")
    end

    {opts, positional} = OptionParser.parse!(args, strict: @switches)

    if positional != [] do
      Mix.raise("unexpected arguments: #{Enum.join(positional, " ")}")
    end

    base = Keyword.get(opts, :base, "HEAD")

    if base == "" or String.starts_with?(base, "-") do
      Mix.raise("--base must be a non-empty git revision")
    end

    mix = System.find_executable("mix") || Mix.raise("mix executable not found")
    {:ok, repo_root} = Diff.repo_root()
    actionlint = Path.join(repo_root, "bin/actionlint")

    credo_args =
      if System.get_env("BACKFILL_CREDO_BASELINE") do
        ["run", "--no-compile", "--no-start", "scripts/credo_diff.exs", base]
      else
        [
          "credo",
          "diff",
          "--from-git-ref",
          commit_sha!(base),
          "--strict",
          "--config-file",
          ".credo.exs"
        ]
      end

    [
      {"Compile with warnings as errors", mix, ["compile", "--warnings-as-errors"]},
      {"Check formatting", mix, ["format", "--check-formatted"]},
      {"Verify application and connector SDK license headers", mix,
       ["backfill.license_header", "--check"]},
      {"Lint GitHub Actions workflows", actionlint, []},
      {"Run strict Credo on changed code", mix, credo_args},
      {"Reject fixed-scale currency assumptions", mix, ["backfill.currency.safety", base]},
      {"Verify the currency manifest", mix, ["backfill.currency.manifest", "--check"]},
      {"Verify the GL mutation inventory", mix, ["backfill.gl_mutation_inventory"]},
      {"Run the development harness", mix, ["backfill.ai.verify"]},
      {"Run Sobelow", mix, ["sobelow"]},
      {"Audit vulnerable dependencies", mix, ["deps.audit"]},
      {"Audit Hex advisories and retired packages", mix, ["hex.audit"]},
      {"Reject unused lock entries", mix, ["deps.unlock", "--check-unused"]}
    ]
    |> Enum.each(fn {label, executable, command_args} ->
      Mix.shell().info("\n==> #{label}")
      started = System.monotonic_time(:millisecond)

      {_output, status} =
        System.cmd(executable, command_args,
          cd: repo_root,
          into: IO.stream(:stdio, :line),
          stderr_to_stdout: true
        )

      seconds = (System.monotonic_time(:millisecond) - started) / 1000
      Mix.shell().info("#{label} took #{seconds}s")
      if status != 0, do: Mix.raise("#{label} failed with exit status #{status}")
    end)
  end

  # Credo checks out the base in its own clone, which has different remote refs.
  defp commit_sha!(ref) do
    case System.cmd("git", ["rev-parse", "--verify", "#{ref}^{commit}"], stderr_to_stdout: true) do
      {revision, 0} -> String.trim(revision)
      _ -> Mix.raise("could not resolve Credo base #{ref}")
    end
  end
end

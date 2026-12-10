# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.CI.CredoDiff do
  @moduledoc false

  alias Credo.CLI.Command.Diff.{DiffCommand, Task.GetGitDiff}
  alias Credo.Execution

  def run(ref, cache) do
    {revision, 0} = System.cmd("git", ["rev-parse", "--verify", "#{ref}^{commit}"])
    base = String.trim(revision)

    inputs = [
      base,
      System.version(),
      :erlang.system_info(:system_version),
      File.read!("mix.lock"),
      File.read!(".credo.exs"),
      File.read!(__ENV__.file),
      Enum.map(
        Path.wildcard("scripts/credo/*.ex") ++
          Path.wildcard("apps/backfill_core/lib/backfill/harness/ash_*.ex"),
        &File.read!/1
      )
    ]

    fingerprint = :crypto.hash(:sha256, inputs)
    {:ok, _} = Application.ensure_all_started(:credo)

    # Apply the same checks to both trees when a branch introduces a rule.
    exec =
      ["diff", "--from-git-ref", base, "--strict", "--config-file", ".credo.exs"]
      |> Execution.build()
      |> Execution.prepend_task(
        nil,
        DiffCommand,
        :print_previous_analysis,
        {__MODULE__, {base, cache, fingerprint}}
      )
      |> Execution.run()

    previous = Execution.get_assign(exec, "credo.diff.previous_exec")

    if previous && !exec.halted && !Execution.get_assign(exec, "backfill.cache_hit") do
      dirname = Execution.get_assign(exec, "credo.diff.previous_dirname")
      data = {fingerprint, dirname, Execution.get_issues(previous)}
      File.mkdir_p!(Path.dirname(cache))
      tmp = cache <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(8))
      File.write!(tmp, :erlang.term_to_binary(data))
      File.rename!(tmp, cache)
      IO.puts("Saved strict Credo baseline for #{base}")
    end

    status = Execution.get_exit_status(exec)
    if status != 0, do: System.halt(status)
    if exec.halted, do: System.halt(1)
  end

  # Credo's GetGitDiff accepts a previous execution. Supply only its issues.
  # The native diff still scans the entire working tree and determines exit status.
  def call(exec, {base, cache, fingerprint}) do
    with {:ok, binary} <- File.read(cache),
         {^fingerprint, dirname, issues} when is_binary(dirname) and is_list(issues) <-
           Plug.Crypto.non_executable_binary_to_term(binary, [:safe]),
         true <- Enum.all?(issues, &is_struct(&1, Credo.Issue)) do
      previous = Execution.build() |> Execution.put_issues(issues)
      IO.puts("Reusing strict Credo baseline for #{base}")

      exec
      |> GetGitDiff.store_resulting_execution(base, dirname, previous, {:git, base})
      |> Execution.put_assign("backfill.cache_hit", true)
    else
      _ -> exec
    end
  rescue
    ArgumentError -> exec
  end
end

[base] = System.argv()
Backfill.CI.CredoDiff.run(base, System.fetch_env!("BACKFILL_CREDO_BASELINE"))

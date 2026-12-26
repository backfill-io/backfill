# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.CredoDiffTest do
  use ExUnit.Case, async: true

  @script Path.expand("../../../../../scripts/credo_diff.exs", __DIR__)

  test "a cached base still rejects new findings and a moved base is scanned again" do
    # Credo inherits configuration from all ancestor directories.
    dir =
      Path.join(
        System.tmp_dir!(),
        "credo-fixture-" <> Base.url_encode64(:crypto.strong_rand_bytes(8))
      )

    on_exit(fn -> File.rm_rf!(dir) end)

    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "mix.lock"), "%{}")
    File.write!(Path.join(dir, ".credo.exs"), "%{configs: [%{name: \"default\"}]}")

    source = Path.join(dir, "lib/example.ex")
    File.write!(source, "defmodule Example do\n  @moduledoc false\nend\n")
    git!(dir, ~w(init -q))
    git!(dir, ~w(add .))
    git!(dir, ~w(commit -qm base))
    git!(dir, ~w(update-ref refs/remotes/origin/review-base HEAD))

    cache = Path.join(dir, "baseline")
    File.write!(cache, "incomplete cache")
    assert {cold, 0} = credo(dir, cache, "origin/review-base")
    assert cold =~ "Saved strict Credo baseline"

    File.write!(
      source,
      "defmodule Example do\n  @moduledoc false\n  def log, do: IO.inspect(1)\nend\n"
    )

    {warm, status} = credo(dir, cache)
    assert warm =~ "Reusing strict Credo baseline"
    assert warm =~ "IO.inspect"
    assert status != 0

    File.mkdir_p!(Path.join(dir, "scripts/credo"))
    File.write!(Path.join(dir, "scripts/credo/check.ex"), "# changed rule source")
    {new_rules, status} = credo(dir, cache)
    assert new_rules =~ "Saved strict Credo baseline"
    assert status != 0

    git!(dir, ~w(commit -qam advance))
    assert {changed, 0} = credo(dir, cache)
    assert changed =~ "Saved strict Credo baseline"
    assert changed =~ "added no issues"
  end

  defp credo(dir, cache, base \\ "HEAD") do
    beams = Path.expand("lib/*/ebin", Mix.Project.build_path())

    System.cmd("elixir", ["-pa", beams, @script, base],
      cd: dir,
      env: [{"BACKFILL_CREDO_BASELINE", cache}, {"ELIXIR_ERL_OPTIONS", "+S 2:2"}],
      stderr_to_stdout: true
    )
  end

  defp git!(dir, args) do
    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.name=Test",
          "-c",
          "user.email=test@example.com",
          "-c",
          "commit.gpgsign=false" | args
        ],
        cd: dir,
        stderr_to_stdout: true
      )
  end
end

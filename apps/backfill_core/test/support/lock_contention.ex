# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Test.LockContention do
  @moduledoc false

  import ExUnit.Assertions

  alias Backfill.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @doc "Starts an independent database task and waits until the current transaction blocks it."
  def blocked_task(fun) do
    parent = self()

    task =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:starting, backend})
          fun.()
        after
          Sandbox.checkin(Repo)
        end
      end)

    assert_receive {:starting, backend}, 5_000
    assert_waiting_on_lock(backend, System.monotonic_time(:millisecond) + 5_000)
    task
  end

  defp assert_waiting_on_lock(backend, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [backend]).rows do
      [[true]] ->
        :ok

      [[false]] ->
        assert System.monotonic_time(:millisecond) < deadline,
               "second connection did not wait for the first"

        Process.sleep(10)
        assert_waiting_on_lock(backend, deadline)
    end
  end
end

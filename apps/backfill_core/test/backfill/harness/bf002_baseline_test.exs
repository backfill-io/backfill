# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.BF002BaselineTest do
  use ExUnit.Case, async: true

  alias Backfill.Harness.{BF002Baseline, RuleRunner}
  alias Backfill.Harness.Rules.MissingActorInWeb

  test "matches the call and clause across formatting changes and consumes each entry once" do
    file = "apps/backfill_app/lib/backfill_web/live/example.ex"

    [original] =
      MissingActorInWeb.check(file, """
      defmodule Example do
        def load(:first, query), do: query |> Ash.read!()
      end
      """)

    findings =
      MissingActorInWeb.check(file, """
      defmodule Example do
        def load(:first, query) do
          Ash.read!(
            query
          )
          Ash.read!(query)
          Ash.read!(other_query)
        end
        def load(:second, query), do: Ash.read!(query)
      end
      """)

    assert Enum.map(BF002Baseline.new_findings(findings, [original.baseline_key]), & &1.line) ==
             [6, 7, 9]

    other_rule = %{original | rule: "BF001"}

    assert [^other_rule] =
             BF002Baseline.new_findings([other_rule, original], [original.baseline_key])
  end

  test "remove resolved call sites from the baseline so a recurrence is reported" do
    current = RuleRunner.run_all(only: ["BF002"]) |> Enum.map(& &1.baseline_key)
    stale = BF002Baseline.entries() -- current

    assert stale == [],
           "Remove these resolved BF002 entries from the baseline:\n#{Enum.join(stale, "\n")}"
  end
end

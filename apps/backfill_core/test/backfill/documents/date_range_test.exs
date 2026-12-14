# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.DateRangeTest do
  use ExUnit.Case, async: true

  alias Backfill.Documents.DateRange

  test "UTC bounds start at midnight and end at the next midnight" do
    assert DateRange.utc_bounds(~D[2024-02-28], "2024-02-29") ==
             {~U[2024-02-28 00:00:00Z], ~U[2024-03-01 00:00:00Z]}

    assert DateRange.utc_bounds("2026-12-31", ~D[2026-12-31]) ==
             {~U[2026-12-31 00:00:00Z], ~U[2027-01-01 00:00:00Z]}
  end

  test "blank and invalid dates leave only their own end of the range open" do
    for missing <- [nil, "", "invalid", "2026-02-29"] do
      assert DateRange.utc_bounds(missing, "2026-02-28") == {nil, ~U[2026-03-01 00:00:00Z]}
      assert DateRange.utc_bounds("2026-02-28", missing) == {~U[2026-02-28 00:00:00Z], nil}
    end
  end
end

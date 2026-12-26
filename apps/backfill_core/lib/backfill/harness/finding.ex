# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Harness.Finding do
  @moduledoc """
  A single finding from a harness rule check.
  """

  @enforce_keys [:rule, :severity, :file, :line, :message]
  defstruct [:rule, :severity, :file, :line, :message, :suggestion, :baseline_key]

  @type t :: %__MODULE__{
          rule: String.t(),
          severity: :error | :warning,
          file: String.t(),
          line: pos_integer(),
          message: String.t(),
          suggestion: String.t() | nil,
          baseline_key: String.t() | nil
        }
end

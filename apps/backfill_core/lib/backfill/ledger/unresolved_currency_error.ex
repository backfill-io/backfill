# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.UnresolvedCurrencyError do
  @moduledoc "Raised when a financial total would include unclassified journal rows."

  defexception [:tenant_id, :start_date, :end_date, :entry_count, :account_id]

  @impl true
  def message(error) do
    "financial total is unavailable because #{error.entry_count} journal entries have " <>
      "unresolved currency valuation in the requested period"
  end
end

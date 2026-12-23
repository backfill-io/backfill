# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Expenses.Projection do
  @moduledoc false

  alias Backfill.Contracts.Projection
  alias Backfill.Contracts.Surface.ExpenseProjectionData
  alias Backfill.Contracts.Surface.ExpenseProjections
  alias BackfillWeb.Api.PaymentReportingParams

  def project_expense(expense, payload) do
    expense
    |> ExpenseProjectionData.from_document(payload: payload)
    |> then(&Projection.project!(ExpenseProjections.api(), &1))
    |> PaymentReportingParams.project_1099()
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BillPayments.Projection do
  @moduledoc false

  alias Backfill.Contracts.Projection
  alias Backfill.Contracts.Surface.BillPaymentProjectionData
  alias Backfill.Contracts.Surface.BillPaymentProjections
  alias BackfillWeb.Api.PaymentReportingParams

  def project_bill_payment(payment, payload) do
    payment
    |> BillPaymentProjectionData.from_document(payload: payload)
    |> then(&Projection.project!(BillPaymentProjections.api(), &1))
    |> PaymentReportingParams.project_1099()
    |> omit_empty_allocations()
  end

  # PUT requires at least one allocation if this optional field is present.
  defp omit_empty_allocations(%{"allocations" => []} = data), do: Map.delete(data, "allocations")
  defp omit_empty_allocations(data), do: data
end

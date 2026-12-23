# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.BillPayments.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.PaymentReportingParams

  def normalize_create_payload(params, source_system) do
    params
    |> maybe_put_new("payment_id", params["source_id"])
    |> Map.put("source_system", source_system)
    |> Map.put_new("payment_id", Ash.UUID.generate())
    |> Map.put_new("status", "completed")
    |> PaymentReportingParams.normalize_1099(params)
  end

  # The workflow infers a single allocation from bill_id when given an empty list.
  def validate_update_params(%{"allocations" => []}) do
    {:error,
     {:invalid_payload, %{allocations: "must include at least one allocation when supplied"}}}
  end

  def validate_update_params(_params), do: :ok

  def normalize_update_payload(record, latest_payload, params) do
    latest_payload
    |> H.put_payload_identity(record, "payment_id")
    |> H.put_payload_default("vendor_id", record.vendor_id)
    |> H.put_payload_default("bill_id", record.bill_id)
    |> H.put_payload_default("amount", record.amount || Decimal.new("0"))
    |> H.put_payload_default("currency", record.currency)
    |> H.put_payload_default("status", record.status || :completed)
    |> H.put_payload_default("approval_status", record.approval_status || :approved)
    |> H.put_payload_default("payment_date", record.payment_date)
    |> PaymentReportingParams.reset_method_type(params)
    |> H.merge_string_attrs(normalize_update_params(params))
    |> PaymentReportingParams.normalize_1099(params)
  end

  def normalize_update_params(params) do
    %{}
    |> maybe_put(:subsidiary_id, params["subsidiary_id"])
    |> maybe_put(:vendor_id, params["vendor_id"])
    |> maybe_put(:bill_id, params["bill_id"])
    |> maybe_put(:payment_number, params["payment_number"])
    |> maybe_put(:amount, params["amount"])
    |> maybe_put(:currency, params["currency"])
    |> maybe_put(:payment_date, params["payment_date"])
    |> maybe_put(:payment_method, params["payment_method"])
    |> maybe_put(:payment_method_type, params["payment_method_type"])
    |> maybe_put(:payment_method_details, params["payment_method_details"])
    |> maybe_put(:is_1099_eligible, params["is_1099_eligible"])
    |> maybe_put(:form_1099_type, params["form_1099_type"])
    |> maybe_put(:approval_status, params["approval_status"])
    |> maybe_put(:status, params["status"])
    |> maybe_put(:allocations, params["allocations"])
    |> maybe_put(:metadata, params["metadata"])
  end

  defp maybe_put_new(map, _key, nil), do: map
  defp maybe_put_new(map, key, value), do: Map.put_new(map, key, value)
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Deposits.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias BackfillWeb.Api.ControllerHelpers, as: H

  def normalize_create_payload(params, source_system) do
    params
    |> maybe_put_new("deposit_id", params["source_id"])
    |> maybe_put_new("line_items", params["lines"])
    |> Map.put("source_system", source_system)
    |> Map.put_new("status", "deposited")
    |> Map.put_new("currency", "USD")
    |> Map.put_new("deposit_id", Ash.UUID.generate())
  end

  def normalize_update_payload(record, latest_payload, params) do
    latest_payload
    |> H.put_payload_identity(record, "deposit_id")
    |> H.put_payload_default("currency", record.currency)
    |> H.put_payload_default("total_amount", record.total_amount || Decimal.new("0"))
    |> H.put_payload_default("status", record.status || :pending)
    |> H.put_payload_default("deposit_date", record.deposit_date)
    |> H.put_payload_default("deposit_to_account_id", record.deposit_to_account_id)
    |> H.put_payload_default("lines", latest_payload["line_items"] || [])
    |> Map.delete("line_items")
    |> H.merge_string_attrs(normalize_update_params(params))
  end

  def normalize_update_params(params) do
    %{}
    |> maybe_put(:document_number, params["document_number"])
    |> maybe_put(:status, params["status"])
    |> maybe_put(:currency, params["currency"])
    |> maybe_put(:total_amount, params["total_amount"])
    |> maybe_put(:deposit_date, params["deposit_date"])
    |> maybe_put(:subsidiary_id, params["subsidiary_id"])
    |> maybe_put(:memo, params["memo"])
    |> maybe_put(:deposit_to_account_id, params["deposit_to_account_id"])
    |> maybe_put(:line_count, params["line_count"])
    |> maybe_put(:cashback_amount, params["cashback_amount"])
    |> maybe_put(:metadata, params["metadata"])
    |> H.put_list_param(:lines, params["line_items"] || params["lines"])
  end

  defp maybe_put_new(map, _key, nil), do: map
  defp maybe_put_new(map, key, value), do: Map.put_new(map, key, value)
end

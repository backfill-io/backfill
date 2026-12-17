# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.SalesReceipts.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias BackfillWeb.Api.ControllerHelpers, as: H

  def normalize_create_payload(params, source_system) do
    params
    |> maybe_put_new("receipt_id", params["source_id"])
    |> maybe_put_new("line_items", params["lines"])
    |> maybe_put_new("memo", params["description"])
    |> maybe_put_new("deposit_to_account_id", params["deposit_account_id"])
    |> maybe_put_new("status", params["approval_status"])
    |> Map.put_new("status", "draft")
    |> Map.put_new("approval_status", "draft")
    |> Map.put("source_system", source_system)
  end

  def normalize_update_payload(record, latest_payload, params) do
    latest_payload
    |> H.put_payload_identity(record, "receipt_id")
    |> H.put_payload_default("currency", record.currency)
    |> H.put_payload_default("total_amount", record.total_amount || Decimal.new("0"))
    |> H.put_payload_default("receipt_date", record.receipt_date || record.document_date)
    |> H.put_payload_default("document_date", record.document_date || record.receipt_date)
    |> H.put_payload_default("effective_date", record.effective_date || record.document_date)
    |> H.put_payload_default("customer_id", record.customer_id)
    |> H.put_payload_default("sales_rep_id", record.sales_rep_id)
    |> H.put_payload_default("ship_method", record.ship_method)
    |> H.put_payload_default("revenue_account_id", record.revenue_account_id)
    |> H.put_payload_default("deposit_to_account_id", record.deposit_account_id)
    |> H.put_payload_default("memo", record.description)
    |> H.put_payload_default("lines", latest_payload["line_items"] || [])
    |> Map.delete("line_items")
    |> H.merge_string_attrs(normalize_update_params(params))
    |> maybe_put_memo(params["description"] || params["memo"])
  end

  def normalize_update_params(params) do
    %{}
    |> maybe_put(:total_amount, params["total_amount"])
    |> maybe_put(:subtotal, params["subtotal"])
    |> maybe_put(:tax_amount, params["tax_amount"])
    |> maybe_put(:discount_amount, params["discount_amount"])
    |> maybe_put(:currency, params["currency"])
    |> maybe_put(:receipt_date, params["receipt_date"])
    |> maybe_put(:customer_id, params["customer_id"])
    |> maybe_put(:customer_name, params["customer_name"])
    |> maybe_put(:sales_rep_id, params["sales_rep_id"])
    |> maybe_put(:ship_method, params["ship_method"])
    |> maybe_put(:description, params["description"] || params["memo"])
    |> maybe_put(:revenue_account_id, params["revenue_account_id"])
    |> maybe_put(
      :deposit_to_account_id,
      params["deposit_to_account_id"] || params["deposit_account_id"]
    )
    |> maybe_put(:metadata, params["metadata"])
    |> H.put_list_param(:lines, params["lines"] || params["line_items"])
  end

  defp maybe_put_memo(payload, memo) when memo in [nil, ""], do: payload
  defp maybe_put_memo(payload, memo), do: Map.put(payload, "memo", memo)

  defp maybe_put_new(map, _key, nil), do: map
  defp maybe_put_new(map, key, value), do: Map.put_new(map, key, value)
end

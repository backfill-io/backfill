# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Invoices.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias BackfillWeb.Api.ControllerHelpers, as: H

  def normalize_retry_payload(invoice, accepted_payload, params) do
    accepted_payload
    |> H.put_payload_identity(invoice, "invoice_id")
    |> H.merge_string_attrs(normalize_update_params(params))
    |> maybe_put_status(params["status"])
  end

  def normalize_update_payload(invoice, latest_payload, params) do
    approval_status = invoice |> Map.get(:approval_status, :draft) |> to_string()
    payment_status = invoice |> Map.get(:payment_status, :unpaid) |> to_string()

    latest_payload
    |> H.put_payload_identity(invoice, "invoice_id")
    |> H.put_payload_default("currency", invoice.currency)
    |> H.put_payload_default("total_amount", invoice.total_amount || Decimal.new("0"))
    |> H.put_payload_default("lines", [])
    |> H.put_payload_default("document_number", invoice.document_number)
    |> H.put_payload_default("customer_id", invoice.customer_id)
    |> H.put_payload_default("status", approval_status)
    |> H.put_payload_default("approval_status", approval_status)
    |> H.put_payload_default("payment_status", payment_status)
    |> H.put_payload_default("amount_paid", Map.get(invoice, :amount_paid))
    |> H.put_payload_default("document_date", invoice.document_date)
    |> H.put_payload_default("effective_date", invoice.effective_date)
    |> H.put_payload_default("due_at", invoice.due_date)
    |> H.put_payload_default("metadata", Map.get(invoice, :metadata) || %{})
    |> H.merge_string_attrs(normalize_update_params(params))
    |> maybe_put_status(params["status"])
  end

  def normalize_update_params(params) do
    %{}
    |> maybe_put(:approval_status, params["status"])
    |> maybe_put(:currency, params["currency"])
    |> maybe_put(:total_amount, params["total_amount"])
    |> maybe_put(:document_number, params["document_number"])
    |> maybe_put(:subsidiary_id, params["subsidiary_id"])
    |> maybe_put(:customer_id, params["customer_id"])
    |> maybe_put(:document_date, params["document_date"])
    |> maybe_put(:effective_date, params["effective_date"])
    |> maybe_put(:issued_at, params["issued_at"])
    |> maybe_put(:due_at, params["due_at"])
    |> maybe_put(:terms, params["terms"])
    |> maybe_put(:memo, params["memo"])
    |> maybe_put(:ship_method, params["ship_method"])
    |> maybe_put(:tax_behavior, params["tax_behavior"])
    |> H.put_list_param(:discount_details, params["discount_details"])
    |> maybe_put(:shipping_details, params["shipping_details"])
    |> maybe_put(:billing_address, params["billing_address"])
    |> maybe_put(:shipping_address, params["shipping_address"])
    |> H.put_list_param(:lines, params["lines"])
    |> maybe_put(:dimensions, params["dimensions"])
    |> maybe_put(:metadata, params["metadata"])
  end

  defp maybe_put_status(payload, status) when status in [nil, ""], do: payload
  defp maybe_put_status(payload, status), do: Map.put(payload, "status", status)
end

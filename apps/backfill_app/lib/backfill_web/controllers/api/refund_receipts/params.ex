# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.RefundReceipts.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias Backfill.Contracts.Surface.RefundReceipt, as: Contract
  alias BackfillWeb.Api.ControllerHelpers, as: H

  @canonical_business_fields ~w(
    document_number subsidiary_id customer_id payment_id original_payment_currency charge_id
    deposit_to_account_id credit_memo_id status reason memo refund_method currency total_amount
    subtotal tax_amount discount_amount document_date effective_date refund_date
    balance_transaction_id fee_amount net_amount fee_details source_currency settlement_currency
    exchange_rate lines dimensions source_metadata metadata billing_address shipping_address
    billing_state billing_country_code
  )

  def normalize_create_attrs(params, _tenant_id, source_system, opts \\ []) do
    default_refund_id = Keyword.get(opts, :default_refund_id, Ash.UUID.generate())

    params
    |> maybe_put_new("refund_id", params["source_id"])
    |> Map.put("source_system", source_system)
    |> Map.put_new("currency", "USD")
    |> Map.put_new("status", "succeeded")
    |> Map.put_new("refund_id", default_refund_id)
    |> Contract.validate()
    |> case do
      {:ok, validated} ->
        {:ok, to_workflow_payload(validated)}

      {:error, errors} ->
        {:error, errors}
    end
  end

  def normalize_update_payload(record, latest_payload, params) do
    latest_payload
    |> H.put_payload_identity(record, "refund_id")
    |> H.put_payload_default("currency", record.currency)
    |> H.put_payload_default("total_amount", record.total_amount || Decimal.new("0"))
    |> H.put_payload_default("status", record.status || :succeeded)
    |> H.put_payload_default("document_number", record.document_number)
    |> H.put_payload_default("customer_id", record.customer_id)
    |> H.put_payload_default("payment_id", record.payment_id)
    |> H.put_payload_default("refund_date", record.refund_date)
    |> H.put_payload_default("document_date", record.document_date)
    |> H.put_payload_default("effective_date", record.effective_date || record.document_date)
    |> H.merge_string_attrs(normalize_update_attrs(params))
  end

  def normalize_update_attrs(params) do
    refund_date = params["refund_date"]
    document_date = params["document_date"] || date_from_refund_date(refund_date)

    %{}
    |> maybe_put(:document_number, params["document_number"])
    |> maybe_put(:subsidiary_id, params["subsidiary_id"])
    |> maybe_put(:customer_id, params["customer_id"])
    |> maybe_put(:payment_id, params["payment_id"])
    |> maybe_put(:original_payment_currency, params["original_payment_currency"])
    |> maybe_put(:charge_id, params["charge_id"])
    |> maybe_put(:deposit_to_account_id, params["deposit_to_account_id"])
    |> maybe_put(:credit_memo_id, params["credit_memo_id"])
    |> maybe_put(:status, params["status"])
    |> maybe_put(:reason, params["reason"])
    |> maybe_put(:memo, params["memo"])
    |> maybe_put(:refund_method, params["refund_method"])
    |> maybe_put(:currency, params["currency"])
    |> maybe_put(:total_amount, params["total_amount"])
    |> maybe_put(:subtotal, params["subtotal"])
    |> maybe_put(:tax_amount, params["tax_amount"])
    |> maybe_put(:discount_amount, params["discount_amount"])
    |> maybe_put(:document_date, document_date)
    |> maybe_put(:effective_date, params["effective_date"] || document_date)
    |> maybe_put(:refund_date, refund_date)
    |> maybe_put(:balance_transaction_id, params["balance_transaction_id"])
    |> maybe_put(:fee_amount, params["fee_amount"])
    |> maybe_put(:net_amount, params["net_amount"])
    |> H.put_list_param(:fee_details, params["fee_details"])
    |> maybe_put(:source_currency, params["source_currency"])
    |> maybe_put(:settlement_currency, params["settlement_currency"])
    |> maybe_put(:exchange_rate, params["exchange_rate"])
    |> maybe_put(:source_metadata, params["source_metadata"])
    |> H.put_list_param(:lines, params["lines"])
    |> maybe_put(:dimensions, params["dimensions"])
    |> maybe_put(:metadata, params["metadata"])
    |> maybe_put(:billing_address, params["billing_address"])
    |> maybe_put(:shipping_address, params["shipping_address"])
    |> maybe_put(:billing_state, params["billing_state"])
    |> maybe_put(:billing_country_code, params["billing_country_code"])
  end

  defp to_workflow_payload(validated) do
    refund_date = validated["refund_date"]
    document_date = validated["document_date"] || date_from_refund_date(refund_date)

    validated
    |> Map.take(@canonical_business_fields)
    |> Map.put("refund_id", validated["refund_id"])
    |> Map.put("source_id", validated["refund_id"])
    |> Map.put("source_system", validated["source_system"])
    |> Map.put("document_date", stringify_value(document_date))
    |> Map.put(
      "effective_date",
      stringify_value(validated["effective_date"] || document_date)
    )
    |> Map.put("refund_date", stringify_value(validated["refund_date"]))
    |> Map.new(fn {key, value} -> {key, stringify_value(blank_to_nil(value))} end)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp maybe_put_new(map, _key, nil), do: map
  defp maybe_put_new(map, key, value), do: Map.put_new(map, key, value)

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp date_from_refund_date(%DateTime{} = dt), do: DateTime.to_date(dt)
  defp date_from_refund_date(%Date{} = date), do: date
  defp date_from_refund_date(_), do: nil

  defp stringify_value(nil), do: nil
  defp stringify_value(%Decimal{} = decimal), do: Decimal.to_string(decimal)
  defp stringify_value(%Date{} = date), do: Date.to_iso8601(date)
  defp stringify_value(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp stringify_value(value), do: value
end

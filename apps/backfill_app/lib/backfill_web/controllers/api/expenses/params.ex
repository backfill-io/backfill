# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Expenses.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias BackfillWeb.Api.ControllerHelpers, as: H
  alias BackfillWeb.Api.PaymentReportingParams

  def normalize_create_payload(params, source_system, opts \\ []) do
    document_date = params["document_date"] || params["expense_date"]

    payload =
      params
      |> Map.delete("receipt_storage_path")
      |> maybe_put_new("expense_id", params["source_id"])
      |> maybe_put_new("line_items", params["lines"])
      |> maybe_put_new("status", params["approval_status"])
      |> maybe_put_new("document_date", document_date)
      |> maybe_put_new("effective_date", params["effective_date"] || document_date)
      |> Map.put("source_system", source_system)
      |> PaymentReportingParams.normalize_1099(params)

    if Keyword.get(opts, :generate_id?, true) do
      Map.put_new(payload, "expense_id", "#{source_system}_#{System.unique_integer([:positive])}")
    else
      payload
    end
  end

  def normalize_update_payload(expense, latest_payload, params) do
    latest_payload
    |> H.put_payload_identity(expense, "expense_id")
    |> H.put_payload_default("amount", expense.amount || Decimal.new("0"))
    |> H.put_payload_default("currency", expense.currency)
    |> H.put_payload_default("status", expense.approval_status)
    |> H.put_payload_default("document_date", expense.document_date || expense.expense_date)
    |> H.put_payload_default("effective_date", expense.effective_date || expense.document_date)
    |> H.put_payload_default("expense_date", expense.expense_date)
    |> PaymentReportingParams.reset_method_type(params)
    |> H.merge_string_attrs(normalize_update_params(params))
    |> PaymentReportingParams.normalize_1099(params)
  end

  def normalize_update_params(params) do
    %{}
    |> maybe_put(:expense_number, params["expense_number"])
    |> maybe_put(:amount, params["amount"])
    |> maybe_put(:currency, params["currency"])
    |> maybe_put(:tax_amount, params["tax_amount"])
    |> maybe_put(:document_date, params["document_date"] || params["expense_date"])
    |> maybe_put(
      :effective_date,
      params["effective_date"] || params["document_date"] || params["expense_date"]
    )
    |> maybe_put(:expense_date, params["expense_date"])
    |> maybe_put(:description, params["description"])
    |> maybe_put(:category, params["category"])
    |> maybe_put(:vendor_id, params["vendor_id"])
    |> maybe_put(:vendor_name, params["vendor_name"])
    |> maybe_put(:is_1099_eligible, params["is_1099_eligible"])
    |> maybe_put(:form_1099_type, params["form_1099_type"])
    |> maybe_put(:expense_account_id, params["expense_account_id"])
    |> maybe_put(:expense_account_code, params["expense_account_code"])
    |> maybe_put(:payment_method, params["payment_method"])
    |> maybe_put(:payment_account_id, params["payment_account_id"])
    |> maybe_put(:receipt_url, params["receipt_url"])
    |> maybe_put(:receipt_filename, params["receipt_filename"])
    |> maybe_put(:receipt_content_type, params["receipt_content_type"])
    |> maybe_put(:metadata, params["metadata"])
  end

  defp maybe_put_new(map, _key, nil), do: map
  defp maybe_put_new(map, key, value), do: Map.put_new(map, key, value)
end

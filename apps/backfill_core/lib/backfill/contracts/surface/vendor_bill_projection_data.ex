# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.VendorBillProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted vendor bill resources.

  Vendor bills keep some fields on the Ash resource and some only in the latest
  canonical payload, so this adapter merges both sources for API consumers.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.RollupResolver
  alias Backfill.Contracts.Surface.VendorBillProjectionMetadata

  @list_attributes ~w(
    id source_id source_system connection_id
    document_number document_date bill_date due_date
    vendor_id currency total_amount amount_remaining
    approval_status metadata
  )a

  @doc "Vendor bill attributes for list rows."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    lines = Keyword.get(opts, :lines, current_lines(document))
    rollups = RollupResolver.resolve(document, lines, payload)

    resource_values = %{
      "id" => Map.get(document, :id),
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "connection_id" => Map.get(document, :connection_id),
      "document_number" => Map.get(document, :document_number),
      "currency" => Map.get(document, :currency),
      "total_amount" => Map.get(document, :total_amount),
      "amount_remaining" => Map.get(document, :amount_remaining),
      "bill_date" => Map.get(document, :bill_date),
      "due_date" => Map.get(document, :due_date),
      "vendor_id" => Map.get(document, :vendor_id),
      "is_1099_eligible" => Map.get(document, :is_1099_eligible),
      "form_1099_type" => Map.get(document, :form_1099_type),
      "lines" => Enum.map(List.wrap(lines), &build_line/1),
      "dimensions" => %{},
      "metadata" => Map.get(document, :metadata) || %{}
    }

    payload_values =
      payload
      |> Map.take(Map.keys(resource_values) ++ ["status", "approval_status", "paid_date"])
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    approval_status =
      Enum.find_value(
        [
          payload["approval_status"],
          payload["status"],
          ProjectionSupport.stringify_status(Map.get(document, :approval_status))
        ],
        & &1
      )

    document_date =
      Enum.find_value(
        [
          payload["document_date"],
          Map.get(document, :document_date),
          payload["bill_date"],
          Map.get(document, :bill_date)
        ],
        & &1
      )

    effective_date =
      Enum.find_value(
        [payload["effective_date"], Map.get(document, :effective_date), document_date],
        & &1
      )

    resource_values
    |> Map.merge(payload_values)
    |> Map.merge(%{
      "approval_status" => approval_status,
      "discount_amount" => rollups.discount_amount,
      "document_date" => document_date,
      "effective_date" => effective_date,
      "purchase_order_id" => payload["purchase_order_id"],
      "status" => payload["status"] || approval_status,
      "subtotal" => rollups.subtotal,
      "tax_amount" => rollups.tax_amount
    })
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(Keyword.put(opts, :lines, []))
    |> VendorBillProjectionMetadata.serialize_row()
  end

  defp current_lines(document) do
    document
    |> Map.get(:document_lines, [])
    |> List.wrap()
    |> Enum.map(&build_line/1)
  end

  defp build_line(%{} = line) do
    dimensions = Map.get(line, :dimensions, %{}) || %{}

    %{
      "line_number" => Map.get(line, :line_number),
      "line_key" => Map.get(line, :line_key) || Map.get(dimensions, "line_key"),
      "line_ref" => Map.get(dimensions, "line_ref"),
      "line_type" => normalize_line_type(Map.get(line, :line_type)),
      "description" => Map.get(line, :description),
      "amount" => Map.get(line, :amount),
      "currency" => Map.get(dimensions, "currency"),
      "quantity" => Map.get(line, :quantity),
      "unit_amount" => Map.get(dimensions, "unit_amount"),
      "sku" => Map.get(dimensions, "sku"),
      "product_id" => Map.get(dimensions, "product_id"),
      "tax_code" => Map.get(dimensions, "tax_code"),
      "tax_amount" => Map.get(dimensions, "tax_amount"),
      "taxable_amount" => Map.get(dimensions, "taxable_amount"),
      "tax_rate" => Map.get(dimensions, "tax_rate"),
      "tax_status" => Map.get(dimensions, "tax_status"),
      "tax_exempt_reason" => Map.get(dimensions, "tax_exempt_reason"),
      "tax_details" => Map.get(dimensions, "tax_details") || [],
      "discount_amount" => Map.get(dimensions, "discount_amount"),
      "amount_includes_tax" => Map.get(dimensions, "amount_includes_tax"),
      "product" => Map.get(dimensions, "product"),
      "account_id" => Map.get(dimensions, "account_id"),
      "account_code" => Map.get(dimensions, "account_code"),
      "billable" => Map.get(dimensions, "billable"),
      "customer_id" => Map.get(dimensions, "customer_id"),
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_line_type("line_item"), do: nil
  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type), do: type
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.VendorCreditProjectionData do
  @moduledoc """
  Builds projection input maps from persisted vendor credit resources.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.RollupResolver
  alias Backfill.Contracts.Surface.VendorCreditProjectionMetadata
  alias Backfill.Contracts.Surface.VendorCreditStatus

  @list_attributes ~w(
    source_id source_system document_number credit_date vendor_id vendor_name
    approval_status application_status currency total_amount amount_remaining
  )a

  @doc "Vendor credit attributes for list rows."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    lines = Keyword.get(opts, :lines, current_lines(document))
    rollups = RollupResolver.resolve(document, lines, payload)
    document_date = Map.get(document, :document_date) || Map.get(document, :credit_date)
    effective_date = Map.get(document, :effective_date) || document_date

    %{
      "credit_id" => Map.get(document, :source_id),
      "document_number" => Map.get(document, :document_number),
      "vendor_id" => Map.get(document, :vendor_id),
      "vendor_name" => vendor_name(document),
      "vendor" => vendor_display(document),
      "status" => VendorCreditStatus.display_status(document),
      "approval_status" =>
        ProjectionSupport.stringify_status(Map.get(document, :approval_status)),
      "application_status" =>
        ProjectionSupport.stringify_status(Map.get(document, :application_status)),
      "currency" => Map.get(document, :currency),
      "total_amount" => Map.get(document, :total_amount),
      "subtotal" => rollups.subtotal,
      "tax_amount" => rollups.tax_amount,
      "discount_amount" => rollups.discount_amount,
      "amount_remaining" => Map.get(document, :amount_remaining),
      "document_date" => document_date,
      "effective_date" => effective_date,
      "credit_date" => Map.get(document, :credit_date),
      "description" => Map.get(document, :description),
      "source_system" => Map.get(document, :source_system),
      "lines" => Enum.map(List.wrap(lines), &build_line/1),
      "metadata" => Map.get(document, :metadata) || %{}
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(Keyword.put(opts, :lines, []))
    |> VendorCreditProjectionMetadata.serialize_row()
  end

  defp current_lines(document) do
    case Map.get(document, :document_lines) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp build_line(%{} = line) do
    dimensions = Map.get(line, :dimensions, %{}) || %{}

    %{
      "line_number" => Map.get(line, :line_number),
      "line_key" => Map.get(line, :line_key) || Map.get(dimensions, "line_key"),
      "line_type" => normalize_line_type(Map.get(line, :line_type)),
      "description" => Map.get(line, :description),
      "amount" => Map.get(line, :amount),
      "quantity" => Map.get(line, :quantity),
      "unit_amount" => Map.get(dimensions, "unit_amount"),
      "account_id" => Map.get(dimensions, "account_id"),
      "account_code" => Map.get(dimensions, "account_code"),
      "class_id" => Map.get(dimensions, "class_id"),
      "location_id" => Map.get(dimensions, "location_id"),
      "tax_code" => Map.get(dimensions, "tax_code"),
      "tax_amount" => Map.get(dimensions, "tax_amount"),
      "bill_line_ref" => Map.get(dimensions, "bill_line_ref"),
      "reason_code" => Map.get(dimensions, "reason_code"),
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_line_type("line_item"), do: nil
  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type), do: type

  defp vendor_display(document) do
    vendor_name(document) || Map.get(document, :vendor_id)
  end

  defp vendor_name(%{vendor_name: name}) when is_binary(name) and name != "", do: name
  defp vendor_name(%{vendor: %{name: name}}) when is_binary(name) and name != "", do: name
  defp vendor_name(_document), do: nil
end

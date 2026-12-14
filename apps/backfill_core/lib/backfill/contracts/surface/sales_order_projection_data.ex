# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.SalesOrderProjectionData do
  @moduledoc """
  Builds projection input maps from persisted sales order resources.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.RollupResolver
  alias Backfill.Contracts.Surface.SalesOrderProjectionMetadata

  @list_attributes ~w(
    id source_id source_system document_number customer_id
    status approval_status currency total_amount issued_at
  )a

  @doc "Sales order attributes for list rows. The query joins the customer name separately."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    lines = Keyword.get(opts, :lines, current_lines(document))
    rollups = RollupResolver.resolve(document, lines, payload)

    %{
      "id" => Map.get(document, :id),
      "sales_order_id" => Map.get(document, :source_id),
      "document_number" => Map.get(document, :document_number),
      "customer_id" => ProjectionSupport.stringify_id(Map.get(document, :customer_id)),
      "customer_name" => customer_name(document),
      "customer" => customer_display(document),
      "status" => ProjectionSupport.stringify_status(Map.get(document, :status)),
      "approval_status" =>
        ProjectionSupport.stringify_status(Map.get(document, :approval_status)),
      "currency" => Map.get(document, :currency),
      "total_amount" => Map.get(document, :total_amount),
      "subtotal" => rollups.subtotal,
      "tax_amount" => rollups.tax_amount,
      "discount_amount" => rollups.discount_amount,
      "issued_at" => Map.get(document, :issued_at),
      "source_system" => Map.get(document, :source_system),
      "lines" => Enum.map(List.wrap(lines), &build_line/1),
      "metadata" => Map.get(document, :metadata) || %{}
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(Keyword.put(opts, :lines, []))
    |> SalesOrderProjectionMetadata.serialize_row()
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
      "fulfilled_quantity" => Map.get(dimensions, "fulfilled_quantity"),
      "invoiced_quantity" => Map.get(dimensions, "invoiced_quantity"),
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_line_type("line_item"), do: nil
  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type), do: type

  defp customer_display(document) do
    customer_name(document) || ProjectionSupport.stringify_id(Map.get(document, :customer_id))
  end

  defp customer_name(document) do
    Map.get(document, :customer_name) ||
      case Map.get(document, :customer) do
        %{name: name} -> name
        _ -> nil
      end
  end
end

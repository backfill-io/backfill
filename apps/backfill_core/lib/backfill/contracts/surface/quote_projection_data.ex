# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.QuoteProjectionData do
  @moduledoc """
  Builds projection input maps from persisted quote resources.
  """

  alias Backfill.Contracts.Surface.QuoteProjectionMetadata
  alias Backfill.Contracts.Surface.RollupResolver
  alias Backfill.Contracts.ProjectionSupport

  @list_attributes ~w(
    source_id source_system document_number issued_at expires_at
    customer_id customer_name status approval_status currency total_amount
  )a

  @doc "Quote attributes for list rows."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    lines = Keyword.get(opts, :lines, current_lines(document))
    rollups = RollupResolver.resolve(document, lines, payload)

    %{
      "quote_id" => Map.get(document, :source_id),
      "document_number" => Map.get(document, :document_number),
      "customer_id" => Map.get(document, :customer_id),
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
      "expires_at" => Map.get(document, :expires_at),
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
    |> QuoteProjectionMetadata.serialize_row()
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
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_line_type("line_item"), do: nil
  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type), do: type

  defp customer_display(document) do
    customer_name(document) || Map.get(document, :customer_id)
  end

  defp customer_name(%{customer_name: name}) when is_binary(name) and name != "", do: name
  defp customer_name(%{customer: %{name: name}}) when is_binary(name) and name != "", do: name
  defp customer_name(_document), do: nil
end

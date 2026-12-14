# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.CreditMemoProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted credit memo resources.

  Credit memos keep some fields on the Ash resource and some only in the latest
  canonical payload, so this adapter merges both sources for API
  consumers.
  """

  alias Backfill.Contracts.Canonical.CreditMemoStatus
  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.RollupResolver

  @list_attributes ~w(
    source_system document_number document_date effective_date issued_at
    customer_id approval_status application_status currency total_amount amount_remaining
  )a

  @doc "Credit memo attributes for list rows. The query joins the customer name and source ID."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    lines = Keyword.get(opts, :lines, current_lines(document))
    rollups = RollupResolver.resolve(document, lines, payload)

    document_date =
      payload["document_date"] ||
        Map.get(document, :document_date) ||
        case Map.get(document, :issued_at) do
          %DateTime{} = issued_at -> DateTime.to_date(issued_at)
          _ -> nil
        end

    %{
      "id" => payload["id"] || Map.get(document, :id),
      "source_id" => payload["source_id"] || Map.get(document, :source_id),
      "source_system" => payload["source_system"] || Map.get(document, :source_system),
      "connection_id" => payload["connection_id"] || Map.get(document, :connection_id),
      "document_number" => payload["document_number"] || Map.get(document, :document_number),
      "status" => payload["status"] || current_status(document),
      "approval_status" =>
        payload["approval_status"] ||
          ProjectionSupport.stringify_status(Map.get(document, :approval_status)),
      "reason_code" => payload["reason_code"],
      "currency" => payload["currency"] || Map.get(document, :currency),
      "total_amount" => payload["total_amount"] || Map.get(document, :total_amount),
      "subtotal" => rollups.subtotal,
      "tax_amount" => rollups.tax_amount,
      "discount_amount" => rollups.discount_amount,
      "document_date" => document_date,
      "effective_date" =>
        payload["effective_date"] || Map.get(document, :effective_date) || document_date,
      "issued_at" => payload["issued_at"] || Map.get(document, :issued_at),
      "applied_at" => payload["applied_at"],
      "refunded_at" => payload["refunded_at"],
      "customer_id" => payload["customer_id"] || customer_source_id(document),
      "invoice_id" => payload["invoice_id"],
      "lines" => payload["lines"] || Enum.map(List.wrap(lines), &build_line/1),
      "dimensions" => payload["dimensions"] || %{},
      "metadata" => payload["metadata"] || Map.get(document, :metadata) || %{}
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(opts)
    |> Map.merge(%{
      "customer" => customer_display(document),
      "amount_remaining" => Map.get(document, :amount_remaining),
      "status" => CreditMemoStatus.display_status(document)
    })
    |> Backfill.Contracts.Surface.CreditMemoProjectionMetadata.serialize_row()
  end

  defp current_lines(document) do
    case Map.get(document, :document_lines, []) do
      %Ash.NotLoaded{} -> []
      nil -> []
      lines -> Enum.map(List.wrap(lines), &build_line/1)
    end
  end

  defp current_status(document) do
    case Map.get(document, :approval_status) do
      :void -> "void"
      _ -> ProjectionSupport.stringify_status(Map.get(document, :application_status))
    end
  end

  defp customer_source_id(document) do
    case Map.get(document, :customer) do
      %{source_id: source_id} when is_binary(source_id) -> source_id
      _ -> Map.get(document, :customer_source_id) || Map.get(document, :customer_id)
    end
  end

  defp customer_display(document) do
    cond do
      is_binary(Map.get(document, :customer_name)) ->
        Map.get(document, :customer_name)

      match?(%{name: _}, Map.get(document, :customer)) ->
        Map.get(document.customer, :name)

      is_binary(Map.get(document, :customer_source_id)) ->
        Map.get(document, :customer_source_id)

      true ->
        customer_source_id(document)
    end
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
      "invoice_line_ref" => Map.get(dimensions, "invoice_line_ref"),
      "reason_code" => Map.get(dimensions, "reason_code"),
      "return_quantity" => Map.get(dimensions, "return_quantity"),
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_line_type("line_item"), do: nil
  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type) when is_atom(type), do: Atom.to_string(type)
  defp normalize_line_type(type), do: type
end

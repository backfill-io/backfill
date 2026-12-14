# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.SalesReceiptProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted sales receipt resources.

  Sales receipts keep some fields on the Ash resource and some only in the latest
  canonical payload, so this adapter merges both sources for API, dataset,
  and export consumers.
  """

  alias Backfill.Contracts.Surface.SalesReceiptProjectionMetadata
  alias Backfill.Contracts.ProjectionSupport

  @list_attributes ~w(
    id source_system document_number document_date effective_date receipt_date
    customer_id customer_name description category approval_status
    total_amount amount currency
  )a

  @doc "Sales receipt attributes for list rows. The latest version supplies the payment method."
  def list_attributes, do: @list_attributes

  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    current = current_sales_receipt_fields(document)
    rollups = resolve_rollups(document, payload, current)

    %{
      "id" => current["id"] || payload["id"],
      "source_id" => current["source_id"] || payload["source_id"],
      "source_system" => current["source_system"] || payload["source_system"],
      "connection_id" => current["connection_id"] || payload["connection_id"],
      "document_number" => current["document_number"] || payload["document_number"],
      "customer_id" => payload["customer_id"] || current["customer_id"],
      "status" => current["status"] || payload["status"],
      "currency" => current["currency"] || payload["currency"],
      "total_amount" => current["total_amount"] || payload["total_amount"],
      "subtotal" => current["subtotal"] || payload["subtotal"] || rollups["subtotal"],
      "tax_amount" => current["tax_amount"] || payload["tax_amount"] || rollups["tax"],
      "discount_amount" =>
        current["discount_amount"] || payload["discount_amount"] || rollups["discounts"],
      "payment_method" => payload["payment_method"] || current["payment_method"],
      "document_date" => current["document_date"] || payload["document_date"],
      "effective_date" => current["effective_date"] || payload["effective_date"],
      "receipt_date" => current["receipt_date"] || payload["receipt_date"],
      "sales_rep_id" => current["sales_rep_id"] || payload["sales_rep_id"],
      "ship_method" => current["ship_method"] || payload["ship_method"],
      "revenue_account_id" => current["revenue_account_id"] || payload["revenue_account_id"],
      "deposit_to_account_id" =>
        current["deposit_to_account_id"] || payload["deposit_to_account_id"],
      "deposit_to_account_code" =>
        payload["deposit_to_account_code"] || current["deposit_to_account_code"],
      "location_id" => payload["location_id"] || current["location_id"],
      "register_id" => payload["register_id"] || current["register_id"],
      "memo" => current["memo"] || payload["memo"],
      "lines" => merged_lines(document, payload, current),
      "dimensions" => payload["dimensions"] || current["dimensions"] || %{},
      "metadata" => current["metadata"] || payload["metadata"] || %{},
      "customer_name" => current["customer_name"] || metadata_value(payload, "customer_name"),
      "description" => current["description"] || payload["memo"],
      "category" => current["category"] || metadata_value(payload, "category"),
      "approval_status" => current["approval_status"]
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(opts)
    |> SalesReceiptProjectionMetadata.serialize_row()
  end

  defp merged_lines(document, payload, current) do
    case payload["lines"] || payload["line_items"] do
      lines when is_list(lines) -> Enum.map(lines, &normalize_payload_line/1)
      _ -> current["lines"] || current_lines(document)
    end
  end

  defp current_sales_receipt_fields(document) do
    total_amount = Map.get(document, :total_amount) || Map.get(document, :amount)

    %{
      "id" => Map.get(document, :id),
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "connection_id" => Map.get(document, :connection_id),
      "document_number" => Map.get(document, :document_number),
      "customer_id" => customer_source_id(document),
      "status" => current_status(document),
      "currency" => Map.get(document, :currency),
      "total_amount" => total_amount,
      "subtotal" => Map.get(document, :subtotal),
      "tax_amount" => Map.get(document, :tax_amount),
      "discount_amount" => Map.get(document, :discount_amount),
      "payment_method" => nil,
      "document_date" => Map.get(document, :document_date) || Map.get(document, :receipt_date),
      "effective_date" =>
        Map.get(document, :effective_date) ||
          Map.get(document, :document_date) ||
          Map.get(document, :receipt_date),
      "receipt_date" => Map.get(document, :receipt_date),
      "sales_rep_id" => Map.get(document, :sales_rep_id),
      "ship_method" => Map.get(document, :ship_method),
      "revenue_account_id" => Map.get(document, :revenue_account_id),
      "deposit_to_account_id" => Map.get(document, :deposit_account_id),
      "deposit_to_account_code" => nil,
      "location_id" => nil,
      "register_id" => nil,
      "memo" => Map.get(document, :description),
      "lines" => current_lines(document),
      "dimensions" => %{},
      "metadata" => Map.get(document, :metadata) || %{},
      "customer_name" => customer_display(document),
      "description" => Map.get(document, :description),
      "category" => Map.get(document, :category),
      "approval_status" => ProjectionSupport.stringify_status(Map.get(document, :approval_status))
    }
  end

  defp current_lines(document) do
    case Map.get(document, :document_lines, []) do
      %Ash.NotLoaded{} -> []
      nil -> []
      lines -> Enum.map(List.wrap(lines), &build_line/1)
    end
  end

  defp build_line(%{} = line) do
    dimensions = Map.get(line, :dimensions, %{}) || %{}

    %{
      "line_number" => normalize_line_number(Map.get(line, :line_number)),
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
      "discount_amount" => Map.get(dimensions, "discount_amount"),
      "account_id" => Map.get(dimensions, "account_id"),
      "amount_includes_tax" => Map.get(dimensions, "amount_includes_tax"),
      "product" => Map.get(dimensions, "product"),
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_payload_line(%{} = line) do
    dimensions = map_value(line, "dimensions") || %{}

    %{
      "line_number" => normalize_line_number(map_value(line, "line_number")),
      "line_key" => map_value(line, "line_key") || Map.get(dimensions, "line_key"),
      "line_ref" => map_value(line, "line_ref"),
      "line_type" => normalize_line_type(map_value(line, "line_type")),
      "description" => map_value(line, "description"),
      "amount" => map_value(line, "amount"),
      "currency" => map_value(line, "currency"),
      "quantity" => map_value(line, "quantity"),
      "unit_amount" => map_value(line, "unit_amount"),
      "sku" => map_value(line, "sku"),
      "product_id" => map_value(line, "product_id"),
      "tax_code" => map_value(line, "tax_code"),
      "tax_amount" => map_value(line, "tax_amount"),
      "discount_amount" => map_value(line, "discount_amount"),
      "account_id" => map_value(line, "account_id"),
      "amount_includes_tax" => map_value(line, "amount_includes_tax"),
      "product" => map_value(line, "product"),
      "dimensions" => dimensions,
      "metadata" => map_value(line, "metadata") || %{}
    }
  end

  defp normalize_payload_line(_), do: %{}

  defp resolve_rollups(document, payload, current) do
    lines = merged_lines(document, payload, current)

    calculation_totals =
      payload
      |> metadata_value("calculation")
      |> case do
        %{"totals" => totals} -> totals
        _ -> nil
      end

    cond do
      is_map(calculation_totals) ->
        %{
          "subtotal" => map_value(calculation_totals, "subtotal"),
          "tax" => map_value(calculation_totals, "tax"),
          "discounts" => map_value(calculation_totals, "discount")
        }

      lines != [] ->
        build_rollups_from_lines(lines)

      true ->
        %{
          "subtotal" => Map.get(document, :subtotal) || Decimal.new("0"),
          "tax" => Map.get(document, :tax_amount) || Decimal.new("0"),
          "discounts" => Map.get(document, :discount_amount) || Decimal.new("0")
        }
    end
  end

  defp build_rollups_from_lines(lines) do
    {subtotal, tax, discounts} =
      Enum.reduce(
        List.wrap(lines),
        {Decimal.new("0"), Decimal.new("0"), Decimal.new("0")},
        fn line, {subtotal, tax, discounts} ->
          amount = decimal_value(map_value(line, "amount"))

          case normalize_line_type(map_value(line, "line_type")) do
            "tax" -> {subtotal, Decimal.add(tax, amount), discounts}
            "discount" -> {subtotal, tax, Decimal.add(discounts, amount)}
            _ -> {Decimal.add(subtotal, amount), tax, discounts}
          end
        end
      )

    %{"subtotal" => subtotal, "tax" => tax, "discounts" => discounts}
  end

  defp current_status(document) do
    case Map.get(document, :approval_status) do
      :approved -> "closed"
      "approved" -> "closed"
      :pending_approval -> "pending_approval"
      "pending_approval" -> "pending_approval"
      :draft -> "draft"
      "draft" -> "draft"
      :rejected -> "rejected"
      "rejected" -> "rejected"
      :void -> "void"
      "void" -> "void"
      status -> ProjectionSupport.stringify_status(status)
    end
  end

  defp customer_source_id(document) do
    case Map.get(document, :customer) do
      %{source_id: source_id} when is_binary(source_id) -> source_id
      _ -> Map.get(document, :customer_id)
    end
  end

  defp customer_display(document) do
    cond do
      is_binary(Map.get(document, :customer_name)) ->
        Map.get(document, :customer_name)

      match?(%{name: _}, Map.get(document, :customer)) ->
        Map.get(document.customer, :name)

      true ->
        customer_source_id(document)
    end
  end

  defp metadata_value(payload, key) do
    case Map.get(payload, "metadata") do
      %{} = metadata -> Map.get(metadata, key)
      _ -> nil
    end
  end

  defp map_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(map, key)
  end

  defp normalize_line_type("line_item"), do: "product"
  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type) when is_atom(type), do: Atom.to_string(type)
  defp normalize_line_type(type), do: type

  defp normalize_line_number(nil), do: nil

  defp normalize_line_number(value) when is_binary(value) do
    case Integer.parse(value) do
      {line_number, ""} -> line_number
      _ -> value
    end
  end

  defp normalize_line_number(value), do: value

  defp decimal_value(nil), do: Decimal.new("0")
  defp decimal_value(%Decimal{} = value), do: value
  defp decimal_value(value) when is_binary(value), do: Decimal.new(value)
  defp decimal_value(value) when is_integer(value), do: Decimal.new(value)

  defp decimal_value(value) when is_float(value) do
    value
    |> :erlang.float_to_binary([:compact, decimals: 6])
    |> Decimal.new()
  end

  defp decimal_value(_), do: Decimal.new("0")
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.InvoiceProjectionData do
  @moduledoc """
  Builds canonical-style projection input maps from persisted invoice resources.

  This lets multiple consumers derive their output shape from the same invoice
  projection specs without reimplementing invoice/document-line traversal.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.InvoiceProjectionMetadata
  alias Decimal, as: D

  @list_attributes ~w(
    id source_id source_system connection_id
    document_number document_date effective_date due_date
    subsidiary_id currency total_amount balance_due
    approval_status subtotal tax_amount discount_amount
    recorded_at metadata
  )a

  @doc "Invoice attributes for list rows. The query loads the customer and latest version separately."
  def list_attributes, do: @list_attributes

  @doc "Prefer the canonical due date, then the stored due date, with the accounting date as a last resort."
  def due_at(document, version_due_at) do
    Enum.find(
      [
        version_due_at,
        Map.get(document, :due_at),
        Map.get(document, :due_date),
        Map.get(document, :effective_date)
      ],
      &(&1 not in [nil, ""])
    )
  end

  def from_document(document, opts \\ []) do
    lines = Keyword.get(opts, :lines, Map.get(document, :document_lines, []))
    payload = Keyword.get(opts, :payload, %{}) || %{}
    rollups = resolve_rollups(document, lines, payload)

    due_at = due_at(document, map_get(payload, "due_at"))

    %{
      "id" => Map.get(document, :id),
      "source_id" => Map.get(document, :source_id),
      "source_system" => Map.get(document, :source_system),
      "connection_id" => Map.get(document, :connection_id),
      "subsidiary_id" => Map.get(document, :subsidiary_id),
      "document_number" => Map.get(document, :document_number),
      "currency" => Map.get(document, :currency),
      "total_amount" => Map.get(document, :total_amount),
      "balance_due" => Map.get(document, :balance_due),
      "subtotal" => rollups.subtotal,
      "tax_amount" => rollups.tax_amount,
      "tax_behavior" => Map.get(document, :tax_behavior),
      "discount_amount" => rollups.discount_amount,
      "discount_details" => Map.get(document, :discount_details) || [],
      "shipping_details" => Map.get(document, :shipping_details) || %{},
      "status" => ProjectionSupport.stringify_status(document.approval_status),
      "document_date" => Map.get(document, :document_date),
      "effective_date" => Map.get(document, :effective_date),
      "due_date" => Map.get(document, :due_date),
      "issued_at" => Map.get(document, :recorded_at),
      "due_at" => due_at,
      "terms" => Map.get(document, :terms),
      "ship_method" => Map.get(document, :ship_method),
      "customer_id" => customer_source_id(document),
      "customer_name" => customer_name(document),
      "billing_address" => Map.get(document, :billing_address),
      "shipping_address" => Map.get(document, :shipping_address),
      "customer" => customer_projection(document),
      "metadata" => document.metadata || %{},
      "lines" => Enum.map(List.wrap(lines), &build_invoice_projection_line/1)
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(Keyword.put_new(opts, :lines, []))
    # Let the renamed customer_name and resolved due_at supply these columns.
    |> Map.drop(["customer", "due_date"])
    |> InvoiceProjectionMetadata.serialize_row()
  end

  defp build_invoice_projection_line(%{} = line) do
    dimensions = Map.get(line, :dimensions, %{}) || %{}

    %{
      "line_key" => Map.get(line, :line_key) || Map.get(dimensions, "line_key"),
      "line_ref" => Map.get(dimensions, "line_ref"),
      "source_line_ref" => Map.get(dimensions, "source_line_ref"),
      "line_number" => Map.get(line, :line_number),
      "line_type" => Map.get(line, :line_type),
      "description" => Map.get(line, :description),
      "amount" => Map.get(line, :amount),
      "quantity" => Map.get(line, :quantity),
      "unit_amount" => Map.get(dimensions, "unit_amount") || Map.get(dimensions, "unit_price"),
      "sku" => Map.get(dimensions, "sku"),
      "product_id" => Map.get(dimensions, "product_id"),
      "tax_code" => Map.get(dimensions, "tax_code"),
      "tax_amount" => Map.get(dimensions, "tax_amount"),
      "taxable_amount" => Map.get(dimensions, "taxable_amount"),
      "tax_rate" => Map.get(dimensions, "tax_rate"),
      "tax_status" => Map.get(dimensions, "tax_status"),
      "tax_exempt_reason" => Map.get(dimensions, "tax_exempt_reason"),
      "amount_includes_tax" => Map.get(dimensions, "amount_includes_tax"),
      "tax_details" => Map.get(dimensions, "tax_details") || [],
      "discount_amount" => Map.get(dimensions, "discount_amount"),
      "product" => Map.get(dimensions, "product"),
      "subscription_item_id" => Map.get(dimensions, "subscription_item_id"),
      "account_id" => Map.get(dimensions, "account_id"),
      "dimensions" => dimensions,
      "metadata" => Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_invoice_projection_line(_), do: %{}

  defp customer_projection(document) do
    case Map.get(document, :customer) do
      %{source_id: source_id, name: name, email: email} ->
        %{
          "id" => source_id,
          "name" => name,
          "email" => email,
          "metadata" => %{}
        }

      %{source_id: source_id, name: name} ->
        %{
          "id" => source_id,
          "name" => name,
          "email" => nil,
          "metadata" => %{}
        }

      _ ->
        nil
    end
  end

  defp customer_name(document) do
    case Map.get(document, :customer) do
      %{name: name} -> name
      _ -> nil
    end
  end

  defp customer_source_id(document) do
    case Map.get(document, :customer) do
      %{source_id: source_id} -> source_id
      _ -> nil
    end
  end

  defp resolve_rollups(document, lines, payload) do
    subtotal = Map.get(document, :subtotal)
    tax_amount = Map.get(document, :tax_amount)
    discount_amount = Map.get(document, :discount_amount)
    total_amount = Map.get(document, :total_amount)

    cond do
      not is_nil(subtotal) and not is_nil(tax_amount) and not is_nil(discount_amount) ->
        %{
          subtotal: subtotal,
          tax_amount: tax_amount,
          discount_amount: discount_amount
        }

      is_map(get_in(payload, ["metadata", "calculation", "totals"])) ->
        calculation_totals = get_in(payload, ["metadata", "calculation", "totals"])

        %{
          subtotal: decimal_value(map_get(calculation_totals, "subtotal")),
          tax_amount: decimal_value(map_get(calculation_totals, "tax")),
          discount_amount: decimal_value(map_get(calculation_totals, "discount"))
        }

      List.wrap(lines) != [] ->
        derive_rollups_from_lines(lines)

      true ->
        %{
          subtotal: decimal_value(total_amount),
          tax_amount: D.new("0"),
          discount_amount: D.new("0")
        }
    end
  end

  defp derive_rollups_from_lines(lines) do
    {subtotal, tax_amount, discount_amount} =
      Enum.reduce(List.wrap(lines), {D.new("0"), D.new("0"), D.new("0")}, fn line,
                                                                             {
                                                                               subtotal,
                                                                               tax_amount,
                                                                               discount_amount
                                                                             } ->
        amount = decimal_value(Map.get(line, :amount))
        line_type = Map.get(line, :line_type)

        case line_type do
          :tax -> {subtotal, D.add(tax_amount, amount), discount_amount}
          "tax" -> {subtotal, D.add(tax_amount, amount), discount_amount}
          :discount -> {subtotal, tax_amount, D.add(discount_amount, amount)}
          "discount" -> {subtotal, tax_amount, D.add(discount_amount, amount)}
          _ -> {D.add(subtotal, amount), tax_amount, discount_amount}
        end
      end)

    %{
      subtotal: subtotal,
      tax_amount: tax_amount,
      discount_amount: discount_amount
    }
  end

  defp map_get(map, key) when is_map(map) do
    Map.get(map, key) ||
      case key do
        "subtotal" -> Map.get(map, :subtotal)
        "tax" -> Map.get(map, :tax)
        "discount" -> Map.get(map, :discount)
        "discounts" -> Map.get(map, :discounts)
        _ -> nil
      end
  end

  defp decimal_value(nil), do: D.new("0")
  defp decimal_value(%D{} = value), do: value
  defp decimal_value(value) when is_binary(value), do: D.new(value)
  defp decimal_value(value) when is_integer(value), do: D.new(value)

  defp decimal_value(value) when is_float(value) do
    value
    |> :erlang.float_to_binary([:compact, decimals: 6])
    |> D.new()
  end

  defp decimal_value(_), do: D.new("0")
end

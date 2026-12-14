# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.RefundReceiptProjectionData do
  @moduledoc """
  Builds projection input maps from persisted refund receipt resources.
  """

  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.RefundReceiptProjectionMetadata
  alias Backfill.Contracts.Surface.RollupResolver
  alias Backfill.Provenance.InvoiceLineIdentity

  @list_attributes ~w(
    source_id source_system document_number refund_date
    status reason currency total_amount net_amount
  )a

  @doc "Refund receipt attributes for list rows. The query joins the customer name separately."
  def list_attributes, do: @list_attributes

  # Projection fallback selection is deliberately explicit for each surface field.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def from_document(document, opts \\ []) do
    payload = Keyword.get(opts, :payload, %{}) || %{}
    lines = Keyword.get(opts, :lines, payload["lines"] || current_lines(document))
    rollups = RollupResolver.resolve(document, lines, payload)
    refund_date = Map.get(document, :refund_date) || payload["refund_date"]

    document_date =
      Map.get(document, :document_date) || payload["document_date"] ||
        case refund_date do
          %DateTime{} = dt -> DateTime.to_date(dt)
          %Date{} = date -> date
          _ -> nil
        end

    effective_date =
      Map.get(document, :effective_date) || payload["effective_date"] || document_date

    %{
      "refund_id" => Map.get(document, :source_id),
      "document_number" => Map.get(document, :document_number),
      "subsidiary_id" => Map.get(document, :subsidiary_id) || payload["subsidiary_id"],
      "customer_id" => Map.get(document, :customer_id),
      "customer_name" => customer_name(document),
      "status" => ProjectionSupport.stringify_status(Map.get(document, :status)),
      "payment_id" => Map.get(document, :payment_id),
      "original_payment_currency" => payload["original_payment_currency"],
      "charge_id" => Map.get(document, :charge_id),
      "deposit_to_account_id" => payload["deposit_to_account_id"],
      "credit_memo_id" => payload["credit_memo_id"],
      "reason" => Map.get(document, :reason),
      "memo" => payload["memo"],
      "refund_method" => payload["refund_method"],
      "currency" => Map.get(document, :currency),
      "total_amount" => Map.get(document, :total_amount),
      "subtotal" => rollups.subtotal,
      "tax_amount" => rollups.tax_amount,
      "discount_amount" => rollups.discount_amount,
      "net_amount" => Map.get(document, :net_amount),
      "balance_transaction_id" => Map.get(document, :balance_transaction_id),
      "fee_amount" => Map.get(document, :fee_amount),
      "fee_details" => Map.get(document, :fee_details) || payload["fee_details"] || [],
      "source_currency" => Map.get(document, :source_currency),
      "settlement_currency" => Map.get(document, :settlement_currency),
      "exchange_rate" => Map.get(document, :exchange_rate),
      "document_date" => document_date,
      "effective_date" => effective_date,
      "refund_date" => refund_date,
      "source_system" => Map.get(document, :source_system),
      "dimensions" => payload["dimensions"] || %{},
      "source_metadata" =>
        Map.get(document, :source_metadata) || payload["source_metadata"] || %{},
      "billing_address" => Map.get(document, :billing_address) || payload["billing_address"],
      "shipping_address" => Map.get(document, :shipping_address) || payload["shipping_address"],
      "billing_state" => Map.get(document, :billing_state) || payload["billing_state"],
      "billing_country_code" =>
        Map.get(document, :billing_country_code) || payload["billing_country_code"],
      "lines" => Enum.map(List.wrap(lines), &build_line/1),
      "metadata" => Map.get(document, :metadata) || %{}
    }
  end

  def list_row(document, opts \\ []) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document(Keyword.put(opts, :lines, []))
    |> RefundReceiptProjectionMetadata.serialize_row()
  end

  defp current_lines(document) do
    case Map.get(document, :document_lines) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  # Preserve false values while projecting the complete canonical line shape.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp build_line(%{} = line) do
    dimensions = value(line, :dimensions) || %{}
    line_ref = value(line, :line_ref) || Map.get(dimensions, "line_ref")
    line_key = value(line, :line_key) || Map.get(dimensions, "line_key")

    %{
      "line_number" => value(line, :line_number),
      "line_key" => InvoiceLineIdentity.stable_key(line_key, line_ref),
      "line_ref" => line_ref,
      "line_type" => normalize_line_type(value(line, :line_type)),
      "detail" => value(line, :detail),
      "description" => value(line, :description),
      "amount" => value(line, :amount),
      "currency" => value(line, :currency),
      "quantity" => value(line, :quantity),
      "unit_amount" => value(line, :unit_amount) || Map.get(dimensions, "unit_amount"),
      "sku" => value(line, :sku) || Map.get(dimensions, "sku"),
      "product_id" => value(line, :product_id) || Map.get(dimensions, "product_id"),
      "account_id" => value(line, :account_id) || Map.get(dimensions, "account_id"),
      "account_code" => value(line, :account_code) || Map.get(dimensions, "account_code"),
      "class_id" => value(line, :class_id) || Map.get(dimensions, "class_id"),
      "location_id" => value(line, :location_id) || Map.get(dimensions, "location_id"),
      "tax_code" => value(line, :tax_code) || Map.get(dimensions, "tax_code"),
      "tax_amount" => value(line, :tax_amount) || Map.get(dimensions, "tax_amount"),
      "taxable_amount" => value(line, :taxable_amount) || Map.get(dimensions, "taxable_amount"),
      "tax_rate" => value(line, :tax_rate) || Map.get(dimensions, "tax_rate"),
      "tax_status" => value(line, :tax_status) || Map.get(dimensions, "tax_status"),
      "tax_exempt_reason" =>
        value(line, :tax_exempt_reason) || Map.get(dimensions, "tax_exempt_reason"),
      "discount_amount" =>
        value(line, :discount_amount) || Map.get(dimensions, "discount_amount"),
      "amount_includes_tax" =>
        coalesce(value(line, :amount_includes_tax), Map.get(dimensions, "amount_includes_tax")),
      "tax_details" => value(line, :tax_details) || Map.get(dimensions, "tax_details") || [],
      "product" => value(line, :product) || Map.get(dimensions, "product") || %{},
      "payment_line_ref" =>
        value(line, :payment_line_ref) || Map.get(dimensions, "payment_line_ref"),
      "charge_line_ref" =>
        value(line, :charge_line_ref) || Map.get(dimensions, "charge_line_ref"),
      "dimensions" => dimensions,
      "metadata" => value(line, :metadata) || Map.get(dimensions, "metadata") || %{}
    }
  end

  defp build_line(_), do: %{}

  defp normalize_line_type("line_item"), do: nil
  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type), do: type

  defp value(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp coalesce(nil, fallback), do: fallback
  defp coalesce(value, _fallback), do: value

  defp customer_name(%{customer_name: name}) when is_binary(name) and name != "", do: name
  defp customer_name(%{customer: %{name: name}}) when is_binary(name) and name != "", do: name
  defp customer_name(_document), do: nil
end

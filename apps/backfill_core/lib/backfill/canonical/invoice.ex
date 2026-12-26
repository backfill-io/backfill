# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

# credo:disable-for-this-file Credo.Check.Warning.StructFieldAmount

defmodule Backfill.Canonical.Invoice.Customer do
  @moduledoc false
  defstruct [:id, :name, :email, metadata: %{}]
end

defmodule Backfill.Canonical.Invoice.Transaction do
  @moduledoc false
  defstruct [:type, :status, :amount, :currency, :occurred_at, metadata: %{}]
end

defmodule Backfill.Canonical.Invoice.LineItem do
  @moduledoc """
  Invoice line item.

  Extends the base line item fields with invoice-specific fields.
  All base fields from Shared.LineItem are copied explicitly.
  """

  defstruct [
    # Base fields (copied explicitly from Shared.LineItem)
    :line_number,
    :line_key,
    :line_ref,
    :line_type,
    :detail,
    :description,
    :amount,
    :currency,
    :quantity,
    :unit_amount,
    :sku,
    :product_id,
    :class_id,
    :location_id,
    :tax_code,
    :tax_amount,
    :taxable_amount,
    :tax_rate,
    :tax_status,
    :tax_exempt_reason,
    :discount_amount,

    # Invoice-specific extensions
    :order_line_ref,
    :fulfillment_line_ref,
    :billing_period_start,
    :billing_period_end,
    :subscription_item_id,
    :account_id,
    :account_code,

    # Fields with defaults (must come last)
    amount_includes_tax: false,
    tax_details: [],
    product: %{},
    dimensions: %{},
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          line_number: integer() | nil,
          line_key: String.t() | nil,
          line_ref: String.t() | nil,
          line_type:
            :product
            | :service
            | :discount
            | :tax
            | :shipping
            | :subtotal
            | :description_only
            | nil,
          detail: Backfill.Canonical.Shared.LineItemDetail.detail() | nil,
          description: String.t() | nil,
          amount: Decimal.t() | nil,
          currency: String.t() | nil,
          quantity: Decimal.t() | nil,
          unit_amount: Decimal.t() | nil,
          sku: String.t() | nil,
          product_id: String.t() | nil,
          class_id: String.t() | nil,
          location_id: String.t() | nil,
          tax_code: String.t() | nil,
          tax_amount: Decimal.t() | nil,
          taxable_amount: Decimal.t() | nil,
          tax_rate: Decimal.t() | nil,
          tax_status: String.t() | nil,
          tax_exempt_reason: String.t() | nil,
          discount_amount: Decimal.t() | nil,
          amount_includes_tax: boolean(),
          tax_details: [map()],
          product: map(),
          order_line_ref: String.t() | nil,
          fulfillment_line_ref: String.t() | nil,
          billing_period_start: DateTime.t() | nil,
          billing_period_end: DateTime.t() | nil,
          subscription_item_id: String.t() | nil,
          account_id: String.t() | nil,
          account_code: String.t() | nil,
          dimensions: map(),
          metadata: map()
        }
end

defmodule Backfill.Canonical.Invoice do
  @moduledoc """
  Canonical representation for invoices, capturing customers, transactions,
  products, and richly structured line items.
  """

  alias Backfill.Canonical.Document, as: CanonicalDoc
  alias Backfill.Canonical.Invoice.{Customer, LineItem, Transaction}
  alias Decimal, as: D

  defstruct [
    # Identity fields
    :id,
    :source_id,
    :source_system,
    :connection_id,
    :subsidiary_id,
    :document_number,

    # Core fields
    :currency,
    :total_amount,
    :subtotal,
    :tax_amount,
    :tax_behavior,
    :discount_amount,
    :status,
    :approval_status,
    :payment_status,
    :amount_paid,
    :balance_due,
    :document_date,
    :effective_date,
    :issued_at,
    :due_at,
    :paid_at,
    :billing_period_start,
    :billing_period_end,
    :terms,
    :memo,
    :ship_method,

    # Relationships (using canonical IDs)
    :customer_id,
    :customer_name,
    :billing_address,
    :shipping_address,

    # Embedded structures
    discount_details: [],
    shipping_details: %{},
    customer: %Customer{},
    transactions: [],
    line_items: [],
    products: [],
    dimensions: %{},
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          source_id: String.t() | nil,
          source_system: String.t() | nil,
          connection_id: String.t() | nil,
          subsidiary_id: String.t() | nil,
          document_number: String.t() | nil,
          currency: String.t() | nil,
          total_amount: Decimal.t() | nil,
          subtotal: Decimal.t() | nil,
          tax_amount: Decimal.t() | nil,
          tax_behavior: String.t() | nil,
          discount_amount: Decimal.t() | nil,
          discount_details: [map()],
          shipping_details: map(),
          status: String.t() | nil,
          approval_status: String.t() | nil,
          payment_status: String.t() | nil,
          amount_paid: Decimal.t() | nil,
          balance_due: Decimal.t() | nil,
          document_date: Date.t() | nil,
          effective_date: Date.t() | nil,
          issued_at: DateTime.t() | nil,
          due_at: DateTime.t() | nil,
          paid_at: DateTime.t() | nil,
          billing_period_start: DateTime.t() | nil,
          billing_period_end: DateTime.t() | nil,
          terms: String.t() | nil,
          memo: String.t() | nil,
          ship_method: String.t() | nil,
          customer_id: String.t() | nil,
          customer_name: String.t() | nil,
          billing_address: map() | nil,
          shipping_address: map() | nil,
          customer: Customer.t(),
          transactions: [Transaction.t()],
          line_items: [LineItem.t()],
          products: [map()],
          dimensions: map(),
          metadata: map()
        }

  @doc """
  Transforms a validated payload struct into the canonical invoice representation.
  """
  def from_payload(payload) do
    line_items =
      payload.lines
      |> List.wrap()
      |> Enum.with_index(1)
      |> Enum.map(fn {line, idx} -> canonical_line(line, idx, payload.currency) end)

    rollups = compute_rollups(line_items, payload.total_amount)
    products = derive_products(line_items)
    document_date = Map.get(payload, :document_date) || date_from(payload.issued_at)

    %__MODULE__{
      id: payload.invoice_id,
      source_id: Map.get(payload, :source_id, payload.invoice_id),
      source_system: payload.source_system || "api",
      connection_id: Map.get(payload, :connection_id),
      subsidiary_id: Map.get(payload, :subsidiary_id),
      document_number: Map.get(payload, :document_number),
      currency: payload.currency,
      total_amount: payload.total_amount,
      subtotal: rollups.subtotal,
      tax_amount: rollups.tax,
      tax_behavior: Map.get(payload, :tax_behavior),
      discount_amount: rollups.discounts,
      discount_details: Map.get(payload, :discount_details, []) || [],
      shipping_details: Map.get(payload, :shipping_details, %{}) || %{},
      status: payload.status || "received",
      approval_status: Map.get(payload, :approval_status),
      payment_status: Map.get(payload, :payment_status),
      amount_paid: Map.get(payload, :amount_paid),
      balance_due: Map.get(payload, :balance_due),
      document_date: document_date,
      effective_date: Map.get(payload, :effective_date) || document_date,
      issued_at: payload.issued_at,
      due_at: payload.due_at,
      paid_at: Map.get(payload, :paid_at),
      billing_period_start: Map.get(payload, :billing_period_start),
      billing_period_end: Map.get(payload, :billing_period_end),
      terms: Map.get(payload, :terms),
      memo: Map.get(payload, :memo),
      ship_method: Map.get(payload, :ship_method),
      customer_id: payload.customer_id,
      customer_name: Map.get(payload, :customer_name),
      billing_address: Map.get(payload, :billing_address),
      shipping_address: Map.get(payload, :shipping_address),
      customer: %Customer{
        id: payload.customer_id,
        name: Map.get(payload, :customer_name),
        metadata: %{}
      },
      transactions: build_transactions(payload),
      line_items: line_items,
      products: products,
      dimensions: Map.get(payload, :dimensions, %{}) || %{},
      metadata: payload.metadata || %{}
    }
  end

  @doc """
  Converts the canonical struct into a deeply string-keyed, serialization friendly map.
  """
  def to_map(%__MODULE__{} = canonical) do
    canonical
    |> CanonicalDoc.to_serializable_map()
    |> rename_key("line_items", "lines")
  end

  defp rename_key(map, old_key, new_key) do
    case Map.pop(map, old_key) do
      {nil, map} -> map
      {value, map} -> Map.put(map, new_key, value)
    end
  end

  defp date_from(%Date{} = date), do: date
  defp date_from(%DateTime{} = datetime), do: DateTime.to_date(datetime)
  defp date_from(%NaiveDateTime{} = datetime), do: NaiveDateTime.to_date(datetime)
  defp date_from(_), do: nil

  defp canonical_line(line, idx, currency) do
    amount = CanonicalDoc.parse_decimal(line_amount(line))
    quantity = CanonicalDoc.parse_decimal(get_field(line, :quantity, 1))

    unit_amount =
      CanonicalDoc.parse_decimal(get_field(line, :unit_amount) || get_field(line, :unit_price))

    %LineItem{
      line_number: idx,
      line_key: get_field(line, :line_key),
      line_ref: get_field(line, :line_ref),
      line_type: normalize_line_type(get_field(line, :line_type)),
      detail: CanonicalDoc.line_detail(line, normalize_line_type(get_field(line, :line_type))),
      description: get_field(line, :description),
      amount: amount,
      currency: currency,
      quantity: quantity,
      unit_amount: unit_amount,
      sku: get_field(line, :sku),
      product_id: get_field(line, :product_id) || get_field(line, :item_id),
      class_id: get_field(line, :class_id),
      location_id: get_field(line, :location_id),
      tax_code: get_field(line, :tax_code),
      tax_amount: CanonicalDoc.parse_decimal(get_field(line, :tax_amount)),
      taxable_amount: CanonicalDoc.parse_decimal(get_field(line, :taxable_amount)),
      tax_rate: CanonicalDoc.parse_decimal(get_field(line, :tax_rate)),
      tax_status: get_field(line, :tax_status),
      tax_exempt_reason: get_field(line, :tax_exempt_reason),
      discount_amount: CanonicalDoc.parse_decimal(get_field(line, :discount_amount)),
      amount_includes_tax: get_field(line, :amount_includes_tax, false),
      tax_details: CanonicalDoc.normalize_tax_details(get_field(line, :tax_details, [])),
      product: build_product_info(line),
      order_line_ref: get_field(line, :order_line_ref),
      fulfillment_line_ref: get_field(line, :fulfillment_line_ref),
      billing_period_start: get_field(line, :billing_period_start),
      billing_period_end: get_field(line, :billing_period_end),
      subscription_item_id: get_field(line, :subscription_item_id),
      account_id: get_field(line, :account_id),
      account_code: get_field(line, :account_code),
      dimensions: get_field(line, :dimensions, %{}),
      metadata: get_field(line, :metadata, %{})
    }
  end

  defp normalize_line_type(nil), do: nil
  defp normalize_line_type(type) when is_atom(type), do: type
  defp normalize_line_type("product"), do: :product
  defp normalize_line_type("service"), do: :service
  defp normalize_line_type("discount"), do: :discount
  defp normalize_line_type("tax"), do: :tax
  defp normalize_line_type("shipping"), do: :shipping
  defp normalize_line_type("subtotal"), do: :subtotal
  defp normalize_line_type("sub_total"), do: :subtotal
  defp normalize_line_type("description"), do: :description_only
  defp normalize_line_type("description_only"), do: :description_only
  defp normalize_line_type("line_item"), do: :product
  defp normalize_line_type(_), do: nil

  defp build_product_info(line) do
    %{
      sku: get_field(line, :sku),
      name: get_field(line, :product_name),
      description: get_field(line, :description),
      capability: get_field(line, :capability)
    }
  end

  defp get_field(map, key, default \\ nil) do
    Map.get(map, key) || Map.get(map, to_string(key)) || default
  end

  defp line_amount(line), do: get_field(line, :amount, "0")

  defp compute_rollups(line_items, total_amount) do
    {subtotal, tax, discounts, shipping} =
      Enum.reduce(line_items, {D.new(0), D.new(0), D.new(0), D.new(0)}, fn item,
                                                                           {subtotal, tax,
                                                                            discounts, shipping} ->
        amount = item.amount || D.new(0)

        case item.line_type do
          :tax -> {subtotal, D.add(tax, amount), discounts, shipping}
          :discount -> {subtotal, tax, D.add(discounts, amount), shipping}
          :shipping -> {subtotal, tax, discounts, D.add(shipping, amount)}
          :subtotal -> {subtotal, tax, discounts, shipping}
          :description_only -> {subtotal, tax, discounts, shipping}
          _ -> {D.add(subtotal, amount), tax, discounts, shipping}
        end
      end)

    total =
      total_amount ||
        subtotal
        |> D.sub(discounts)
        |> D.add(shipping)
        |> D.add(tax)

    %{subtotal: subtotal, tax: tax, discounts: discounts, total: total}
  end

  defp derive_products(line_items) do
    line_items
    |> Enum.filter(& &1.sku)
    |> Enum.uniq_by(& &1.sku)
    |> Enum.map(fn item ->
      %{
        sku: item.sku,
        description: item.product[:description],
        capability: item.product[:capability]
      }
    end)
  end

  defp build_transactions(payload) do
    amount = payload.total_amount || D.new(0)

    [
      %Transaction{
        type: "invoice",
        status: payload.status || "received",
        amount: amount,
        currency: payload.currency,
        occurred_at: payload.issued_at,
        metadata: %{}
      }
    ]
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.Surface.ItemProjectionData do
  @moduledoc """
  Builds projection input maps from persisted item/product resources.
  """

  alias Backfill.Contracts.ItemTypeNormalizer
  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Contracts.Surface.ItemProjectionMetadata

  @list_attributes ~w(
    source_id source_system name sku item_type type unit_price
    preferred_vendor_id class_id subsidiary_id locations active
  )a

  @doc "Item attributes for list rows."
  def list_attributes, do: @list_attributes

  def from_document(document) do
    %{
      "connection_id" => Map.get(document, :connection_id),
      "product_id" => Map.get(document, :source_id) || Map.get(document, :product_id),
      "name" => Map.get(document, :name),
      "description" => Map.get(document, :description),
      "sku" => Map.get(document, :sku),
      "active" => Map.get(document, :active),
      "type" => ItemTypeNormalizer.projection_string(current_type(document)),
      "unit_label" => Map.get(document, :unit_label),
      "is_sold" => Map.get(document, :is_sold),
      "is_purchased" => Map.get(document, :is_purchased),
      "track_inventory" => Map.get(document, :track_inventory),
      "unit_price" => Map.get(document, :unit_price),
      "purchase_cost" => Map.get(document, :purchase_cost),
      "quantity_on_hand" => Map.get(document, :quantity_on_hand),
      "reorder_point" => Map.get(document, :reorder_point),
      "revenue_account_id" => Map.get(document, :revenue_account_id),
      "expense_account_id" => Map.get(document, :expense_account_id),
      "asset_account_id" => Map.get(document, :asset_account_id),
      "cogs_account_id" => Map.get(document, :cogs_account_id),
      "preferred_vendor_id" => Map.get(document, :preferred_vendor_id),
      "class_id" => Map.get(document, :class_id),
      "subsidiary_id" => Map.get(document, :subsidiary_id),
      "locations" => Map.get(document, :locations) || [],
      "source_system" => Map.get(document, :source_system),
      "metadata" => Map.get(document, :metadata) || %{}
    }
  end

  def list_row(document) do
    document
    |> ProjectionSupport.require_attributes!(@list_attributes)
    |> from_document()
    |> ItemProjectionMetadata.serialize_row()
  end

  defp current_type(document) do
    case Map.get(document, :item_type) do
      type when is_atom(type) and not is_nil(type) -> type
      type when is_binary(type) -> type
      _ -> Map.get(document, :type)
    end
  end
end

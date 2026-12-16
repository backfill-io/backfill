# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Items.Params do
  @moduledoc false

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias Backfill.Contracts.ItemTypeNormalizer
  alias BackfillWeb.Api.ControllerHelpers, as: H

  def normalize_update_params(params) do
    %{}
    |> maybe_put(:name, params["name"])
    |> maybe_put(:description, params["description"])
    |> maybe_put(:sku, params["sku"])
    |> maybe_put(:active, params["active"])
    |> maybe_put(:is_sold, params["is_sold"])
    |> maybe_put(:is_purchased, params["is_purchased"])
    |> maybe_put(:track_inventory, params["track_inventory"])
    |> maybe_put(:unit_price, params["unit_price"])
    |> maybe_put(:purchase_cost, params["purchase_cost"])
    |> maybe_put(:unit_label, params["unit_label"])
    |> maybe_put(:quantity_on_hand, params["quantity_on_hand"])
    |> maybe_put(:reorder_point, params["reorder_point"])
    |> maybe_put(:revenue_account_id, params["revenue_account_id"])
    |> maybe_put(:expense_account_id, params["expense_account_id"])
    |> maybe_put(:asset_account_id, params["asset_account_id"])
    |> maybe_put(:cogs_account_id, params["cogs_account_id"])
    |> maybe_put(:preferred_vendor_id, params["preferred_vendor_id"])
    |> maybe_put(:class_id, params["class_id"])
    |> maybe_put(:subsidiary_id, params["subsidiary_id"])
    |> H.put_list_param(:locations, params["locations"])
    |> maybe_put(:metadata, params["metadata"])
    |> normalize_item_type(params["type"])
  end

  defp normalize_item_type(attrs, nil), do: {:ok, attrs}
  defp normalize_item_type(attrs, ""), do: {:ok, attrs}

  defp normalize_item_type(attrs, type) do
    case ItemTypeNormalizer.resource_atom(type) do
      nil ->
        {:error, {:invalid_payload, %{"type" => "must be good or service"}}}

      item_type ->
        {:ok,
         attrs
         |> Map.put(:item_type, item_type)
         |> Map.put(:type, Atom.to_string(item_type))}
    end
  end
end

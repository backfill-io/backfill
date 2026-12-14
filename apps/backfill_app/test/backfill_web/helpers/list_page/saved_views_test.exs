# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ListPage.SavedViewsTest do
  use ExUnit.Case, async: true

  alias Backfill.Finance.OrderFilters
  alias BackfillWeb.Helpers.ListPage.{Pagination, SavedViews, UrlState}
  alias BackfillWeb.ListConfigs.{PurchaseOrderListConfig, QuoteListConfig, SalesOrderListConfig}

  test "every public and legacy order filter decodes to the same list and dataset values" do
    for {scope, list} <- [
          quotes: QuoteListConfig,
          purchase_orders: PurchaseOrderListConfig,
          sales_orders: SalesOrderListConfig
        ] do
      spec = OrderFilters.spec(scope)
      config = SavedViews.config(spec, "/")
      params = Map.new(config.filter_keys, fn {key, _} -> {key, "value-#{key}"} end)
      legacy = Map.new(config.url_keys, fn {key, url} -> {key, Map.fetch!(params, url)} end)

      socket =
        UrlState.parse_list_params(
          %Phoenix.LiveView.Socket{},
          params,
          list,
          spec.fields,
          spec.ids
        )

      ids = Pagination.id_values(socket.assigns, spec.ids)
      filters = Map.merge(socket.assigns.filters, ids)
      assert OrderFilters.from_saved(scope, params) == filters
      assert OrderFilters.from_saved(scope, legacy) == filters
    end
  end
end

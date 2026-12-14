# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.TableFiltersTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.CoreComponents

  describe "table_filters/1" do
    test "a restored search is visible once and can be cleared" do
      for config <- [[], [%{type: :search, key: :search}]] do
        html =
          render_component(&TableFilters.table_filters/1,
            filters: %{search: "north"},
            filter_config: config
          )

        assert html =~ ~s(phx-click="clear_filters")

        assert ["north"] ==
                 html
                 |> LazyHTML.from_fragment()
                 |> LazyHTML.query("input[name=search]")
                 |> LazyHTML.attribute("value")
      end
    end

    test "collapses filters below tablet widths" do
      html =
        render_component(&TableFilters.table_filters/1,
          id: "invoice-filters",
          filters: %{status: ""},
          filter_config: [
            %{
              type: :select,
              key: :status,
              label: "Status",
              options: [{"All", ""}, {"Open", "open"}]
            }
          ]
        )

      assert html =~ ~s(id="invoice-filters-body")
      assert html =~ "md:hidden"
      assert html =~ "hidden md:block"
    end
  end

  describe "styled_select/1" do
    test "preserves current values that are missing from configured options" do
      html =
        render_component(&CoreComponents.styled_select/1,
          name: "invoice[currency]",
          value: "CAD",
          options: [{"USD", "USD"}, {"EUR", "EUR"}, {"GBP", "GBP"}]
        )

      assert html =~ ~r/<option[^>]*value="CAD"[^>]*selected/
      assert html =~ ">CAD</option>"
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ItemListTypeTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.Item

  setup [:register_and_log_in_user]

  test "shows Product and Service in the Type cells of the matching item rows", %{
    conn: conn,
    tenant: tenant
  } do
    revenue =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "item-revenue",
          name: "Item Revenue",
          type: "income",
          active: true
        },
        tenant: tenant.id
      )

    for {sku, name, type} <- [{"CABLE", "Cable", :good}, {"SETUP", "Setup", :service}] do
      Item
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "item-#{sku}",
        name: name,
        sku: sku,
        item_type: type,
        is_sold: true,
        revenue_account_id: revenue.id
      })
      |> Ash.create!(tenant: tenant.id)
    end

    {:ok, _view, html} = live(conn, ~p"/items")
    table = html |> LazyHTML.from_fragment() |> LazyHTML.query("#items-table")
    headers = texts(table, "thead th")
    sku_index = Enum.find_index(headers, &(&1 == "SKU"))
    type_index = Enum.find_index(headers, &(&1 == "Type"))

    labels =
      for row <- LazyHTML.query(table, "tbody tr[phx-value-id]"),
          cells = texts(row, "td"),
          sku = Enum.at(cells, sku_index),
          sku in ["CABLE", "SETUP"] do
        {sku, Enum.at(cells, type_index)}
      end

    assert Enum.sort(labels) == [{"CABLE", "Product"}, {"SETUP", "Service"}]
  end

  defp texts(node, selector) do
    Enum.map(LazyHTML.query(node, selector), &String.trim(LazyHTML.text(&1)))
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ItemLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.Item

  setup [:register_and_log_in_user]

  defp create_service_item(%{tenant: tenant}) do
    # Create income account for service
    {:ok, income_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          name: "Service Revenue",
          type: "income",
          source_system: "manual",
          source_id: "income_#{Ecto.UUID.generate()}",
          active: true
        },
        tenant: tenant.id
      )

    {:ok, item} =
      Item
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "item-service-#{System.unique_integer([:positive])}",
        name: "Consulting Services",
        item_type: :service,
        is_sold: true,
        is_purchased: false,
        revenue_account_id: income_account.id
      })
      |> Ash.create(tenant: tenant.id)

    {:ok, service_item: item, income_account: income_account}
  end

  defp create_product_item(%{tenant: tenant}) do
    # Create accounts for product
    {:ok, income_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          name: "Product Revenue",
          type: "income",
          source_system: "manual",
          source_id: "income_prod_#{Ecto.UUID.generate()}",
          active: true
        },
        tenant: tenant.id
      )

    {:ok, expense_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          name: "Product Expense",
          type: "expense",
          source_system: "manual",
          source_id: "expense_prod_#{Ecto.UUID.generate()}",
          active: true
        },
        tenant: tenant.id
      )

    {:ok, item} =
      Item
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "item-product-#{System.unique_integer([:positive])}",
        name: "Widget",
        item_type: :good,
        is_sold: true,
        is_purchased: true,
        track_inventory: false,
        revenue_account_id: income_account.id,
        expense_account_id: expense_account.id
      })
      |> Ash.create(tenant: tenant.id)

    {:ok, product_item: item}
  end

  describe "item routes" do
    setup [:create_service_item]

    test "selection, editing and creation keep the filtered list", %{
      conn: conn,
      service_item: item
    } do
      {:ok, view, _} = live(conn, ~p"/items?type=service")
      filters = [sort: "name:asc", type: "service"]

      view |> element("#items-table-row-#{item.id}") |> render_click()
      assert_patch(view, ~p"/items/#{item.id}?#{filters}")
      assert has_element?(view, "#item-detail-pane", item.name)

      view |> element("#item-detail-pane button[phx-click=edit_item]") |> render_click()
      assert_patch(view, ~p"/items/#{item.id}/edit?#{filters}")
      assert has_element?(view, "#item-form")

      render_click(view, "cancel_form")
      assert_patch(view, ~p"/items/#{item.id}?#{filters}")
      refute has_element?(view, "#item-form")

      render_click(view, "close_detail")
      assert_patch(view, ~p"/items?#{filters}")
      refute has_element?(view, "#item-detail-pane")

      render_click(view, "show_new_form")
      assert_patch(view, ~p"/items/new?#{filters}")
      assert has_element?(view, "#item-form")

      render_click(view, "cancel_form")
      assert_patch(view, ~p"/items?#{filters}")
      refute has_element?(view, "#item-detail-pane")
    end
  end

  describe "item type display" do
    setup [:create_service_item, :create_product_item]

    test "displays 'Service' for service items in list view", %{conn: conn, service_item: item} do
      {:ok, _view, html} = live(conn, ~p"/items")

      assert html =~ item.name
      assert html =~ "Service"
    end

    test "displays 'Product' for good items in list view", %{conn: conn, product_item: item} do
      {:ok, _view, html} = live(conn, ~p"/items")

      assert html =~ item.name
      assert html =~ "Product"
    end

    test "displays 'Service' for service items in detail view", %{conn: conn, service_item: item} do
      {:ok, _view, html} = live(conn, ~p"/items/#{item.id}")

      assert html =~ item.name
      assert html =~ "Item Type"
      assert html =~ "Service"
      # Should NOT show "unknown"
      refute html =~ ">unknown<"
    end

    test "displays 'Product' for good items in detail view", %{conn: conn, product_item: item} do
      {:ok, _view, html} = live(conn, ~p"/items/#{item.id}")

      assert html =~ item.name
      assert html =~ "Item Type"
      assert html =~ "Product"
      # Should NOT show "unknown"
      refute html =~ ">unknown<"
    end

    test "detail view shows configuration flags", %{conn: conn, service_item: item} do
      {:ok, _view, html} = live(conn, ~p"/items/#{item.id}")

      assert html =~ "Usage"
      assert html =~ "Sold to Customers"
      assert html =~ "Purchased from Vendors"
      assert html =~ "Track Inventory"
    end
  end

  describe "type filter" do
    setup [:create_service_item, :create_product_item]

    test "filters by service type", %{conn: conn, service_item: service, product_item: product} do
      {:ok, view, _html} = live(conn, ~p"/items")

      # Apply service filter
      html =
        view
        |> element("form")
        |> render_change(%{type: "service"})

      assert html =~ service.name
      refute html =~ product.name
    end

    test "filters by product type", %{conn: conn, service_item: service, product_item: product} do
      {:ok, view, _html} = live(conn, ~p"/items")

      # Apply product filter
      html =
        view
        |> element("form")
        |> render_change(%{type: "good"})

      assert html =~ product.name
      refute html =~ service.name
    end
  end
end

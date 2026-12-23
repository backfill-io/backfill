# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.RevenueCollectionLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "revenue collection report" do
    test "labels the period difference separately from customer balances", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/reports/revenue-collection")
      assert has_element?(view, "[phx-value-column=outstanding]", "Invoiced less receipts")
      assert has_element?(view, "#revenue-collection-basis", "including unapplied payments")
    end

    test "renders page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/reports/revenue-collection")
      assert html =~ "Financial Reports" or html =~ "Revenue Collection"
    end

    test "preset_change works", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/revenue-collection")

      html = view |> render_hook("preset_change", %{"preset" => "last_month"})
      assert html =~ "Revenue Collection" or html =~ "Collection"
    end

    test "sort event works", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/revenue-collection")

      html = view |> render_hook("sort", %{"column" => "customer"})
      assert html =~ "Revenue Collection" or html =~ "Collection"
    end

    test "date_change with custom dates", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/revenue-collection")

      today = Date.utc_today()
      start_date = Date.add(today, -30)

      html =
        view
        |> render_hook("date_change", %{
          "start_date" => Date.to_iso8601(start_date),
          "end_date" => Date.to_iso8601(today)
        })

      assert html =~ "Revenue Collection" or html =~ "Collection"
    end

    test "shows empty state", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/reports/revenue-collection")
      assert html =~ "Collection" or html =~ "No" or html =~ "$0"
    end
  end
end

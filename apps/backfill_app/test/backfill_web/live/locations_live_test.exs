# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LocationsLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest
  import Backfill.FinanceFixtures

  alias Backfill.Domains.Ledger

  require Ash.Query

  setup [:register_and_log_in_user]

  defp create_manual_locations(%{tenant: tenant}) do
    {:ok, engineering} =
      create_manual_location(
        %{name: "Engineering", active: true},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, sales} =
      create_manual_location(
        %{name: "Sales", active: true},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, inactive_loc} =
      create_manual_location(
        %{name: "Legacy Ops", active: false},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, engineering: engineering, sales: sales, inactive_loc: inactive_loc}
  end

  defp create_hierarchical_locations(%{tenant: tenant}) do
    {:ok, parent} =
      create_manual_location(
        %{name: "Engineering", active: true},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, child} =
      create_manual_location(
        %{
          name: "Frontend",
          parent_id: parent.id,
          fully_qualified_name: "Engineering:Frontend",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, parent_loc: parent, child_loc: child}
  end

  test "list, parent choices, detail and action lookups respect the caller", %{tenant: tenant} do
    {:ok, record} =
      create_manual_location(%{name: "Sensitive location"}, tenant: tenant.id, authorize?: false)

    for actor <- [
          Backfill.Actor.for_api_client(tenant, scopes: ["finance:write"]),
          Backfill.Actor.for_api_client(%{id: Ash.UUID.generate()}, scopes: ["finance:read"]),
          nil
        ] do
      view = BackfillWeb.LocationsLive

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          live_action: :edit,
          selected_tenant: tenant,
          actor: actor,
          flash: %{}
        }
      }

      {:ok, socket} = view.mount(%{}, %{}, socket)

      {:noreply, socket} =
        view.handle_params(
          %{"search" => "Sensitive", "id" => record.id},
          "",
          socket
        )

      assert socket.assigns.locations == []
      assert socket.assigns.all_locations == []
      assert socket.assigns.source_options == []
      assert is_nil(socket.assigns.editing_location)
      {:noreply, socket} = view.handle_event("request_delete", %{"id" => record.id}, socket)
      assert is_nil(socket.assigns.confirm_delete_location)
      assert {:noreply, _} = view.handle_event("confirm_delete", %{}, socket)

      assert {:noreply, _} =
               view.handle_event(
                 "update_location",
                 %{"location" => %{"name" => "changed"}},
                 socket
               )

      assert {:noreply, _} = view.handle_event("toggle_active", %{"id" => record.id}, socket)
    end

    assert Ledger.get_canonical_location!(record.id, tenant: tenant.id).active
  end

  describe "mount and render" do
    test "renders locations page with empty state", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dimensions/locations")

      assert html =~ "Locations"
      assert html =~ "New Location"
      assert html =~ "No locations found"
    end

    test "shows locations when present", ctx do
      {:ok, _} = create_manual_locations(ctx)

      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations")

      assert html =~ "Engineering"
      assert html =~ "Sales"
    end

    test "displays filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dimensions/locations")

      assert html =~ "Search"
      assert html =~ "All Sources"
      assert html =~ "Status"
    end

    test "shows active/inactive status badges", ctx do
      {:ok, _} = create_manual_locations(ctx)

      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations")

      assert html =~ "Active"
      assert html =~ "Inactive"
    end

    test "shows source system badge", ctx do
      {:ok, _} = create_manual_locations(ctx)

      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations")

      assert html =~ "manual"
    end
  end

  describe "hierarchical display" do
    setup :create_hierarchical_locations

    test "shows parent and child locations", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations")

      assert html =~ "Engineering"
      assert html =~ "Frontend"
    end
  end

  describe "filtering" do
    setup :create_manual_locations

    test "filters by search term", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations?search=Engineering")

      assert html =~ "Engineering"
      # Sales should be filtered out
      refute html =~ ">Sales<"
    end

    test "filters by active status", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations?status=active")

      assert html =~ "Engineering"
      assert html =~ "Sales"
      refute html =~ "Legacy Ops"
    end

    test "filters by inactive status", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations?status=inactive")

      assert html =~ "Legacy Ops"
      refute html =~ "Engineering"
    end

    test "clears filters", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/dimensions/locations?search=Engineering&status=active")

      view
      |> element("button", "Clear")
      |> render_click()

      assert has_element?(view, "button", "Clear")
    end

    test "shows empty state when no locations match filter", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/locations?search=nonexistent999")

      assert html =~ "No locations found"
    end
  end

  describe "new location form" do
    test "opens new location form via URL", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dimensions/locations/new")

      assert html =~ "New Location"
      assert html =~ "Create Location"
      assert html =~ "Name"
      assert html =~ "Parent Location"
    end

    test "creates a location via form", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/dimensions/locations/new")

      view
      |> render_hook("create_location", %{
        "location" => %{
          "name" => "Marketing",
          "parent_id" => ""
        }
      })

      locations =
        Backfill.Resources.Finance.Location
        |> Ash.Query.for_read(:read, %{}, tenant: tenant.id, authorize?: false)
        |> Ash.read!()

      assert Enum.any?(locations, &(&1.name == "Marketing"))
    end

    test "creates a child location with parent", ctx do
      {:ok, data} = create_manual_locations(ctx)
      parent = data[:engineering]

      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations/new")

      view
      |> render_hook("create_location", %{
        "location" => %{
          "name" => "Backend",
          "parent_id" => parent.id
        }
      })

      locations =
        Backfill.Resources.Finance.Location
        |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id, authorize?: false)
        |> Ash.read!()

      child = Enum.find(locations, &(&1.name == "Backend"))
      assert child
      assert child.parent_id == parent.id
    end
  end

  describe "edit location" do
    setup :create_manual_locations

    test "opening and closing the editor preserves the list filter", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/dimensions/locations?status=active")

      assert has_element?(view, "a[href='/dimensions/locations/new?status=active']")

      view
      |> element("#location-row-#{ctx.engineering.id}")
      |> render_click()

      assert_patch(view, ~p"/dimensions/locations/#{ctx.engineering.id}/edit?status=active")

      assert has_element?(
               view,
               "#location-detail-pane a[href='/dimensions/locations?status=active']",
               "Cancel"
             )

      view |> element("#location-detail-pane button[title=Close]") |> render_click()
      assert_patch(view, ~p"/dimensions/locations?status=active")
      refute has_element?(view, "#location-detail-pane")
    end

    test "opens edit form for location", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations")

      view
      |> element("#location-row-#{ctx.engineering.id}")
      |> render_click()

      assert_patch(view, ~p"/dimensions/locations/#{ctx.engineering.id}/edit")
      html = render(view)
      assert html =~ "Edit Location"
      assert html =~ "Save Changes"
      assert html =~ "Engineering"
      assert has_element?(view, "#toggle-location-#{ctx.engineering.id}")
      assert has_element?(view, "#delete-location-#{ctx.engineering.id}")
    end

    test "opens edit form via URL", ctx do
      {:ok, _view, html} =
        live(ctx.conn, ~p"/dimensions/locations/#{ctx.engineering.id}/edit")

      assert html =~ "Edit Location"
      assert html =~ "Engineering"
    end

    test "updates location name", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/dimensions/locations/#{ctx.engineering.id}/edit?status=active")

      view
      |> render_hook("update_location", %{
        "location" => %{
          "name" => "Engineering Updated",
          "parent_id" => ""
        }
      })

      assert_patch(view, ~p"/dimensions/locations?status=active")
      engineering_id = ctx.engineering.id

      updated =
        Backfill.Resources.Finance.Location
        |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id, authorize?: false)
        |> Ash.Query.filter(id == ^engineering_id)
        |> Ash.read_one!()

      assert updated.name == "Engineering Updated"
    end
  end

  describe "toggle active" do
    setup :create_manual_locations

    test "deactivates an active location", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations")

      html =
        view
        |> render_hook("toggle_active", %{"id" => ctx.engineering.id})

      assert html =~ "deactivated"
    end

    test "activates an inactive location", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations")

      html =
        view
        |> render_hook("toggle_active", %{"id" => ctx.inactive_loc.id})

      assert html =~ "activated"
    end
  end

  describe "delete location" do
    setup :create_manual_locations

    test "shows delete confirmation dialog", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations")

      html =
        view
        |> render_hook("request_delete", %{"id" => ctx.engineering.id})

      assert html =~ "Delete Location?"
      assert html =~ "Engineering"
      assert html =~ "cannot be undone"
    end

    test "deletes location after confirmation", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations")

      view |> render_hook("request_delete", %{"id" => ctx.engineering.id})
      html = view |> render_hook("confirm_delete", %{})

      assert html =~ "deleted"

      locations =
        Backfill.Resources.Finance.Location
        |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id, authorize?: false)
        |> Ash.read!()

      refute Enum.any?(locations, &(&1.id == ctx.engineering.id))
    end

    test "cancels delete", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations")

      view |> render_hook("request_delete", %{"id" => ctx.engineering.id})
      html = view |> render_hook("cancel_delete", %{})

      refute html =~ "Delete Location?"
    end
  end

  describe "sorting" do
    setup :create_manual_locations

    test "sorts by name", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/locations")

      html =
        view
        |> element(~s(th[phx-value-field="name"]))
        |> render_click()

      assert html =~ "Engineering"
      assert html =~ "Sales"
    end
  end
end

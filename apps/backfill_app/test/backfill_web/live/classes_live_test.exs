# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ClassesLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest
  import Backfill.FinanceFixtures

  alias Backfill.Domains.Ledger

  require Ash.Query

  setup [:register_and_log_in_user]

  defp create_manual_classes(%{tenant: tenant}) do
    {:ok, retail} =
      create_manual_class(
        %{name: "Retail", active: true},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, consulting} =
      create_manual_class(
        %{name: "Consulting", active: true},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, inactive_class} =
      create_manual_class(
        %{name: "Discontinued", active: false},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, retail: retail, consulting: consulting, inactive_class: inactive_class}
  end

  defp create_hierarchical_classes(%{tenant: tenant}) do
    {:ok, parent} =
      create_manual_class(
        %{name: "Sales", active: true},
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, child} =
      create_manual_class(
        %{
          name: "Online",
          parent_id: parent.id,
          fully_qualified_name: "Sales:Online",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    {:ok, parent_class: parent, child_class: child}
  end

  test "list, parent choices, detail and action lookups respect the caller", %{tenant: tenant} do
    {:ok, record} =
      create_manual_class(%{name: "Sensitive class"}, tenant: tenant.id, authorize?: false)

    for actor <- [
          Backfill.Actor.for_api_client(tenant, scopes: ["finance:write"]),
          Backfill.Actor.for_api_client(%{id: Ash.UUID.generate()}, scopes: ["finance:read"]),
          nil
        ] do
      view = BackfillWeb.ClassesLive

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

      assert socket.assigns.classes == []
      assert socket.assigns.all_classes == []
      assert socket.assigns.source_options == []
      assert is_nil(socket.assigns.editing_class)
      {:noreply, socket} = view.handle_event("request_delete", %{"id" => record.id}, socket)
      assert is_nil(socket.assigns.confirm_delete_class)
      assert {:noreply, _} = view.handle_event("confirm_delete", %{}, socket)

      assert {:noreply, _} =
               view.handle_event("update_class", %{"class" => %{"name" => "changed"}}, socket)

      assert {:noreply, _} = view.handle_event("toggle_active", %{"id" => record.id}, socket)
    end

    assert Ledger.get_canonical_class!(record.id, tenant: tenant.id).active
  end

  describe "mount and render" do
    test "renders classes page with empty state", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dimensions")

      assert html =~ "Classes"
      assert html =~ "New Class"
      assert html =~ "No classes found"
    end

    test "shows classes when present", ctx do
      {:ok, _} = create_manual_classes(ctx)

      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions")

      assert html =~ "Retail"
      assert html =~ "Consulting"
    end

    test "displays filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dimensions")

      assert html =~ "Search"
      assert html =~ "All Sources"
      assert html =~ "Status"
    end

    test "shows active/inactive status badges", ctx do
      {:ok, _} = create_manual_classes(ctx)

      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions")

      assert html =~ "Active"
      assert html =~ "Inactive"
    end

    test "shows source system badge", ctx do
      {:ok, _} = create_manual_classes(ctx)

      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions")

      assert html =~ "manual"
    end
  end

  describe "hierarchical display" do
    setup :create_hierarchical_classes

    test "shows parent and child classes", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions")

      assert html =~ "Sales"
      assert html =~ "Online"
    end
  end

  describe "filtering" do
    setup :create_manual_classes

    test "filters by search term", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions?search=Retail")

      assert html =~ "Retail"
      refute html =~ "Consulting"
    end

    test "filters by active status", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions?status=active")

      assert html =~ "Retail"
      assert html =~ "Consulting"
      refute html =~ "Discontinued"
    end

    test "filters by inactive status", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions?status=inactive")

      assert html =~ "Discontinued"
      refute html =~ "Retail"
    end

    test "clears filters", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions?search=Retail&status=active")

      view
      |> element("button", "Clear")
      |> render_click()

      assert has_element?(view, "button", "Clear")
    end

    test "shows empty state when no classes match filter", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions?search=nonexistent999")

      assert html =~ "No classes found"
    end
  end

  describe "new class form" do
    test "opens new class form via URL", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dimensions/new")

      assert html =~ "New Class"
      assert html =~ "Create Class"
      assert html =~ "Name"
      assert html =~ "Parent Class"
    end

    test "creates a class via form", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/dimensions/new")

      view
      |> render_hook("create_class", %{
        "class" => %{
          "name" => "Wholesale",
          "parent_id" => ""
        }
      })

      # Verify class was created
      classes =
        Backfill.Resources.Finance.Class
        |> Ash.Query.for_read(:read, %{}, tenant: tenant.id, authorize?: false)
        |> Ash.read!()

      assert Enum.any?(classes, &(&1.name == "Wholesale"))
    end

    test "creates a child class with parent", ctx do
      {:ok, data} = create_manual_classes(ctx)
      parent = data[:retail]

      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/new")

      view
      |> render_hook("create_class", %{
        "class" => %{
          "name" => "Online Store",
          "parent_id" => parent.id
        }
      })

      classes =
        Backfill.Resources.Finance.Class
        |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id, authorize?: false)
        |> Ash.read!()

      child = Enum.find(classes, &(&1.name == "Online Store"))
      assert child
      assert child.parent_id == parent.id
    end
  end

  describe "edit class" do
    setup :create_manual_classes

    test "opening and closing the editor preserves the list filter", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/dimensions?status=active")

      assert has_element?(view, "a[href='/dimensions/new?status=active']")

      view |> element("#class-row-#{ctx.retail.id}") |> render_click()
      assert_patch(view, ~p"/dimensions/#{ctx.retail.id}/edit?status=active")

      assert has_element?(
               view,
               "#class-detail-pane a[href='/dimensions?status=active']",
               "Cancel"
             )

      view |> element("#class-detail-pane button[title=Close]") |> render_click()
      assert_patch(view, ~p"/dimensions?status=active")
      refute has_element?(view, "#class-detail-pane")
    end

    test "opens edit form for class", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions")

      view
      |> element("#class-row-#{ctx.retail.id}")
      |> render_click()

      assert_patch(view, ~p"/dimensions/#{ctx.retail.id}/edit")
      html = render(view)
      assert html =~ "Edit Class"
      assert html =~ "Save Changes"
      assert html =~ "Retail"
      assert has_element?(view, "#toggle-class-#{ctx.retail.id}")
      assert has_element?(view, "#delete-class-#{ctx.retail.id}")
    end

    test "opens edit form via URL", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/dimensions/#{ctx.retail.id}/edit")

      assert html =~ "Edit Class"
      assert html =~ "Retail"
    end

    test "updates class name", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions/#{ctx.retail.id}/edit?status=active")

      view
      |> render_hook("update_class", %{
        "class" => %{
          "name" => "Retail Updated",
          "parent_id" => ""
        }
      })

      assert_patch(view, ~p"/dimensions?status=active")
      retail_id = ctx.retail.id

      updated =
        Backfill.Resources.Finance.Class
        |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id, authorize?: false)
        |> Ash.Query.filter(id == ^retail_id)
        |> Ash.read_one!()

      assert updated.name == "Retail Updated"
    end
  end

  describe "toggle active" do
    setup :create_manual_classes

    test "deactivates an active class", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions")

      html =
        view
        |> render_hook("toggle_active", %{"id" => ctx.retail.id})

      assert html =~ "deactivated"
    end

    test "activates an inactive class", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions")

      html =
        view
        |> render_hook("toggle_active", %{"id" => ctx.inactive_class.id})

      assert html =~ "activated"
    end
  end

  describe "delete class" do
    setup :create_manual_classes

    test "shows delete confirmation dialog", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions")

      html =
        view
        |> render_hook("request_delete", %{"id" => ctx.retail.id})

      assert html =~ "Delete Class?"
      assert html =~ "Retail"
      assert html =~ "cannot be undone"
    end

    test "deletes class after confirmation", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions")

      view |> render_hook("request_delete", %{"id" => ctx.retail.id})
      html = view |> render_hook("confirm_delete", %{})

      assert html =~ "deleted"

      classes =
        Backfill.Resources.Finance.Class
        |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id, authorize?: false)
        |> Ash.read!()

      refute Enum.any?(classes, &(&1.id == ctx.retail.id))
    end

    test "cancels delete", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions")

      view |> render_hook("request_delete", %{"id" => ctx.retail.id})
      html = view |> render_hook("cancel_delete", %{})

      refute html =~ "Delete Class?"
    end
  end

  describe "sorting" do
    setup :create_manual_classes

    test "sorts by name", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/dimensions")

      html =
        view
        |> element(~s(th[phx-value-field="name"]))
        |> render_click()

      # Should still show all classes (just re-sorted)
      assert html =~ "Consulting"
      assert html =~ "Retail"
    end
  end
end

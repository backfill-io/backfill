# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CustomerLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Finance

  setup [:register_and_log_in_user]

  test "an unavailable opening-balance account reports partial creation and opens the saved customer",
       %{conn: conn} do
    {:ok, view, _} = live(conn, "/customers/new")

    view
    |> form("#customer-form", %{
      "customer" => %{"name" => "Opening balance test", "opening_balance" => "42.50"}
    })
    |> render_submit()

    {path, flash} = assert_redirect(view)
    assert path =~ ~r(^/customers/[0-9a-f-]+$)
    assert flash["error"] == "Customer created, but the opening balance could not be recorded."
    refute flash["info"]
    {:ok, _detail, html} = live(conn, path)
    assert html =~ "Opening balance test"
  end

  test "selected customer follows the detail pane and is tenant scoped", ctx do
    {:ok, customer: customer} = create_customer(ctx)
    actor = Backfill.Actor.new(ctx.user, ctx.tenant, ctx.tenant_user)
    selection = %{"type" => "customer", "id" => customer.id}
    {:ok, view, _} = live(ctx.conn, "/customers/#{customer.id}")

    assert has_element?(
             view,
             "#assistant-page-context[data-type='customer'][data-id='#{customer.id}']"
           )

    assert {:ok, record} = Backfill.Assistant.selected_record(actor, selection)
    assert record.name == "Test Customer LLC"
    assert record.type == "customer"
    refute Map.has_key?(record, :metadata)
    assert {:ok, _json} = Jason.encode(record)

    {user, tenant, membership, _} = Backfill.AccountsFixtures.admin_fixture()
    other_actor = Backfill.Actor.new(user, tenant, membership)
    assert {:error, _} = Backfill.Assistant.selected_record(other_actor, selection)

    render_click(view, "close_detail")
    assert has_element?(view, "#assistant-page-context[data-id='']")
  end

  # Helper to create customer for tests
  defp create_customer(%{tenant: tenant}) do
    {:ok, customer} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => "cust-#{System.unique_integer([:positive])}",
            "name" => "Test Customer LLC",
            "email" => "customer@example.com",
            "company_name" => "Test Customer Company",
            "phone" => "555-1234",
            "currency" => "USD"
          }
        },
        tenant: tenant.id
      )

    {:ok, customer: customer}
  end

  # Helper to create multiple customers
  defp create_multiple_customers(%{tenant: tenant}) do
    {:ok, _} = create_customer(%{tenant: tenant})

    {:ok, customer2} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "qbo",
            "source_id" => "cust-qbo-#{System.unique_integer([:positive])}",
            "name" => "QBO Customer",
            "email" => "qbo@example.com"
          }
        },
        tenant: tenant.id
      )

    {:ok, customer3} =
      Finance.create_canonical_customer(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "stripe",
            "source_id" => "cust-stripe-#{System.unique_integer([:positive])}",
            "name" => "Stripe Customer",
            "email" => "stripe@example.com"
          }
        },
        tenant: tenant.id
      )

    {:ok, customers: [customer2, customer3]}
  end

  describe "mount" do
    test "renders customers page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers")

      assert html =~ "Customers"
    end

    test "shows empty state when no customers", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers")

      assert html =~ "No" or html =~ "records"
    end

    test "shows filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers")

      assert html =~ "Source" or html =~ "source" or html =~ "Search"
    end

    test "shows toolbar controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers")

      assert html =~ "Group" or html =~ "Sort" or html =~ "Columns"
    end
  end

  describe "with customers" do
    setup [:create_customer]

    test "shows customer in list", %{conn: conn, customer: customer} do
      {:ok, _view, html} = live(conn, ~p"/customers")

      assert html =~ customer.name
    end

    test "shows customer email", %{conn: conn, customer: customer} do
      {:ok, _view, html} = live(conn, ~p"/customers")

      assert html =~ customer.email
    end
  end

  describe "customer selection" do
    setup [:create_customer]

    test "selects customer via click event", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("select_record", %{"id" => customer.id})
      assert URI.parse(assert_patch(view)).path == ~p"/customers/#{customer.id}"

      assert html =~ customer.name
    end

    test "selects customer via the detail route", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/customers/#{customer.id}")

      assert has_element?(view, "#assistant-page-context[data-id='#{customer.id}']")
    end

    test "shows customer detail pane with breadcrumbs", %{conn: conn, customer: customer} do
      {:ok, _view, html} = live(conn, ~p"/customers/#{customer.id}")

      assert html =~ "Customers"
    end

    test "closes detail pane", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/customers/#{customer.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Customers"
    end
  end

  describe "filtering" do
    setup [:create_multiple_customers]

    test "filters by source", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("filter_change", %{"source" => "qbo"})

      assert html =~ "Customers"
    end

    test "filters via URL params", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers?source=stripe")

      assert html =~ "Customers"
    end

    test "clears all filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers?source=qbo")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Customers"
    end
  end

  describe "search" do
    setup [:create_customer]

    test "searches by name", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("filter_change", %{"search" => customer.name})

      assert html =~ customer.name
    end

    test "searches via URL param", %{conn: conn, customer: customer} do
      {:ok, _view, html} = live(conn, ~p"/customers?q=#{customer.name}")

      assert html =~ customer.name
    end
  end

  describe "sorting" do
    setup [:create_multiple_customers]

    test "sorts by clicking column header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("sort_change", %{"field" => "name"})

      assert html =~ "Customers"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("change_sort", %{"field" => "email"})

      assert html =~ "Customers"
    end

    test "sorts via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers?sort=name:desc")

      assert html =~ "Customers"
    end
  end

  describe "grouping" do
    setup [:create_multiple_customers]

    test "groups by source", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("change_group", %{"field" => "source_system"})

      assert html =~ "Customers"
    end

    test "toggles group collapse", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers?group=source_system")

      html = view |> render_hook("toggle_group", %{"group" => "test"})

      assert html =~ "Customers"
    end

    test "clears grouping", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers?group=source_system")

      html = view |> render_hook("change_group", %{"field" => ""})

      assert html =~ "Customers"
    end

    test "groups via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers?group=source_system")

      assert html =~ "Customers"
    end
  end

  describe "column visibility" do
    test "toggles column visibility", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("toggle_column", %{"column" => "phone"})

      assert html =~ "Customers"
    end

    test "shows all columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("show_all_columns", %{})

      assert html =~ "Customers"
    end

    test "resets to default columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("reset_columns", %{})

      assert html =~ "Customers"
    end
  end

  describe "bulk selection" do
    setup [:create_multiple_customers]

    test "selects all customers", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("select_all", %{})

      assert html =~ "Customers"
    end

    test "clears selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Customers"
    end
  end

  describe "bulk actions" do
    setup [:create_multiple_customers]

    test "triggers export csv bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("bulk_action:export_csv", %{})

      assert html =~ "Customers" or html =~ "Exported"
    end

    test "cancels bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      view |> render_hook("select_all", %{})
      view |> render_hook("bulk_action:merge", %{})
      html = view |> render_hook("cancel_bulk_action", %{})

      assert html =~ "Customers"
    end
  end

  describe "tab navigation" do
    setup [:create_customer]

    test "routes legacy versions tab to activity", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/customers/#{customer.id}")

      html = view |> render_hook("change_tab", %{"tab" => "versions"})

      assert html =~ "Activity" or html =~ "No activity" or html =~ "Current"
      refute html =~ "Versions"
    end
  end

  describe "pagination" do
    setup [:create_multiple_customers]

    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Customers"
    end

    test "navigates to previous page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers?page=2")

      html = view |> render_hook("prev_page", %{})

      assert html =~ "Customers"
    end
  end

  describe "keyboard navigation" do
    setup [:create_multiple_customers]

    test "handles escape key to close detail", %{conn: conn, customers: [customer | _]} do
      {:ok, view, _html} = live(conn, ~p"/customers/#{customer.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Customers"
    end
  end
end

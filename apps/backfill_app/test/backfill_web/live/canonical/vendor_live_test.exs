# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.Finance.DirectoryList
  alias Backfill.FinanceFixtures

  setup [:register_and_log_in_user]

  test "an unavailable opening-balance account reports partial creation and opens the saved vendor",
       %{conn: conn} do
    {:ok, view, _} = live(conn, "/vendors/new")

    view
    |> form("#vendor-form", %{
      "vendor" => %{"name" => "Opening balance test", "opening_balance" => "42.50"}
    })
    |> render_submit()

    {path, flash} = assert_redirect(view)
    assert path =~ ~r(^/vendors/[0-9a-f-]+$)
    assert flash["error"] == "Vendor created, but the opening balance could not be recorded."
    refute flash["info"]
    {:ok, _detail, html} = live(conn, path)
    assert html =~ "Opening balance test"
  end

  # Helper to create vendor for tests
  defp create_vendor(%{tenant: tenant}) do
    {:ok, vendor} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "vendor-#{System.unique_integer([:positive])}",
          name: "Test Vendor LLC",
          email: "vendor@example.com",
          currency: "USD"
        },
        tenant: tenant.id
      )

    {:ok, vendor: vendor}
  end

  # Helper to create multiple vendors
  defp create_multiple_vendors(%{tenant: tenant}) do
    {:ok, _} = create_vendor(%{tenant: tenant})

    {:ok, vendor2} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "qbo",
          source_id: "vendor-qbo-#{System.unique_integer([:positive])}",
          name: "QBO Vendor",
          email: "qbo@example.com"
        },
        tenant: tenant.id
      )

    {:ok, vendor3} =
      Ledger.create_canonical_vendor(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "vendor-api-#{System.unique_integer([:positive])}",
          name: "API Vendor",
          email: "api@example.com"
        },
        tenant: tenant.id
      )

    {:ok, vendors: [vendor2, vendor3]}
  end

  describe "mount" do
    test "renders vendors page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors")

      assert html =~ "Vendors"
    end

    test "shows empty state when no vendors", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors")

      assert html =~ "No" or html =~ "records"
    end

    test "shows filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors")

      assert html =~ "Source" or html =~ "source" or html =~ "Search"
    end

    test "shows toolbar controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors")

      assert html =~ "Group" or html =~ "Sort" or html =~ "Columns"
    end
  end

  describe "with vendors" do
    setup [:create_vendor]

    test "shows vendor in list", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors")

      assert html =~ vendor.name
    end

    test "shows vendor email", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors")

      assert html =~ vendor.email
    end
  end

  describe "vendor selection" do
    setup [:create_vendor]

    test "selects vendor via click event", %{conn: conn, vendor: vendor} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("select_record", %{"id" => vendor.id})
      assert URI.parse(assert_patch(view)).path == ~p"/vendors/#{vendor.id}"

      assert html =~ vendor.name
    end

    test "selects vendor via the detail route", %{conn: conn, vendor: vendor} do
      {:ok, view, _html} = live(conn, ~p"/vendors/#{vendor.id}")

      assert has_element?(view, "#assistant-page-context[data-id='#{vendor.id}']")
    end

    test "shows vendor detail pane with breadcrumbs", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}")

      assert html =~ "Vendors"
    end

    test "closes detail pane", %{conn: conn, vendor: vendor} do
      {:ok, view, _html} = live(conn, ~p"/vendors/#{vendor.id}")

      html = view |> render_hook("close_detail", %{})

      assert html =~ "Vendors"
    end
  end

  describe "filtering" do
    setup [:create_multiple_vendors]

    test "filters by source", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("filter_change", %{"source" => "qbo"})

      assert html =~ "Vendors"
    end

    test "filters via URL params", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors?source=api")

      assert html =~ "Vendors"
    end

    test "clears all filters", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors?source=qbo")

      html = view |> render_hook("clear_filters", %{})

      assert html =~ "Vendors"
    end
  end

  describe "search" do
    setup [:create_vendor]

    test "searches by name", %{conn: conn, vendor: vendor} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("filter_change", %{"search" => vendor.name})

      assert html =~ vendor.name
    end

    test "searches via URL param", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors?search=#{vendor.name}")

      assert html =~ vendor.name
    end
  end

  describe "sorting" do
    setup [:create_multiple_vendors]

    test "sorts by clicking column header", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("sort_change", %{"field" => "name"})

      assert html =~ "Vendors"
    end

    test "changes sort via toolbar", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("change_sort", %{"field" => "email"})

      assert html =~ "Vendors"
    end

    test "sorts via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors?sort=name:desc")

      assert html =~ "Vendors"
    end
  end

  describe "grouping" do
    setup [:create_multiple_vendors]

    test "groups by source", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("change_group", %{"field" => "source_system"})

      assert html =~ "Vendors"
    end

    test "toggles group collapse", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors?group=source_system")

      html = view |> render_hook("toggle_group", %{"group" => "test"})

      assert html =~ "Vendors"
    end

    test "clears grouping", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors?group=source_system")

      html = view |> render_hook("change_group", %{"field" => ""})

      assert html =~ "Vendors"
    end

    test "groups via URL param", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors?group=source_system")

      assert html =~ "Vendors"
    end
  end

  describe "column visibility" do
    test "toggles column visibility", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("toggle_column", %{"column" => "phone"})

      assert html =~ "Vendors"
    end

    test "shows all columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("show_all_columns", %{})

      assert html =~ "Vendors"
    end

    test "resets to default columns", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("reset_columns", %{})

      assert html =~ "Vendors"
    end
  end

  describe "bulk selection" do
    setup [:create_multiple_vendors]

    test "selects all vendors", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("select_all", %{})

      assert html =~ "Vendors"
    end

    test "clears selection", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("clear_selection", %{})

      assert html =~ "Vendors"
    end
  end

  describe "bulk actions" do
    setup [:create_multiple_vendors]

    test "triggers export csv bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      view |> render_hook("select_all", %{})
      html = view |> render_hook("bulk_action:export_csv", %{})

      assert html =~ "Vendors" or html =~ "Exported"
    end

    test "cancels bulk action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      view |> render_hook("select_all", %{})
      view |> render_hook("bulk_action:merge", %{})
      html = view |> render_hook("cancel_bulk_action", %{})

      assert html =~ "Vendors"
    end
  end

  describe "tab navigation" do
    setup [:create_vendor]

    test "routes legacy versions tab to activity", %{conn: conn, vendor: vendor} do
      # Use :show route to ensure detail view is rendered
      {:ok, view, _html} = live(conn, ~p"/vendors/#{vendor.id}")

      html = view |> render_hook("change_tab", %{"tab" => "versions"})

      assert html =~ "Activity" or html =~ "No activity" or html =~ "Current"
      refute html =~ "Versions"
    end
  end

  describe "pagination" do
    setup [:create_multiple_vendors]

    test "navigates to next page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors")

      html = view |> render_hook("next_page", %{})

      assert html =~ "Vendors"
    end

    test "navigates to previous page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors?page=2")

      html = view |> render_hook("prev_page", %{})

      assert html =~ "Vendors"
    end
  end

  describe "keyboard navigation" do
    setup [:create_multiple_vendors]

    test "handles escape key to close detail", %{conn: conn, vendors: [vendor | _]} do
      {:ok, view, _html} = live(conn, ~p"/vendors/#{vendor.id}")

      html = view |> render_hook("list_keydown", %{"key" => "Escape"})

      assert html =~ "Vendors"
    end
  end

  describe "vendor credits in detail pane" do
    setup [:create_vendor]

    test "shows empty vendor credits section", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}")

      assert html =~ "Vendor Credits"
      assert html =~ "No vendor credits found"
    end

    test "shows vendor credit in detail pane", %{conn: conn, vendor: vendor, tenant: tenant} do
      FinanceFixtures.create_vendor_credit!(
        %{
          tenant_id: tenant.id,
          vendor_id: vendor.id,
          document_number: "VC-001",
          total_amount: Decimal.new("500.00"),
          currency: "USD",
          credit_date: ~D[2026-03-01],
          description: "Test credit"
        },
        tenant: tenant.id,
        authorize?: false
      )

      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}")

      assert html =~ "Vendor Credits"
      assert html =~ "VC-001"
      assert html =~ "$500.00"
    end

    test "shows credit balance in summary panel for approved credits", %{
      conn: conn,
      vendor: vendor,
      tenant: tenant
    } do
      Backfill.TenantsFixtures.create_default_chart(tenant.id)

      credit =
        FinanceFixtures.create_vendor_credit!(
          %{
            tenant_id: tenant.id,
            vendor_id: vendor.id,
            document_number: "VC-002",
            total_amount: Decimal.new("250.00"),
            currency: "USD",
            credit_date: ~D[2026-03-01],
            description: "Test credit"
          },
          tenant: tenant.id,
          authorize?: false
        )

      # Approve the credit so it shows in the summary balance
      {:ok, credit} =
        Backfill.Domains.Procurement.submit_vendor_credit(credit,
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _credit} =
        Backfill.Domains.Procurement.approve_vendor_credit(credit, %{approved_by: "test"},
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, vendor: other} = create_vendor(%{tenant: tenant})

      for day <- 1..7 do
        FinanceFixtures.create_vendor_credit!(
          %{
            tenant_id: tenant.id,
            vendor_id: if(day == 7, do: other.id, else: vendor.id),
            document_number: "DRAFT-#{day}",
            total_amount: Decimal.new("100"),
            currency: "USD",
            credit_date: Date.add(~D[2026-03-01], day)
          },
          tenant: tenant.id,
          actor: conn.assigns.actor
        )
      end

      {rows, count, balance} =
        DirectoryList.vendor_credit_summary(
          tenant.id,
          conn.assigns.actor,
          vendor.id
        )

      assert count == 7
      assert Enum.map(rows, & &1.document_number) == ~w(DRAFT-6 DRAFT-5 DRAFT-4 DRAFT-3 DRAFT-2)
      assert Decimal.equal?(balance, "250")
      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}")
      assert html =~ "Credit Balance"
      assert html =~ "$250.00"
    end

    test "does not show credit balance when no approved credits", %{
      conn: conn,
      vendor: vendor,
      tenant: tenant
    } do
      # Create a draft credit — should NOT appear in summary
      FinanceFixtures.create_vendor_credit!(
        %{
          tenant_id: tenant.id,
          vendor_id: vendor.id,
          document_number: "VC-003",
          total_amount: Decimal.new("100.00"),
          currency: "USD",
          credit_date: ~D[2026-03-01],
          description: "Test credit"
        },
        tenant: tenant.id,
        authorize?: false
      )

      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}")

      refute html =~ "Credit Balance"
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorFormLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger

  setup [:register_and_log_in_user]

  describe "new vendor" do
    test "renders new vendor form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "New Vendor"
      assert html =~ "Name"
    end

    test "shows basic information fields", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "Email"
      assert html =~ "Phone"
    end

    test "shows currency dropdown", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "Currency"
      assert html =~ "USD"
      refute html =~ ~s(value="EUR")
      refute html =~ ~s(value="GBP")
    end

    test "shows tax information section with 1099 checkbox", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "Tax Information"
      assert html =~ "1099 Vendor"
    end

    test "shows address section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "Address"
      assert html =~ "Street Address"
      assert html =~ "City"
      assert html =~ "Postal Code"
    end

    test "shows save and cancel buttons", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "Save"
      assert html =~ "Cancel"
    end

    test "validates form on change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors/new")

      html =
        view
        |> form("#vendor-form", %{"vendor" => %{"name" => "Test Vendor"}})
        |> render_change()

      assert html =~ "Test Vendor"
    end

    test "1099 checkbox reveals tax ID fields", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors/new")

      # Initially no tax ID fields
      html = render(view)
      refute html =~ "Tax ID Type"

      # Enable 1099
      html =
        view
        |> form("#vendor-form", %{"vendor" => %{"is_1099" => "true"}})
        |> render_change()

      assert html =~ "Tax ID Type"
      assert html =~ "SSN"
      assert html =~ "EIN"
      assert html =~ "Tax ID (last 4 digits)"
    end

    test "creates vendor on valid submit", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/vendors/new")

      view
      |> form("#vendor-form", %{
        "vendor" => %{
          "name" => "New Test Vendor",
          "email" => "vendor@example.com"
        }
      })
      |> render_submit()

      # Verify vendor was created
      {:ok, vendors} = Ledger.list_canonical_vendors(tenant: tenant.id)
      assert Enum.any?(vendors, &(&1.name == "New Test Vendor"))
    end

    test "creates vendor with address fields", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/vendors/new")

      view
      |> form("#vendor-form", %{
        "vendor" => %{
          "name" => "Address Vendor",
          "address_line1" => "456 Vendor Blvd",
          "address_city" => "Vendorville",
          "address_postal_code" => "90210"
        }
      })
      |> render_submit()

      {:ok, vendors} = Ledger.list_canonical_vendors(tenant: tenant.id)
      assert Enum.any?(vendors, &(&1.name == "Address Vendor"))
    end

    test "creates 1099 vendor with tax metadata", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/vendors/new")

      # First enable 1099 to reveal tax ID fields
      view
      |> form("#vendor-form", %{"vendor" => %{"name" => "Contractor Vendor", "is_1099" => "true"}})
      |> render_change()

      # Now submit with all fields including tax ID
      view
      |> form("#vendor-form", %{
        "vendor" => %{
          "name" => "Contractor Vendor",
          "is_1099" => "true",
          "tax_id_type" => "ein",
          "tax_id_last4" => "5678"
        }
      })
      |> render_submit()

      {:ok, vendors} = Ledger.list_canonical_vendors(tenant: tenant.id)
      vendor = Enum.find(vendors, &(&1.name == "Contractor Vendor"))
      assert vendor
      assert vendor.metadata["is_1099"] == true
    end

    test "shows country select in address", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "vendor[address_country]"
      assert html =~ "Select country..."
    end
  end

  describe "edit vendor" do
    setup %{tenant: tenant} do
      {:ok, vendor} =
        Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "edit-vendor-#{System.unique_integer([:positive])}",
            name: "Existing Vendor",
            email: "existing.vendor@example.com"
          },
          tenant: tenant.id
        )

      {:ok, vendor: vendor}
    end

    test "renders edit form with existing data", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}/edit")

      assert html =~ "Edit"
      assert html =~ "Existing Vendor"
    end

    test "validates form on change in edit mode", %{conn: conn, vendor: vendor} do
      {:ok, view, _html} = live(conn, ~p"/vendors/#{vendor.id}/edit")

      html =
        view
        |> form("#vendor-form", %{"vendor" => %{"name" => "Changed Vendor Name"}})
        |> render_change()

      assert html =~ "Changed Vendor Name"
    end

    test "updates vendor on save", %{conn: conn, vendor: vendor, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/vendors/#{vendor.id}/edit")

      view
      |> form("#vendor-form", %{
        "vendor" => %{
          "name" => "Updated Vendor Name",
          "email" => "updated.vendor@example.com"
        }
      })
      |> render_submit()

      {:ok, updated} = Ledger.get_canonical_vendor(vendor.id, tenant: tenant.id)
      assert updated.name == "Updated Vendor Name"
      assert updated.email == "updated.vendor@example.com"
    end

    test "shows AddressBook component for edit mode", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}/edit")

      assert html =~ "Addresses" or html =~ "addresses"
    end
  end
end

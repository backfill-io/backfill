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

    test "1099 checkbox reveals only a four-digit suffix and W-9 status", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/vendors/new")

      refute has_element?(view, "#vendor-tax-id-last4")

      view |> form("#vendor-form", %{"vendor" => %{"is_1099" => "true"}}) |> render_change()

      refute has_element?(view, "[name='vendor[tax_id_type]']")
      refute has_element?(view, "[name='vendor[tax_ids]']")
      assert has_element?(view, "#vendor-tax-id-last4[maxlength='4']")
      refute has_element?(view, "[name='vendor[tax_id_number]']")
      assert has_element?(view, "#vendor-w9-on-file")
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

    test "keeps the four-digit suffix through input changes, save and reopen", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/vendors/new")

      view
      |> form("#vendor-form", %{"vendor" => %{"name" => "Contractor Vendor", "is_1099" => "true"}})
      |> render_change()

      for digits <- ~w(0 00 005 0056) do
        params = %{"vendor" => %{"tax_id_last4" => digits}}
        view |> form("#vendor-form", params) |> render_change()
        assert has_element?(view, "#vendor-tax-id-last4[value='#{digits}']")
        assert Phoenix.Logger.filter_values(params)["vendor"]["tax_id_last4"] == "[FILTERED]"
      end

      view |> form("#vendor-form", %{"vendor" => %{"w9_on_file" => true}}) |> render_change()
      assert has_element?(view, "#vendor-tax-id-last4[value='0056']")

      view |> form("#vendor-form") |> render_submit()
      assert [vendor] = Ledger.list_canonical_vendors!(tenant: tenant.id)
      refute vendor.tax_id_number
      refute vendor.tax_id_type
      assert vendor.tax_ids == []

      assert vendor.metadata == %{
               "is_1099" => true,
               "tax_id_last4" => "0056",
               "w9_on_file" => true
             }

      {:ok, edit, _} = live(conn, ~p"/vendors/#{vendor.id}/edit")
      assert has_element?(edit, "#vendor-tax-id-last4[value='0056']")
      assert has_element?(edit, "#vendor-w9-on-file[checked]")
    end

    test "allows 1099 vendors while awaiting tax details", %{conn: conn, tenant: tenant} do
      {:ok, view, _} = live(conn, ~p"/vendors/new")

      view
      |> form("#vendor-form", %{"vendor" => %{"name" => "Awaiting W-9", "is_1099" => "true"}})
      |> render_submit()

      assert [vendor] = Ledger.list_canonical_vendors!(tenant: tenant.id)
      assert vendor.metadata["is_1099"]
      refute vendor.metadata["w9_on_file"]
      refute vendor.tax_id_number
      refute vendor.tax_id_type
    end

    test "rejects full numbers and forged tax fields without echoing or storing them", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _} = live(conn, ~p"/vendors/new")

      view
      |> form("#vendor-form", %{"vendor" => %{"name" => "Invalid TIN", "is_1099" => "true"}})
      |> render_change()

      for fields <- [
            %{"tax_id_number" => "000123456"},
            %{"tax_ids" => [%{"value" => "000123456"}]},
            %{"tax_id_type" => "000123456"},
            %{"tax_id_last4" => "000123456"},
            %{"tax_id_last4" => "000-12-3456"},
            %{"tax_id_last4" => "12"},
            %{"tax_id_last4" => "a456"}
          ] do
        params = %{"vendor" => Map.merge(%{"name" => "Invalid TIN", "is_1099" => "true"}, fields)}

        for html <- [render_change(view, "validate", params), render_submit(view, "save", params)] do
          refute html =~ "000123456"
          refute html =~ "000-12-3456"
        end

        assert has_element?(view, "#vendor-tax-id-error")
      end

      assert [] == Ledger.list_canonical_vendors!(tenant: tenant.id)
    end

    test "shows country select in address", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/vendors/new")

      assert html =~ "vendor[address_country]"
      assert html =~ "Select country..."
    end
  end

  describe "edit vendor" do
    setup %{tenant: tenant} = context do
      {:ok, vendor} =
        Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "edit-vendor-#{System.unique_integer([:positive])}",
            name: "Existing Vendor",
            email: "existing.vendor@example.com",
            metadata: Map.get(context, :vendor_metadata, %{}),
            tax_id_number: context[:tax_id_number],
            tax_id_type: context[:tax_id_type]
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

    @tag vendor_metadata: %{"is_1099" => true, "has_w9" => true, "source_note" => "Keep"},
         tax_id_number: "000123456",
         tax_id_type: :ein
    test "does not display or replace an imported TIN when clearing the legacy W-9 flag", %{
      conn: conn,
      vendor: vendor,
      tenant: tenant
    } do
      {:ok, view, _} = live(conn, ~p"/vendors/#{vendor.id}/edit")
      refute render(view) =~ vendor.tax_id_number
      assert has_element?(view, "#vendor-w9-on-file[checked]")
      refute has_element?(view, "[name='vendor[tax_id_number]']")

      view |> form("#vendor-form", %{"vendor" => %{"w9_on_file" => "false"}}) |> render_submit()
      updated = Ledger.get_canonical_vendor!(vendor.id, tenant: tenant.id)
      assert updated.tax_id_number == vendor.tax_id_number
      assert updated.tax_id_type == :ein
      assert updated.metadata["source_note"] == "Keep"
      assert updated.metadata["w9_on_file"] == false
      refute updated.metadata["has_w9"]
    end

    @tag vendor_metadata: %{"is_1099" => true, "tax_id_last4" => "6789", "tax_id_type" => "ssn"}
    test "edits only the four-digit suffix on a legacy vendor", %{
      conn: conn,
      vendor: vendor,
      tenant: tenant
    } do
      path = ~p"/vendors/#{vendor.id}/edit"
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, "#vendor-tax-id-last4[value='6789']")
      refute has_element?(view, "#vendor-tax-id-type")
      view |> form("#vendor-form") |> render_submit()
      legacy = Ledger.get_canonical_vendor!(vendor.id, tenant: tenant.id)
      refute legacy.tax_id_number
      assert legacy.metadata["tax_id_last4"] == "6789"

      {:ok, view, _} = live(conn, path)

      view
      |> form("#vendor-form", %{"vendor" => %{"tax_id_last4" => "0001"}})
      |> render_submit()

      updated = Ledger.get_canonical_vendor!(vendor.id, tenant: tenant.id)
      refute updated.tax_id_number
      assert updated.metadata["tax_id_type"] == "ssn"
      assert updated.metadata["tax_id_last4"] == "0001"

      {:ok, view, _} = live(conn, path)
      view |> form("#vendor-form", %{"vendor" => %{"tax_id_last4" => ""}}) |> render_submit()
      cleared = Ledger.get_canonical_vendor!(vendor.id, tenant: tenant.id)
      refute Map.has_key?(cleared.metadata, "tax_id_last4")
    end

    @tag vendor_metadata: %{"is_1099" => true, "tax_id_last4" => "000123456"}
    test "never displays malformed imported suffixes", %{conn: conn, vendor: vendor} do
      {:ok, view, html} = live(conn, ~p"/vendors/#{vendor.id}/edit")
      refute html =~ "000123456"
      refute render(view) =~ "000123456"
    end

    @tag vendor_metadata: %{"is_1099" => true, "w9_on_file" => true}
    test "a submission without the W-9 control leaves the flag unchanged", %{
      conn: conn,
      vendor: vendor,
      tenant: tenant
    } do
      {:ok, view, _} = live(conn, ~p"/vendors/#{vendor.id}/edit")
      assert has_element?(view, "#vendor-w9-on-file[checked]")

      render_submit(view, "save", %{
        "vendor" => %{"name" => "Changed vendor", "is_1099" => "true"}
      })

      updated = Ledger.get_canonical_vendor!(vendor.id, tenant: tenant.id)
      assert updated.name == "Changed vendor"
      assert updated.metadata["w9_on_file"]
    end

    @tag vendor_metadata: %{
           "is_1099" => true,
           "w9_on_file" => true,
           "source_note" => "Keep",
           "tax_id_last4" => "3456"
         },
         tax_id_number: "000123456",
         tax_id_type: :ssn
    test "unchecking 1099 preserves the TIN, W-9 and unrelated metadata", %{
      conn: conn,
      vendor: vendor,
      tenant: tenant
    } do
      {:ok, view, _} = live(conn, ~p"/vendors/#{vendor.id}/edit")
      view |> form("#vendor-form", %{"vendor" => %{"is_1099" => false}}) |> render_change()
      refute has_element?(view, "#vendor-tax-id-last4")
      view |> form("#vendor-form", %{"vendor" => %{"is_1099" => true}}) |> render_change()
      assert has_element?(view, "#vendor-tax-id-last4[value='3456']")
      assert has_element?(view, "#vendor-w9-on-file[checked]")
      view |> form("#vendor-form", %{"vendor" => %{"is_1099" => false}}) |> render_change()
      view |> form("#vendor-form") |> render_submit()
      updated = Ledger.get_canonical_vendor!(vendor.id, tenant: tenant.id)
      refute updated.metadata["is_1099"]
      assert updated.metadata["w9_on_file"]
      assert updated.metadata["source_note"] == "Keep"
      assert updated.tax_id_number == vendor.tax_id_number
      assert updated.tax_id_type == :ssn
    end

    test "shows AddressBook component for edit mode", %{conn: conn, vendor: vendor} do
      {:ok, _view, html} = live(conn, ~p"/vendors/#{vendor.id}/edit")

      assert html =~ "Addresses" or html =~ "addresses"
    end
  end
end

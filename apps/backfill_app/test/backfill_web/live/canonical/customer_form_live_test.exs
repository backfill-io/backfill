# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CustomerFormLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Finance

  setup [:register_and_log_in_user]

  describe "new customer" do
    test "renders new customer form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "New Customer"
      assert html =~ "Name"
      assert html =~ "Email"
      assert html =~ "Phone"
    end

    test "shows required field indicator for name", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "Name"
      assert html =~ "required"
    end

    test "shows company name field", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "Company Name"
    end

    test "shows billing address section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "Billing Address"
      assert html =~ "Street Address"
      assert html =~ "City"
      assert html =~ "Postal Code"
    end

    test "shows currency dropdown", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "Currency"
      assert html =~ "USD"
      refute html =~ ~s(value="EUR")
      refute html =~ ~s(value="GBP")
    end

    test "shows tax exempt dropdown", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "Tax Exempt"
      assert html =~ "Exempt"
      assert html =~ "Reverse Charge"
    end

    test "shows save buttons in footer", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "Save"
      assert html =~ "Cancel"
    end

    test "validates form on change", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/customers/new")

      html =
        view
        |> form("#customer-form", %{"customer" => %{"name" => "Test Customer"}})
        |> render_change()

      assert html =~ "Test Customer"
    end

    test "creates customer on valid submit", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/customers/new")

      view
      |> form("#customer-form", %{
        "customer" => %{
          "name" => "New Test Customer",
          "email" => "test@example.com",
          "phone" => "555-1234"
        }
      })
      |> render_submit()

      # Verify customer was created
      {:ok, customers} = Finance.list_canonical_customers(tenant: tenant.id)
      assert Enum.any?(customers, &(&1.name == "New Test Customer"))
    end

    test "creates customer with billing address", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/customers/new")

      view
      |> form("#customer-form", %{
        "customer" => %{
          "name" => "Address Customer",
          "billing_line1" => "123 Main St",
          "billing_city" => "Springfield",
          "billing_postal_code" => "62701"
        }
      })
      |> render_submit()

      {:ok, customers} = Finance.list_canonical_customers(tenant: tenant.id)
      assert Enum.any?(customers, &(&1.name == "Address Customer"))
    end

    test "shows country select in billing address", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/customers/new")

      assert html =~ "customer[billing_country]"
      assert html =~ "Select country..."
    end
  end

  describe "edit customer" do
    setup %{tenant: tenant} do
      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_system" => "manual",
              "source_id" => "edit-cust-#{System.unique_integer([:positive])}",
              "name" => "Existing Customer",
              "email" => "existing@example.com",
              "company_name" => "Existing Corp"
            }
          },
          tenant: tenant.id
        )

      {:ok, customer: customer}
    end

    test "renders edit form with existing data", %{conn: conn, customer: customer} do
      {:ok, _view, html} = live(conn, ~p"/customers/#{customer.id}/edit")

      assert html =~ "Edit"
      assert html =~ "existing@example.com"
    end

    test "validates form on change in edit mode", %{conn: conn, customer: customer} do
      {:ok, view, _html} = live(conn, ~p"/customers/#{customer.id}/edit")

      html =
        view
        |> form("#customer-form", %{"customer" => %{"name" => "Changed Name"}})
        |> render_change()

      assert html =~ "Changed Name"
    end

    test "updates customer on save", %{conn: conn, customer: customer, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/customers/#{customer.id}/edit")

      view
      |> form("#customer-form", %{
        "customer" => %{
          "name" => "Updated Customer Name",
          "email" => "updated@example.com"
        }
      })
      |> render_submit()

      {:ok, updated} = Finance.get_canonical_customer(customer.id, tenant: tenant.id)
      assert updated.name == "Updated Customer Name"
      assert updated.email == "updated@example.com"
    end

    test "shows AddressBook component for edit mode", %{conn: conn, customer: customer} do
      {:ok, _view, html} = live(conn, ~p"/customers/#{customer.id}/edit")

      assert html =~ "Addresses" or html =~ "addresses"
    end
  end
end

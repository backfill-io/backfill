# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.GeneralTabTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Tenants

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "general tab rendering" do
    test "renders general tab with company name form", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/general")
      assert html =~ "Company Information"
      assert html =~ "Name"
    end

    test "renders contact section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/general")
      assert html =~ "Company Contact"
      assert html =~ "Email"
      assert html =~ "Phone"
    end

    test "renders address section", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/general")
      assert html =~ "Business Address"
    end

    test "renders digest settings section", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      assert has_element?(view, "#digest-settings-form")
      assert has_element?(view, "#digest-daily-enabled")
      assert has_element?(view, "#digest-weekly-enabled")
    end
  end

  describe "general tab events" do
    test "update_tenant changes company name", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      view
      |> form("form[phx-submit='update_tenant']", %{"tenant" => %{"name" => "New Name"}})
      |> render_submit()

      # Verify the name was updated
      {:ok, updated} = Tenants.get_tenant(tenant.id)
      assert updated.name == "New Name"
    end

    test "update_contact saves contact info", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      view
      |> form("form[phx-submit='update_contact']", %{
        "contact" => %{
          "email" => "test@example.com",
          "phone" => "+1 555-1234",
          "website" => "https://example.com"
        }
      })
      |> render_submit()

      {:ok, updated} = Tenants.get_tenant(tenant.id)
      assert updated.email == "test@example.com"
    end

    test "update_address saves address fields", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      view
      |> form("form[phx-submit='update_address']", %{
        "address" => %{
          "street" => "123 Main St",
          "city" => "Springfield",
          "state" => "IL",
          "postal_code" => "62701",
          "country" => "US"
        }
      })
      |> render_submit()

      {:ok, updated} = Tenants.get_tenant(tenant.id)
      assert updated.address.street == "123 Main St"
      assert updated.address.city == "Springfield"
    end

    test "update_digest_settings saves timezone and tenant-level digest toggles", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      view
      |> form("#digest-settings-form", %{
        "digest" => %{
          "timezone" => "America/Los_Angeles",
          "daily_enabled" => "false",
          "weekly_enabled" => "true"
        }
      })
      |> render_submit()

      {:ok, updated} = Tenants.get_tenant(tenant.id)
      assert updated.timezone == "America/Los_Angeles"
      refute updated.digest_settings["daily_enabled"]
      assert updated.digest_settings["weekly_enabled"]
    end

    test "update_legal saves legal name", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      view
      |> form("form[phx-submit='update_legal']", %{
        "legal" => %{
          "legal_name" => "Backfill Holdings LLC"
        }
      })
      |> render_submit()

      {:ok, updated} = Tenants.get_tenant(tenant.id)
      assert updated.legal_name == "Backfill Holdings LLC"
    end

    test "update_tenant with empty name shows error or keeps old name", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      html =
        view
        |> form("form[phx-submit='update_tenant']", %{"tenant" => %{"name" => ""}})
        |> render_submit()

      # Either shows validation error or keeps old name
      {:ok, reloaded} = Tenants.get_tenant(tenant.id)
      assert html =~ "error" or html =~ "required" or reloaded.name == tenant.name
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountSettingsLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Accounts
  alias Backfill.Accounts.Authentication
  alias Backfill.Accounts.TOTP
  alias Backfill.Domains.Platform
  alias Backfill.NotificationPreferences
  alias Backfill.Tenants

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "account deletion section" do
    test "delete account section is visible", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/account")

      assert html =~ "Danger Zone"
      assert html =~ "Delete Account"
      assert html =~ "Delete your profile, private chats, and sole-admin companies."
    end

    test "shows correct count of companies to be deleted", %{conn: conn, user: user} do
      {:ok, _view, html} = live(conn, ~p"/account")

      # User has 1 company
      assert html =~ "1"
      assert html =~ "company"

      # Create a second tenant
      {:ok, tenant2} =
        Tenants.create_tenant(%{
          name: "Second Company",
          business_type: :llc,
          industry: "Technology"
        })

      {:ok, _} =
        Platform.create_tenant_user(%{
          user_id: user.id,
          tenant_id: tenant2.id,
          role: :admin
        })

      # Refresh the page to see updated count
      {:ok, _view, html} = live(conn, ~p"/account")
      assert html =~ "2"
      assert html =~ "companies"
    end

    test "delete modal opens on button click", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/account")

      # Click the delete button
      view |> element("button", "Delete Account") |> render_click()

      # Modal should be visible
      assert has_element?(view, "h3", "Delete Your Account")
      assert has_element?(view, "input[name=\"confirmation_email\"]")
      assert render(view) =~ user.email
    end

    test "wrong email shows error, doesn't delete", %{conn: conn, user: user, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/account")

      # Open modal and submit wrong email
      view |> element("button", "Delete Account") |> render_click()

      view
      |> form("form[phx-submit='confirm_delete_account']", %{
        confirmation_email: "wrong@example.com"
      })
      |> render_submit()

      # Should show error
      assert render(view) =~ "Email doesn&#39;t match"

      # User and tenant should still exist
      assert Accounts.get_user(user.id)
      assert {:ok, _} = Tenants.get_tenant(tenant.id)
    end

    test "correct email deletes account and redirects to the public login page", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/account")

      # Open modal and submit correct email
      view |> element("button", "Delete Account") |> render_click()

      view
      |> form("form[phx-submit='confirm_delete_account']", %{confirmation_email: user.email})
      |> render_submit()

      assert_redirect(view, ~p"/log-in")

      # User should be deleted
      refute Accounts.get_user(user.id)

      # Tenant should be deleted (user was sole admin)
      assert {:error, :not_found} = Tenants.get_tenant(tenant.id)

      assert recycle(conn) |> get(~p"/log-in") |> html_response(200)
    end

    test "a member can delete their account and the company stays", %{
      conn: conn,
      tenant: tenant,
      user: owner
    } do
      {member, _} = Backfill.AccountsFixtures.add_user_to_tenant(tenant, role: :member)
      {:ok, view, _html} = conn |> recycle() |> log_in_user(member) |> live(~p"/account")
      view |> element("button", "Delete Account") |> render_click()
      Backfill.Repo.clear_tenant()

      view
      |> form("form[phx-submit='confirm_delete_account']", %{confirmation_email: member.email})
      |> render_submit()

      assert_redirect(view, ~p"/log-in")
      refute Accounts.get_user(member.id)
      assert Accounts.get_user(owner.id)
      assert {:ok, _} = Tenants.get_tenant(tenant.id)
    end

    test "modal can be closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/account")

      # Open modal
      view |> element("button", "Delete Account") |> render_click()
      assert has_element?(view, "h3", "Delete Your Account")

      # Close modal via cancel button
      view |> element("button", "Cancel") |> render_click()
      refute has_element?(view, "h3", "Delete Your Account")
    end
  end

  describe "default company dropdown" do
    test "single-tenant users see a read-only company label", %{conn: conn, tenant: tenant} do
      {:ok, _view, html} = live(conn, ~p"/account")

      assert html =~ "Default Company"
      assert html =~ tenant.name
      refute html =~ ~s(name="user[default_tenant_id]")
    end

    test "multi-tenant users see a dropdown with their tenants", %{conn: conn, user: user} do
      {:ok, tenant2} =
        Tenants.create_tenant(%{
          name: "Acme Holdings",
          business_type: :llc,
          industry: "Technology"
        })

      {:ok, _} =
        Platform.create_tenant_user(%{
          user_id: user.id,
          tenant_id: tenant2.id,
          role: :admin
        })

      {:ok, view, html} = live(conn, ~p"/account")

      assert html =~ ~s(name="user[default_tenant_id]")
      assert html =~ "Acme Holdings"
      assert has_element?(view, ~s(select#default_tenant_id option[value="#{tenant2.id}"]))
    end

    test "saving persists default_tenant_id", %{conn: conn, user: user} do
      {:ok, tenant2} =
        Tenants.create_tenant(%{
          name: "Second Company",
          business_type: :llc,
          industry: "Technology"
        })

      {:ok, _} =
        Platform.create_tenant_user(%{
          user_id: user.id,
          tenant_id: tenant2.id,
          role: :admin
        })

      {:ok, view, _html} = live(conn, ~p"/account")

      view
      |> form("form[phx-submit='save']", %{
        user: %{
          first_name: user.first_name || "Jane",
          last_name: user.last_name || "Doe",
          phone: "",
          default_tenant_id: tenant2.id
        }
      })
      |> render_submit()

      assert Accounts.get_user!(user.id).default_tenant_id == tenant2.id
    end

    test "rejects default_tenant_id the user does not belong to", %{conn: conn, user: user} do
      # Create a second tenant so the user actually sees the dropdown.
      {:ok, tenant2} =
        Tenants.create_tenant(%{
          name: "Visible Company",
          business_type: :llc,
          industry: "Technology"
        })

      {:ok, _} =
        Platform.create_tenant_user(%{
          user_id: user.id,
          tenant_id: tenant2.id,
          role: :admin
        })

      # And a tenant the user does NOT belong to.
      {:ok, other_tenant} =
        Tenants.create_tenant(%{
          name: "Off-Limits Co",
          business_type: :llc,
          industry: "Technology"
        })

      {:ok, view, _html} = live(conn, ~p"/account")

      # Bypass form/3's select-option membership check to simulate a tampered
      # submission. The server-side guard is what we're verifying.
      render_submit(view, "save", %{
        "user" => %{
          "first_name" => user.first_name || "Jane",
          "last_name" => user.last_name || "Doe",
          "phone" => "",
          "default_tenant_id" => other_tenant.id
        }
      })

      assert Accounts.get_user!(user.id).default_tenant_id == nil
    end
  end

  describe "notification preferences" do
    test "renders notification preferences", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/account")

      assert has_element?(view, "#notification_preferences")
      assert has_element?(view, "#notification_preference_operational")
      assert has_element?(view, "#notification_preference_digest_daily")
      assert has_element?(view, "#notification_preference_digest_weekly")
      refute has_element?(view, "#notification_preference_billing")
      refute has_element?(view, "#notification_preference_lifecycle")
      refute has_element?(view, "#notification_preference_product")
      refute has_element?(view, "#notification_preferences span", "On")
      refute has_element?(view, "#notification_preferences span", "Off")
    end

    test "toggles a notification preference", %{conn: conn, tenant: tenant, user: user} do
      {:ok, view, _html} = live(conn, ~p"/account")

      view
      |> element("#notification_pref_digest_weekly")
      |> render_click()

      refute NotificationPreferences.email_enabled?(tenant.id, user.id, :digest_weekly)
      assert render(view) =~ "Notification preferences updated"
    end
  end

  describe "native two-factor authentication" do
    test "offers password recovery and authenticator enrollment", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/account")
      assert has_element?(view, "a[href='/reset-password']")
      assert has_element?(view, "button[phx-click='start_totp_setup']")
    end

    test "enrollment requires a recent native login", %{conn: conn, user: user} do
      token = Authentication.generate_session_token(user)

      conn =
        conn
        |> Plug.Test.init_test_session(%{user_token: token})
        |> Plug.Conn.delete_session(:current_user_id)

      {:ok, view, _} = live(conn, ~p"/account")
      view |> element("button[phx-click='start_totp_setup']") |> render_click()
      assert has_element?(view, "#enable-totp-form")

      secret =
        view
        |> element("code")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()
        |> Base.decode32!(padding: false)

      code = TOTP.code(secret, div(System.system_time(:second), 30))
      view |> form("#enable-totp-form", %{code: code}) |> render_submit()
      assert Accounts.get_user!(user.id).totp_enabled
      assert has_element?(view, "#disable-totp-form")
    end

    test "disabling MFA requires a valid unused authenticator code", %{conn: conn, user: user} do
      secret = TOTP.generate_secret()

      user
      |> Ecto.Changeset.change(totp_enabled: true, totp_secret: secret)
      |> Backfill.Repo.update!()

      {:ok, view, _} = live(conn, ~p"/account")
      view |> form("#disable-totp-form", %{code: "invalid"}) |> render_submit()
      assert Accounts.get_user!(user.id).totp_enabled
      code = TOTP.code(secret, div(System.system_time(:second), 30))
      view |> form("#disable-totp-form", %{code: code}) |> render_submit()
      refute Accounts.get_user!(user.id).totp_enabled
    end
  end
end

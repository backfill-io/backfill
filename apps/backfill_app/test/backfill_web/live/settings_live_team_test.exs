# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.SettingsLiveTeamTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.AccountsFixtures
  alias Backfill.Resources.TenantUser

  require Ash.Query

  setup do
    Application.put_env(:swoosh, :shared_test_process, self())
    on_exit(fn -> Application.delete_env(:swoosh, :shared_test_process) end)
  end

  describe "Team tab as admin" do
    setup %{conn: conn} do
      {:ok, tenant} =
        Backfill.Tenants.create_tenant(%{
          name: "Test Company #{System.unique_integer()}",
          business_type: :llc
        })

      {user, _tenant, tenant_user, _actor} = AccountsFixtures.admin_fixture(%{tenant: tenant})
      conn = log_in_user(conn, user, tenant, tenant_user)

      %{conn: conn, user: user, tenant: tenant, tenant_user: tenant_user}
    end

    test "shows team tab for admins", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/team")

      assert has_element?(view, "h2", "Team Members")
      assert has_element?(view, "h3", "Invite Team Member")
    end

    test "shows accountant and viewer role options", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/team")

      assert has_element?(view, "select[name='invite[role]'] option[value='accountant']")
      assert has_element?(view, "select[name='invite[role]'] option[value='viewer']")
    end

    test "displays current team members", %{conn: conn, user: user} do
      {:ok, _view, html} = live(conn, ~p"/settings/team")

      assert html =~ user.email
      assert html =~ "Admin"
      assert html =~ "Accepted"
    end

    test "can invite a new user", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/team")

      view
      |> form("form", %{
        "invite" => %{
          "email" => "newmember@example.com",
          "role" => "member"
        }
      })
      |> render_submit()

      # Should show success flash and the new pending invite
      assert render(view) =~ "Invitation sent"
      assert render(view) =~ "newmember@example.com"
      assert render(view) =~ "Pending"
    end

    test "can invite accountant and viewer users", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/team")

      for {email, role} <- [
            {"accountant@example.com", "accountant"},
            {"viewer@example.com", "viewer"}
          ] do
        view
        |> form("form", %{"invite" => %{"email" => email, "role" => role}})
        |> render_submit()

        tenant_user =
          TenantUser
          |> Ash.Query.filter(invited_email == ^email)
          |> Ash.read_one!(tenant: tenant.id, authorize?: false)

        assert tenant_user.role == String.to_existing_atom(role)
        assert render(view) =~ String.capitalize(role)
      end
    end

    test "shows error for duplicate invite", %{conn: conn} do
      # First invite succeeds
      {:ok, view, _html} = live(conn, ~p"/settings/team")

      view
      |> form("form", %{
        "invite" => %{"email" => "duplicate@example.com", "role" => "member"}
      })
      |> render_submit()

      # Second invite should fail
      view
      |> form("form", %{
        "invite" => %{"email" => "duplicate@example.com", "role" => "member"}
      })
      |> render_submit()

      assert render(view) =~ "already pending"
    end

    test "can change user role", %{conn: conn, tenant: tenant} do
      # Add a member to the tenant
      {_member_user, member_tenant_user} =
        AccountsFixtures.add_user_to_tenant(tenant, role: :member)

      {:ok, view, _html} = live(conn, ~p"/settings/team")

      # Change role to admin
      view
      |> element("select[name='role-#{member_tenant_user.id}']")
      |> render_change(%{
        "tenant-user-id" => member_tenant_user.id,
        "role-#{member_tenant_user.id}" => "admin"
      })

      assert render(view) =~ "Role updated"
    end

    test "can change user role to accountant and viewer and falls back to member", %{
      conn: conn,
      tenant: tenant
    } do
      {_member_user, member_tenant_user} =
        AccountsFixtures.add_user_to_tenant(tenant, role: :member)

      {:ok, view, _html} = live(conn, ~p"/settings/team")

      view
      |> element("select[name='role-#{member_tenant_user.id}']")
      |> render_change(%{
        "tenant-user-id" => member_tenant_user.id,
        "role-#{member_tenant_user.id}" => "accountant"
      })

      assert Ash.get!(TenantUser, member_tenant_user.id, tenant: tenant.id, authorize?: false).role ==
               :accountant

      view
      |> element("select[name='role-#{member_tenant_user.id}']")
      |> render_change(%{
        "tenant-user-id" => member_tenant_user.id,
        "role-#{member_tenant_user.id}" => "viewer"
      })

      assert Ash.get!(TenantUser, member_tenant_user.id, tenant: tenant.id, authorize?: false).role ==
               :viewer

      view
      |> element("select[name='role-#{member_tenant_user.id}']")
      |> render_change(%{
        "tenant-user-id" => member_tenant_user.id,
        "role-#{member_tenant_user.id}" => "unexpected"
      })

      assert Ash.get!(TenantUser, member_tenant_user.id, tenant: tenant.id, authorize?: false).role ==
               :member
    end

    test "cannot demote sole admin", %{conn: conn, tenant_user: admin_tenant_user} do
      {:ok, view, _html} = live(conn, ~p"/settings/team")

      # The admin user should not have a role dropdown (since they're the current user)
      refute has_element?(view, "select[name='role-#{admin_tenant_user.id}']")
    end

    test "can remove a user", %{conn: conn, tenant: tenant} do
      # Add a member to remove
      {_member_user, member_tenant_user} =
        AccountsFixtures.add_user_to_tenant(tenant, role: :member, email: "toremove@example.com")

      {:ok, view, _html} = live(conn, ~p"/settings/team")

      # Click remove button
      view
      |> element(
        "button[phx-click='show_remove_modal'][phx-value-tenant-user-id='#{member_tenant_user.id}']"
      )
      |> render_click()

      # Confirm removal
      view
      |> element("button[phx-click='confirm_remove_user']")
      |> render_click()

      assert render(view) =~ "Team member removed"
      refute render(view) =~ "toremove@example.com"
    end
  end

  describe "Team tab as member" do
    setup %{conn: conn} do
      {:ok, tenant} =
        Backfill.Tenants.create_tenant(%{
          name: "Member Company #{System.unique_integer()}",
          business_type: :llc
        })

      {user, _tenant, tenant_user, _actor} = AccountsFixtures.member_fixture(%{tenant: tenant})
      conn = log_in_user(conn, user, tenant, tenant_user)

      %{conn: conn, user: user, tenant: tenant}
    end

    test "does not show team tab for members", %{conn: conn} do
      # Non-admin members are redirected away from settings entirely
      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/settings")
    end

    test "redirects to general tab if accessing team directly", %{conn: conn} do
      # Non-admin members are redirected away from settings entirely
      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/settings/team")
    end
  end

  describe "Team tab as granular roles" do
    test "redirects accountant and viewer away from settings" do
      for role <- [:accountant, :viewer] do
        {user, tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture(%{role: role})
        conn = build_conn() |> log_in_user(user, tenant, tenant_user)

        assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/settings/team")
      end
    end
  end
end

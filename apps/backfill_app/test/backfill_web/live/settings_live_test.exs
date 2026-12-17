# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Accounts
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.Policies.Config
  alias Backfill.Tenants
  alias BackfillWeb.SettingsLive.DangerTab

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "Accounting tab - slot coverage" do
    test "displays slot coverage when accounts have slots assigned", %{
      conn: conn,
      tenant: tenant
    } do
      # Create an account with a slot assigned
      {:ok, _account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            name: "Accounts Receivable",
            code: "1100",
            type: :asset,
            sub_type: "Accounts Receivable",
            source_system: "test",
            source_id: "test-ar-1",
            slot: "ar",
            active: true
          },
          tenant: tenant.id
        )

      {:ok, _account2} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            name: "Revenue",
            code: "4000",
            type: :revenue,
            sub_type: "Sales",
            source_system: "test",
            source_id: "test-rev-1",
            slot: "revenue",
            active: true
          },
          tenant: tenant.id
        )

      # Verify Config.check_slot_coverage returns the slots
      coverage = Config.check_slot_coverage(tenant.id)
      assert coverage.assigned == 2
      assert "ar" in coverage.assigned_slots
      assert "revenue" in coverage.assigned_slots

      # Load the accounting tab
      {:ok, _view, html} = live(conn, ~p"/settings/accounting")

      # Should show the assigned slots count
      assert html =~ "2"
      assert html =~ "slots assigned"
    end

    test "displays warning when no slots are assigned", %{conn: conn, tenant: _tenant} do
      # Don't create any accounts with slots

      {:ok, _view, html} = live(conn, ~p"/settings/accounting")

      # Should show action needed warning
      assert html =~ "Action needed"
      assert html =~ "0"
    end

    test "shows document processing status for each document type", %{conn: conn, tenant: tenant} do
      # Create accounts for some document types
      {:ok, _} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            name: "AR",
            code: "1100",
            type: :asset,
            sub_type: "Accounts Receivable",
            source_system: "test",
            source_id: "test-ar-2",
            slot: "ar",
            active: true
          },
          tenant: tenant.id
        )

      {:ok, _} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            name: "Revenue",
            code: "4000",
            type: :revenue,
            sub_type: "Sales",
            source_system: "test",
            source_id: "test-rev-2",
            slot: "revenue",
            active: true
          },
          tenant: tenant.id
        )

      {:ok, _view, html} = live(conn, ~p"/settings/accounting")

      # Document Processing Status section should exist
      assert html =~ "Document Processing Status"
      # Invoices should show as ready (needs ar, revenue - both assigned)
      assert html =~ "Invoices"
    end
  end

  describe "tab navigation" do
    test "both tab switchers link to each section and patch the selected tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#digest-settings-form")

      for {route, label} <- [
            {"team", "Team"},
            {"accounting", "Accounting"},
            {"customization", "Customization"},
            {"ai", "AI"},
            {"api-keys", "API Keys"},
            {"danger", "Danger Zone"},
            {"general", "General"}
          ] do
        path = ~p"/settings/#{route}"
        assert has_element?(view, "#settings-tab-switcher a[href='#{path}']", label)
        view |> element("#settings-page nav a[href='#{path}']", label) |> render_click()
        assert_patch(view, path)
        assert has_element?(view, "#settings-tab-switcher summary", label)
        assert page_title(view) =~ "Settings • #{label}"
      end
    end

    test "unrecognized sections fall back to General", %{conn: conn} do
      for path <- [~p"/settings/data", ~p"/settings/unknown"] do
        {:ok, view, html} = live(conn, path)
        assert has_element?(view, "#digest-settings-form")
        assert page_title(view) =~ "Settings • General"
        refute html =~ "Export All Data"
      end
    end

    test "renders mobile and desktop tab switchers", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/general")

      assert html =~ ~s(id="settings-tab-switcher")
      assert html =~ "md:hidden"
      assert html =~ "px-4 py-3 text-base"
      assert html =~ "-mb-px md:flex"
      assert html =~ "General"
      refute html =~ "Import/Export Data"
    end

    test "non-admin user is redirected from settings", %{conn: conn} do
      # Create a member (non-admin) user
      {member_user, tenant, tenant_user, _actor} = Backfill.AccountsFixtures.member_fixture()
      conn = log_in_user(conn, member_user, tenant, tenant_user)

      # Non-admin users are redirected to "/" on mount via push_navigate
      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/settings/general")
    end

    test "tenant_updated message updates tenant data", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/general")

      # Send a handled PubSub message type
      send(view.pid, {:tenant_updated, tenant})

      # View should still be alive and rendering
      html = render(view)
      assert html =~ "Company Information" or html =~ "Settings"
    end
  end

  describe "Danger Zone tab - company deletion" do
    test "user with multiple companies sees Delete Company button", %{
      conn: conn,
      user: user,
      tenant: _tenant
    } do
      # Create a second tenant for the user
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

      {:ok, view, _html} = live(conn, ~p"/settings/danger")
      html = render(view)

      # Should see the enabled delete button
      assert html =~ "Delete Company"
      refute html =~ ~s(disabled="disabled")
      # Should NOT see the "delete account instead" message
      refute html =~ "Delete your account instead"
    end

    test "user with one company sees disabled button and account deletion link", %{
      conn: conn,
      tenant: _tenant
    } do
      {:ok, _view, html} = live(conn, ~p"/settings/danger")

      # Should see the disabled delete button
      assert html =~ "Delete Company"
      assert html =~ ~s(disabled)
      # Should see the "delete account instead" message with link
      assert html =~ "This is your only company"
      assert html =~ "Delete your account instead"
      assert html =~ ~p"/account"
    end

    test "delete modal opens on button click", %{conn: _conn, user: user, tenant: tenant} do
      # Create a second tenant for the user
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

      socket = danger_socket(tenant, user)

      assert {:noreply, updated_socket} =
               DangerTab.handle_event("open_delete_company_modal", %{}, socket)

      assert updated_socket.assigns.delete_company_confirmation
    end

    test "wrong company name shows error, doesn't delete", %{
      conn: _conn,
      user: user,
      tenant: tenant
    } do
      # Create a second tenant for the user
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

      socket = danger_socket(tenant, user)

      assert {:noreply, _socket} =
               DangerTab.handle_event(
                 "confirm_delete_company",
                 %{"confirmation_name" => "Wrong Name"},
                 socket
               )

      # Tenant should still exist
      assert {:ok, _} = Tenants.get_tenant(tenant.id)
    end

    test "deleting the last remaining company redirects to a reachable login page", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      assert {:noreply, socket} =
               DangerTab.handle_event(
                 "confirm_delete_company",
                 %{"confirmation_name" => tenant.name},
                 danger_socket(tenant, user)
               )

      assert {:redirect, %{to: "/log-in"}} = socket.redirected
      assert {:error, :not_found} = Tenants.get_tenant(tenant.id)
      assert Accounts.count_tenants_for_user(user.id) == 0
      assert recycle(conn) |> get(~p"/log-in") |> html_response(200)
    end

    test "correct company name deletes and redirects to another company", %{
      conn: _conn,
      user: user,
      tenant: tenant
    } do
      # Create a second tenant for the user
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

      socket = danger_socket(tenant, user)

      assert {:noreply, updated_socket} =
               DangerTab.handle_event(
                 "confirm_delete_company",
                 %{"confirmation_name" => tenant.name},
                 socket
               )

      assert {:redirect, %{to: path}} = updated_socket.redirected
      assert path =~ ~p"/companies/switch/#{tenant2.id}"

      # Tenant should be deleted
      assert {:error, :not_found} = Tenants.get_tenant(tenant.id)

      # User should still have the other company
      assert Accounts.count_tenants_for_user(user.id) == 1
    end
  end

  defp danger_socket(tenant, user) do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        tenant: tenant,
        current_user: user,
        delete_company_confirmation: false,
        deleting: false
      }
    }
  end
end

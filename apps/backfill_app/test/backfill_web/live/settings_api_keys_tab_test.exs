# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.ApiKeysTabTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.ApiClients
  alias Backfill.Domains.Platform

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "API keys tab rendering" do
    test "renders API keys tab with generate button", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "API Keys"
      assert html =~ "Generate New Key"
    end

    test "shows empty state when no API clients exist", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "No API keys" or html =~ "Generate New Key"
    end
  end

  describe "API key creation modal" do
    test "opens modal when clicking Generate New Key", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      html =
        view
        |> element("button", "Generate New Key")
        |> render_click()

      assert html =~ "Create API Key"
      assert html =~ "Permissions"
      assert html =~ "Financial data (read)"
      assert html =~ "Financial data (write)"
      assert html =~ "scopes[banking:read]"
      assert html =~ "scopes[banking:categorize]"
      assert html =~ "scopes[banking:apply_payment]"
      assert html =~ "Reports"
      refute html =~ "Extensions"
    end

    test "closes modal when clicking Cancel", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view |> element("button", "Generate New Key") |> render_click()

      html =
        view
        |> element("button", "Cancel")
        |> render_click()

      refute html =~ "Create API Key"
    end

    test "creates key with name and selected scopes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{
        "profile" => "detailed_agent",
        "name" => "Reporting Key",
        "scopes" => %{"finance:read" => "true", "reports:read" => "true"}
      })
      |> render_submit()

      html = render(view)
      assert html =~ "New API Key Created"
      assert html =~ "Reporting Key"
      assert html =~ "Scopes: finance:read, reports:read"
    end

    test "creates key with expiration", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{
        "profile" => "detailed_agent",
        "name" => "Expiring Key",
        "expires_at" => "2026-12-31T23:59",
        "scopes" => %{"finance:read" => "true"}
      })
      |> render_submit()

      html = render(view)
      assert html =~ "Expiring Key"
      assert html =~ "Dec 31, 2026 at 23:59"
    end

    test "rejects key with no scopes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{"name" => "No Scope Key"})
      |> render_submit()

      html = render(view)
      refute html =~ "New API Key Created"
    end
  end

  describe "scopes display in table" do
    test "shows scope badges for key with scopes", %{conn: conn, tenant: tenant} do
      token_data = ApiClients.generate_token()

      {:ok, _client} =
        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Scoped Key",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read", "reports:read"]
        })

      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "Scoped Key"
      assert html =~ "finance:read"
      assert html =~ "reports:read"
    end

    test "shows single scope badge", %{conn: conn, tenant: tenant} do
      token_data = ApiClients.generate_token()

      {:ok, _client} =
        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Single Scope Key",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read"]
        })

      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "Single Scope Key"
      assert html =~ "finance:read"
    end

    test "shows Scopes column header", %{conn: conn, tenant: tenant} do
      token_data = ApiClients.generate_token()

      {:ok, _client} =
        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Any Key",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read"]
        })

      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "Scopes"
    end

    test "shows lifecycle columns and status badges", %{conn: conn, tenant: tenant} do
      token_data = ApiClients.generate_token()

      {:ok, _client} =
        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Lifecycle Key",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read"],
          expires_at: ~U[2026-12-31 23:59:00Z],
          last_used_at: ~U[2026-07-01 10:30:00Z]
        })

      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "Expires"
      assert html =~ "Last used"
      assert html =~ "Status"
      assert html =~ "Dec 31, 2026 at 23:59"
      assert html =~ "Jul 1, 2026 at 10:30"
      assert html =~ "Active"
    end
  end

  describe "API keys tab events" do
    test "admins can grant proposals alone and optionally add read access", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")
      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{
        "profile" => "legacy",
        "name" => "Invoice reviewer",
        "scopes" => %{"proposals:write" => "true"}
      })
      |> render_submit()

      assert [%{id: id, scopes: ["proposals:write"]}] = ApiClients.list_for_tenant(tenant.id)

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{id}']")
      |> render_click()

      assert has_element?(view, "#api-key-form input[name='scopes[proposals:write]'][checked]")

      view
      |> form("#api-key-form", %{"scopes" => %{"finance:read" => "true"}})
      |> render_submit()

      assert [%{id: ^id, scopes: ["finance:read", "proposals:write"]}] =
               ApiClients.list_for_tenant(tenant.id)
    end

    test "a demoted admin cannot create keys using a cached LiveView actor", %{
      conn: conn,
      tenant: tenant,
      tenant_user: membership
    } do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")
      view |> element("button", "Generate New Key") |> render_click()

      # Change persisted authority without broadcasting, to exercise the event
      # boundary independently of normal force-logout delivery.
      Platform.update_tenant_user!(membership, %{role: :viewer},
        tenant: tenant.id,
        authorize?: false
      )

      view
      |> form("#api-key-form", %{
        "name" => "Stale Admin Key",
        "scopes" => %{"finance:read" => "true", "finance:write" => "true"}
      })
      |> render_submit()

      assert ApiClients.list_for_tenant(tenant.id) == []
      assert has_element?(view, "#api-key-form")
    end

    test "dismiss_new_credentials hides banner", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      # Open modal and create key
      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{
        "profile" => "detailed_agent",
        "name" => "Dismiss Test",
        "scopes" => %{"finance:read" => "true"}
      })
      |> render_submit()

      # Dismiss it
      view
      |> element("button[phx-click='dismiss_new_credentials']")
      |> render_click()

      html = render(view)
      refute html =~ "New API Key Created"
    end

    test "shows existing API clients in list", %{conn: conn, tenant: tenant} do
      token_data = ApiClients.generate_token()

      {:ok, _client} =
        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Test Key",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read"]
        })

      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "bf_" or html =~ "Revoke"
    end

    test "delete_api_key revokes a key", %{conn: conn, tenant: tenant} do
      token_data = ApiClients.generate_token()

      {:ok, client} =
        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Delete Me Key",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read"]
        })

      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      delete_selector = "button[phx-click='delete_api_key'][phx-value-id='#{client.id}']"

      assert has_element?(view, delete_selector)

      view |> element(delete_selector) |> render_click()

      html = render(view)
      assert html =~ "Delete Me Key"
      assert html =~ "Revoked"
      refute has_element?(view, delete_selector)
    end

    test "multiple keys display in list", %{conn: conn, tenant: tenant} do
      for i <- 1..3 do
        token_data = ApiClients.generate_token()

        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Key #{i}",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read"]
        })
      end

      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "Key 1"
      assert html =~ "Key 2"
      assert html =~ "Key 3"
    end
  end

  describe "API key editing" do
    setup %{tenant: tenant} do
      token_data = ApiClients.generate_token()

      {:ok, client} =
        ApiClients.create_api_client(%{
          tenant_id: tenant.id,
          name: "Editable Key",
          token_hash: token_data.token_hash,
          token_prefix: token_data.token_prefix,
          scopes: ["finance:read"]
        })

      {:ok, client: client}
    end

    test "shows Edit button for each API key", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings/api-keys")
      assert html =~ "Edit"
    end

    test "opens edit modal with pre-populated name and scopes", %{conn: conn, client: client} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      html =
        view
        |> element("button[phx-click='edit_api_key'][phx-value-id='#{client.id}']")
        |> render_click()

      assert html =~ "Edit API Key"
      assert html =~ "Editable Key"
      assert html =~ "Save Changes"
    end

    test "updates key name and scopes", %{conn: conn, client: client} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{client.id}']")
      |> render_click()

      view
      |> form("#api-key-form", %{
        "name" => "Renamed Key",
        "scopes" => %{"finance:read" => "true", "reports:read" => "true"}
      })
      |> render_submit()

      html = render(view)
      assert html =~ "Renamed Key"
      refute html =~ "Edit API Key"
    end

    test "a demoted admin cannot edit or revoke keys through a stale component", %{
      conn: conn,
      tenant: tenant,
      tenant_user: membership,
      client: client
    } do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{client.id}']")
      |> render_click()

      Platform.update_tenant_user!(membership, %{role: :viewer},
        tenant: tenant.id,
        authorize?: false
      )

      view
      |> form("#api-key-form", %{
        "name" => "Changed by stale admin",
        "scopes" => %{"finance:read" => "true", "finance:write" => "true"}
      })
      |> render_submit()

      current = ApiClients.get_api_client(client.id, tenant.id)
      assert current.name == client.name
      assert current.scopes == client.scopes

      view
      |> element("button[phx-click='delete_api_key'][phx-value-id='#{client.id}']")
      |> render_click()

      assert ApiClients.get_api_client(client.id, tenant.id).revoked_at == nil
    end

    test "updates key expiration", %{conn: conn, client: client} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{client.id}']")
      |> render_click()

      view
      |> form("#api-key-form", %{
        "name" => "Editable Key",
        "expires_at" => "2026-11-15T08:45",
        "scopes" => %{"finance:read" => "true"}
      })
      |> render_submit()

      html = render(view)
      assert html =~ "Nov 15, 2026 at 08:45"
    end

    test "closes edit modal on cancel", %{conn: conn, client: client} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{client.id}']")
      |> render_click()

      html =
        view
        |> element("button", "Cancel")
        |> render_click()

      refute html =~ "Edit API Key"
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.ApiKeysTabTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.ApiClients
  alias Backfill.ApiClientsFixtures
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

  describe "API key creation" do
    test "opens the form when clicking Generate New Key", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view |> element("button", "Generate New Key") |> render_click()
      html = render(view)

      assert html =~ "Create API Key"
      assert html =~ "How much can this key see?"
      assert html =~ "What can it do?"
      assert html =~ "scopes[finance:write]"
      assert html =~ "scopes[banking:read]"
      assert html =~ "scopes[banking:categorize]"
      assert html =~ "scopes[banking:apply_payment]"
      assert html =~ "Financial reports"
      refute html =~ "Extensions"
    end

    test "closes the form when clicking Cancel", %{conn: conn} do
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
        "name" => "Reporting Key",
        "scopes" => %{"reports:read" => "true"}
      })
      |> render_submit()

      html = render(view)
      assert html =~ "New API Key Created"
      assert html =~ "Reporting Key"
      assert html =~ "Access: Records, Reports"
    end

    test "a key without an expiration lasts one year", %{conn: conn, tenant: tenant} do
      %{expires_at: expires_at} = create!(conn, tenant, "No date", "records", [])
      assert DateTime.diff(expires_at, DateTime.utc_now(), :day) in 364..365
    end

    test "creates key with expiration", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{
        "name" => "Expiring Key",
        "expires_at" => "2027-12-31T23:59"
      })
      |> render_submit()

      html = render(view)
      assert html =~ "Expiring Key"
      assert html =~ "Dec 31, 2027 at 23:59"
    end

    test "what a key can see decides what it can do", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")
      view |> element("button", "Generate New Key") |> render_click()

      writes =
        ~w(receivables:write receivables:approve journals:create banking:categorize banking:apply_payment finance:write)

      assert offered(view) == Enum.sort(~w(reports:read banking:read proposals:write) ++ writes)

      see(view, "totals")
      assert offered(view) == ~w(finance:activity proposals:write)

      see(view, "send_only")
      assert has_element?(view, "#key-see", "Can’t see your books.")
      assert offered(view) == ["proposals:write"]
      assert has_element?(view, "input[name='scopes[proposals:write]'][checked][disabled]")
    end

    test "every choice makes a working key of the narrowest type", %{conn: conn, tenant: tenant} do
      for {access, chosen, profile, scopes} <- [
            {"records", [], "detailed_agent", ["finance:read"]},
            {"records", ~w(reports:read proposals:write), "detailed_agent",
             ~w(finance:read proposals:write reports:read)},
            {"records", ~w(proposals:write receivables:write receivables:approve), "operator",
             ~w(finance:read proposals:write receivables:approve receivables:write)},
            {"records", ["banking:apply_payment"], "operator",
             ~w(banking:apply_payment banking:read finance:read)},
            {"records", ["finance:write"], "legacy", ~w(finance:read finance:write)},
            {"totals", [], "private_agent", ["reports:summary"]},
            {"totals", ~w(finance:activity proposals:write), "private_agent",
             ~w(finance:activity proposals:write reports:summary)},
            {"send_only", [], "submission", ["proposals:write"]}
          ] do
        name = Enum.join([access | chosen], " ")
        client = create!(conn, tenant, name, access, chosen)
        assert {client.profile, Enum.sort(client.scopes)} == {profile, scopes}
      end
    end

    test "changing any record covers the narrower actions", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")
      view |> element("button", "Generate New Key") |> render_click()
      chosen = %{"receivables:write" => "true", "finance:write" => "true"}
      view |> form("#api-key-form", %{"scopes" => chosen}) |> render_change()

      assert has_element?(view, "input[name='scopes[receivables:write]'][checked][disabled]")
      refute has_element?(view, "input[name='scopes[proposals:write]'][disabled]")

      view |> form("#api-key-form", %{"name" => "Everything"}) |> render_submit()
      assert [%{scopes: scopes}] = ApiClients.list_for_tenant(tenant.id)
      assert Enum.sort(scopes) == ~w(finance:read finance:write)
    end

    test "select all gives a new key everything on the form", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")
      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{"name" => "Everything", "access" => "totals"})
      |> render_change()

      view |> element("#select-all-access") |> render_click()

      assert has_element?(view, "input[name=access][value=records][checked]")
      refute has_element?(view, "#api-key-form input[type=checkbox]:not([checked])")

      view |> form("#api-key-form") |> render_submit()

      assert [%{name: "Everything", scopes: scopes}] = ApiClients.list_for_tenant(tenant.id)

      assert Enum.sort(scopes) ==
               ~w(banking:read finance:read finance:write proposals:write reports:read)
    end

    test "matching deposits brings the bank access it needs", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")
      view |> element("button", "Generate New Key") |> render_click()

      view
      |> form("#api-key-form", %{"scopes" => %{"banking:apply_payment" => "true"}})
      |> render_change()

      assert has_element?(view, "input[name='scopes[banking:read]'][checked][disabled]")
      assert has_element?(view, "#key-see", "needed to match deposits")
    end

    test "a forged grant outside the chosen access is ignored", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> with_target("#api-keys")
      |> render_submit("save_api_key", %{
        "name" => "Forged",
        "access" => "totals",
        "scopes" => %{"finance:write" => "true", "*" => "true"}
      })

      assert [%{scopes: ["reports:summary"]}] = ApiClients.list_for_tenant(tenant.id)
    end

    test "a limited key can lose access but isn't offered more", %{
      conn: conn,
      tenant: tenant
    } do
      client =
        ApiClientsFixtures.api_client_fixture(%{
          tenant: tenant,
          name: "Summaries",
          profile: "private_agent",
          scopes: ["reports:summary", "finance:activity"]
        })

      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{client.id}']")
      |> render_click()

      assert has_element?(
               view,
               "#api-key-form input[name='scopes[finance:activity]'][checked]"
             )

      refute has_element?(view, "#api-key-form input[name='scopes[proposals:write]']")
      refute has_element?(view, "input[name=access][value=records]")
      assert has_element?(view, "#api-key-form", "To add access, create a new key.")
      refute has_element?(view, "#select-all-access")

      # Browsers leave out a cleared checkbox. A forged grant is ignored.
      view
      |> with_target("#api-keys")
      |> render_submit("save_api_key", %{
        "client_id" => client.id,
        "name" => client.name,
        "scopes" => %{"proposals:write" => "true"}
      })

      assert ApiClients.get_api_client(client.id, tenant.id).scopes == ["reports:summary"]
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

    test "shows Access column header", %{conn: conn, tenant: tenant} do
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
      assert html =~ "Access"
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
    test "an older key keeps its grants and can be given more", %{conn: conn, tenant: tenant} do
      %{id: id} =
        ApiClientsFixtures.api_client_fixture(%{
          tenant: tenant,
          name: "Invoice reviewer",
          profile: "legacy",
          scopes: ["proposals:write", "connectors:read"]
        })

      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{id}']")
      |> render_click()

      assert has_element?(view, "#api-key-form input[name='scopes[proposals:write]'][checked]")
      assert has_element?(view, "#api-key-form input[name='scopes[connectors:read]'][checked]")
      # The API would refuse this grant on an older key, so it isn't offered.
      refute has_element?(view, "#api-key-form input[name='scopes[receivables:approve]']")
      assert has_element?(view, "#select-all-access")

      view
      |> form("#api-key-form", %{"scopes" => %{"finance:read" => "true"}})
      |> render_submit()

      assert Enum.sort(ApiClients.get_api_client(id, tenant.id).scopes) ==
               ~w(connectors:read finance:read proposals:write)
    end

    test "an older key can't be left with no access", %{conn: conn, tenant: tenant} do
      client =
        ApiClientsFixtures.api_client_fixture(%{
          tenant: tenant,
          name: "Old",
          profile: "legacy",
          scopes: ["finance:read"]
        })

      {:ok, view, _html} = live(conn, ~p"/settings/api-keys")

      view
      |> element("button[phx-click='edit_api_key'][phx-value-id='#{client.id}']")
      |> render_click()

      view
      |> with_target("#api-keys")
      |> render_submit("save_api_key", %{"client_id" => client.id, "name" => "Still old"})

      assert has_element?(view, "#api-key-error", "Choose at least one thing")
      assert has_element?(view, "#key-name[value='Still old']")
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
        "name" => "Stale Admin Key"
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
        "name" => "Dismiss Test"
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

    test "opens the edit form with pre-populated name and scopes", %{conn: conn, client: client} do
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

      view |> element("button", "Cancel") |> render_click()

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

    test "closes the edit form on cancel", %{conn: conn, client: client} do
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

  defp see(view, access) do
    view |> form("#api-key-form", %{"access" => access}) |> render_change()
  end

  defp offered(view) do
    for "scopes[" <> scope <-
          view
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#api-key-form input[type=checkbox]")
          |> LazyHTML.attribute("name")
          |> Enum.sort(),
        do: String.trim_trailing(scope, "]")
  end

  defp create!(conn, tenant, name, access, chosen) do
    {:ok, view, _html} = live(conn, ~p"/settings/api-keys")
    view |> element("button", "Generate New Key") |> render_click()
    see(view, access)
    scopes = if chosen == [], do: %{}, else: %{"scopes" => Map.new(chosen, &{&1, "true"})}
    view |> form("#api-key-form", Map.put(scopes, "name", name)) |> render_submit()
    Enum.find(ApiClients.list_for_tenant(tenant.id), &(&1.name == name))
  end
end

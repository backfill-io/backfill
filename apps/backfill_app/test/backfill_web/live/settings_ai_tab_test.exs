# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.AiTabTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias BackfillWeb.SettingsLive.AiTab

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    :ok
  end

  describe "AI tab" do
    test "admin can enable, disable and re-enable in-app chat", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/settings/ai")

      for enabled <- [true, false, true] do
        view
        |> form("#assistant-settings", %{
          "assistant" => %{"enabled" => to_string(enabled)}
        })
        |> render_change()

        {:ok, updated} = Backfill.Tenants.get_tenant(tenant.id)
        assert updated.assistant_enabled == enabled

        assert has_element?(
                 view,
                 "#assistant-settings input[type='checkbox']" <>
                   if(enabled, do: "[checked]", else: ":not([checked])")
               )
      end
    end

    test "assistant settings reject missing and non-admin actors", %{
      tenant: tenant,
      user: user,
      tenant_user: tenant_user
    } do
      member_actor = Backfill.Actor.new(user, tenant, %{tenant_user | role: :member})

      for actor <- [nil, member_actor] do
        socket = %Phoenix.LiveView.Socket{
          assigns: %{__changed__: %{}, tenant: tenant, actor: actor}
        }

        assert {:noreply, _socket} =
                 AiTab.handle_event(
                   "toggle_assistant",
                   %{"assistant" => %{"enabled" => "true"}},
                   socket
                 )

        assert_received {:put_flash, :error,
                         "Only an administrator can change assistant settings"}

        {:ok, updated} = Backfill.Tenants.get_tenant(tenant.id)
        refute updated.assistant_enabled
      end
    end

    test "AI tab contains only the in-app chat setting", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/settings/ai")
      assert has_element?(view, "#assistant-settings")
      assert html =~ "Enable in-app chat"
      refute html =~ "AI Assistant Connections"
      refute html =~ "Enable MCP Server"
      refute html =~ "Available Tools"
      refute html =~ "Server URL"
    end
  end
end

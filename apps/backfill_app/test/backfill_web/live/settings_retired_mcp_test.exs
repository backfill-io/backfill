# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsRetiredMcpTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  setup [:register_and_log_in_user]

  test "AI settings retain in-app chat without retired MCP controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/ai")

    assert has_element?(view, "#settings-page")
    assert has_element?(view, "#settings-tab-switcher", "AI")
    assert has_element?(view, "a[href='/settings/ai']")
    assert has_element?(view, "#assistant-settings")
    refute has_element?(view, "form[phx-submit=toggle_mcp]")
  end
end

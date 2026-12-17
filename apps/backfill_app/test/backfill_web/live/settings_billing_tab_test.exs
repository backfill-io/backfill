# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsLive.BillingRetirementTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup :register_and_log_in_user

  test "retired billing path opens general settings", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings/billing?subscribed=1")

    assert has_element?(view, "#settings-page")
    assert has_element?(view, "#digest-settings-form")
    refute has_element?(view, "a[href='/settings/billing']")
    refute has_element?(view, "[phx-click=start_checkout]")
    refute has_element?(view, "[phx-click=open_portal]")
    refute has_element?(view, "#flash-info", "Thanks for subscribing")
  end
end

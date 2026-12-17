# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Plugs.RequireUserAuthTest do
  use BackfillWeb.ConnCase, async: true

  alias BackfillWeb.Plugs.RequireUserAuth

  describe "call/2" do
    test "passes through when current_user is assigned", %{conn: conn} do
      conn =
        conn
        |> init_test_session(%{})
        |> fetch_flash()
        |> assign(:current_user, %{id: "some-user-id"})
        |> RequireUserAuth.call([])

      refute conn.halted
    end

    test "redirects to /log-in when no current_user", %{conn: conn} do
      conn =
        conn
        |> Map.put(:query_string, "type=errors")
        |> Map.put(:request_path, "/inbox")
        |> init_test_session(%{})
        |> fetch_flash()
        |> RequireUserAuth.call([])

      assert conn.halted
      assert redirected_to(conn) == "/log-in"
      assert get_session(conn, :return_to) == "/inbox?type=errors"
    end

    test "does not store oversized return_to paths", %{conn: conn} do
      conn =
        conn
        |> Map.put(:query_string, "bypass=#{String.duplicate("a", 5_000)}")
        |> Map.put(:request_path, "/admin")
        |> init_test_session(%{})
        |> fetch_flash()
        |> RequireUserAuth.call([])

      assert conn.halted
      assert redirected_to(conn) == "/log-in"
      assert get_session(conn, :return_to) == nil
    end

    test "does not set flash on redirect", %{conn: conn} do
      conn =
        conn
        |> init_test_session(%{})
        |> fetch_flash()
        |> RequireUserAuth.call([])

      refute Phoenix.Flash.get(conn.assigns.flash, :error)
    end

    test "does not store return_to for non-GET requests", %{conn: conn} do
      conn =
        conn
        |> Map.put(:method, "POST")
        |> Map.put(:request_path, "/admin/impersonate/user-123")
        |> init_test_session(%{})
        |> fetch_flash()
        |> RequireUserAuth.call([])

      assert conn.halted
      assert redirected_to(conn) == "/log-in"
      assert get_session(conn, :return_to) == nil
    end
  end
end

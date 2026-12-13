# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BrowserHeadersTest do
  use BackfillWeb.ConnCase, async: true

  test "login, payment and documentation pages share the policy with a per-request login nonce",
       %{conn: conn} do
    docs = get(conn, ~p"/docs/api")
    payment = get(conn, ~p"/pay/invalid")
    login = get(conn, ~p"/log-in")

    for page <- [docs, payment, login] do
      assert get_resp_header(page, "x-frame-options") == ["DENY"]
    end

    [policy] = get_resp_header(docs, "content-security-policy")
    assert get_resp_header(payment, "content-security-policy") == [policy]
    assert policy =~ "default-src 'self'"
    assert policy =~ "script-src 'self' https://js.stripe.com"
    assert policy =~ "object-src 'none'"
    assert policy =~ "base-uri 'self'"
    refute policy =~ "'nonce-"
    refute policy =~ ~r/[\r\n]/

    [login_policy] = get_resp_header(login, "content-security-policy")
    nonce = login.assigns.csp_nonce
    assert login_policy =~ "script-src 'self' 'nonce-#{nonce}'"
    assert String.replace(login_policy, " 'nonce-#{nonce}'", "") == policy
    refute get(conn, ~p"/log-in").assigns.csp_nonce == nonce
  end

  test "download responses retain the restricted policy for same-origin previews", %{conn: conn} do
    download = get(conn, ~p"/downloads/csv_exports/missing")
    assert download.status == 422
    assert get_resp_header(download, "x-frame-options") == ["SAMEORIGIN"]

    assert get_resp_header(download, "content-security-policy") ==
             ["default-src 'none'; connect-src 'self'; frame-ancestors 'self'"]
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Operator.SessionControllerTest do
  use BackfillWeb.ConnCase, async: false

  import Backfill.AccountsFixtures
  import Backfill.ApiClientsFixtures
  import ExUnit.CaptureLog

  alias Backfill.Accounts.{Authentication, OperatorSession, TOTP, User, UserToken}
  alias Backfill.Actor
  alias Backfill.Domains.Platform
  alias Backfill.Repo
  alias Backfill.TenantContext
  alias Backfill.TenantsFixtures
  alias Backfill.UserManagement
  alias BackfillWeb.Plugs.{OperatorAuth, RateLimit}

  @session "/v1/operator/session"
  @password "fixture-only operator password"

  setup do
    {user, tenant, membership} = user_with_tenant_fixture(%{role: :member})

    user =
      user
      |> User.password_changeset(%{password: @password, password_confirmation: @password})
      |> Repo.update!()

    # Use a distinct IP for each case, without clearing shared rate limit tables.
    Process.put(
      :operator_test_ip,
      {192, 0, 2, rem(System.unique_integer([:positive, :monotonic]), 254) + 1}
    )

    body = %{"email" => user.email, "password" => @password, "tenant_id" => tenant.id}
    %{user: user, tenant: tenant, membership: membership, body: body}
  end

  test "one human membership, fixed expiry, hashed storage and no browser or client authority",
       ctx do
    {conn, log} = with_log(fn -> login(ctx.body) end)
    assert ["no-store"] = get_resp_header(conn, "cache-control")
    assert %{"object" => "operator_session", "data" => data} = json_response(conn, 201)
    assert data["user_id"] == ctx.user.id
    assert data["tenant_id"] == ctx.tenant.id
    assert "bfo_" <> _ = token = data["token"]
    refute log =~ @password
    refute log =~ token
    refute Authentication.get_user_by_session_token(token)
    assert json_response(get(bearer(token), "/v1/invoices"), 401)["code"] == "unauthorized"

    stored = Repo.get_by!(UserToken, user_id: ctx.user.id)
    assert stored.token == :crypto.hash(:sha256, token)
    assert {:ok, expires, 0} = DateTime.from_iso8601(data["expires_at"])
    assert DateTime.diff(expires, stored.inserted_at) == 600

    request = authorize(bearer(token))
    refute request.halted
    assert request.assigns.current_user.id == ctx.user.id
    assert request.assigns.current_tenant.id == ctx.tenant.id
    assert request.assigns.actor.tenant_user.id == ctx.membership.id
    assert is_nil(request.assigns.actor.api_client_id)
    assert TenantContext.current() == ctx.tenant.id
    send_resp(request, 200, "")
    assert TenantContext.current() == nil

    stored
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(:second), -10, :minute))
    |> Repo.update!()

    assert json_response(authorize(bearer(token)), 401)["code"] == "unauthorized"
  end

  test "native password and explicit JSON company are required, without default fallback", ctx do
    for body <- [
          %{},
          Map.delete(ctx.body, "tenant_id"),
          %{ctx.body | "tenant_id" => "bad-id"},
          %{ctx.body | "email" => "no-such-user@example.com"},
          %{ctx.body | "password" => "wrong"}
        ] do
      assert json_response(login(body), 401)["code"] == "unauthorized"
    end

    query = "?tenant_id=" <> ctx.tenant.id
    assert json_response(login(Map.delete(ctx.body, "tenant_id"), query), 401)
    assert json_response(login(%{ctx.body | "tenant_id" => Ecto.UUID.generate()}), 403)
    assert is_nil(Repo.get_by(UserToken, user_id: ctx.user.id))
  end

  test "a pending invitation does not grant access or get accepted during login", ctx do
    other = TenantsFixtures.tenant_fixture()

    {:ok, pending} =
      Platform.create_tenant_user(
        %{
          tenant_id: other.id,
          invited_email: ctx.user.email,
          role: :member,
          invite_status: :pending
        },
        tenant: other.id
      )

    assert json_response(login(%{ctx.body | "tenant_id" => other.id}), 403)

    assert {:ok, %{invite_status: :pending}} =
             Platform.get_tenant_user(pending.id, tenant: other.id)

    assert is_nil(Repo.get_by(UserToken, user_id: ctx.user.id))
  end

  test "TOTP is required, consumed once, and never returned or logged", ctx do
    secret = enable_totp(ctx.user)
    code = TOTP.code(secret, div(System.system_time(:second), 30))
    body = Map.put(ctx.body, "code", code)
    assert json_response(login(ctx.body), 401)["code"] == "mfa_required"
    assert json_response(login(%{body | "code" => "wrong"}), 401)["code"] == "unauthorized"
    assert is_nil(Repo.get_by(UserToken, user_id: ctx.user.id))
    {conn, log} = with_log(fn -> login(body) end)
    assert json_response(conn, 201)["data"]["token"]
    refute log =~ code
    refute Map.has_key?(json_response(conn, 201)["data"], "code")
    assert json_response(login(body), 401)["code"] == "unauthorized"
  end

  test "browser cookies, browser tokens and API keys cannot act as a reviewer", ctx do
    browser = Authentication.generate_session_token(ctx.user)
    client = api_client_fixture(%{tenant: ctx.tenant, scopes: ["*", "proposals:write"]})

    for conn <- [
          init_test_session(build_conn(), %{user_token: browser}),
          bearer(browser),
          bearer(client.token),
          bearer("bfo_" <> browser)
        ] do
      assert json_response(authorize(conn), 401)["code"] == "unauthorized"
    end

    assert json_response(delete(bearer(client.token), @session), 401)
    assert Authentication.get_user_by_session_token(browser).id == ctx.user.id
  end

  test "role changes are applied on the next request and logout still works", ctx do
    token = issue(ctx.body)
    {:ok, _} = UserManagement.update_user_role(ctx.membership, :viewer, actor: Actor.system())
    assert json_response(authorize(bearer(token)), 401)["code"] == "unauthorized"
    assert json_response(login(ctx.body), 403)["code"] == "forbidden"
    assert json_response(delete(bearer(token), @session), 200)["data"]["revoked"]
    assert {:error, :unauthorized} = OperatorSession.authenticate(token)
  end

  test "account deactivation or enabling MFA stops earlier access", ctx do
    token = issue(ctx.body)
    enable_totp(ctx.user)
    assert json_response(authorize(bearer(token)), 401)
    ctx.user |> Ecto.Changeset.change(deactivated_at: DateTime.utc_now()) |> Repo.update!()
    assert json_response(login(ctx.body), 401)["code"] == "unauthorized"
    assert json_response(authorize(bearer(token)), 403)
  end

  test "rotating MFA permanently revokes review sessions across both changes", ctx do
    browser = Authentication.generate_session_token(ctx.user)
    secret = enable_totp(ctx.user)
    step = div(System.system_time(:second), 30)
    token = issue(Map.put(ctx.body, "code", TOTP.code(secret, step)))
    assert {:ok, _} = OperatorSession.authenticate(token)

    assert {:ok, user} = TOTP.disable(ctx.user, TOTP.code(secret, step + 1))
    assert {:error, :unauthorized} = OperatorSession.authenticate(token)
    interim = issue(ctx.body)

    replacement = TOTP.generate_secret()
    code = TOTP.code(replacement, div(System.system_time(:second), 30))
    recent = %{user | authenticated_at: DateTime.utc_now(:second)}
    assert {:ok, _} = TOTP.enable(recent, replacement, code)
    assert {:error, :unauthorized} = OperatorSession.authenticate(token)
    assert {:error, :unauthorized} = OperatorSession.authenticate(interim)
    assert Authentication.get_user_by_session_token(browser).id == ctx.user.id
  end

  test "changing MFA status cannot revive a previous session", ctx do
    token = issue(ctx.body)
    assert {:ok, user} = Backfill.Accounts.update_user_totp_status(ctx.user, true)
    assert {:ok, _} = Backfill.Accounts.update_user_totp_status(user, false)
    assert {:error, :unauthorized} = OperatorSession.authenticate(token)
  end

  test "logout is idempotent and native session revocation reaches all remaining tokens", ctx do
    token = issue(ctx.body)
    second = issue(ctx.body)
    browser = Authentication.generate_session_token(ctx.user)

    for _ <- 1..2 do
      logout = delete(bearer(token), @session)
      assert ["no-store"] = get_resp_header(logout, "cache-control")
      assert json_response(logout, 200)["data"]["revoked"] == true
    end

    assert {:error, :unauthorized} = OperatorSession.authenticate(token)
    assert {:ok, _} = OperatorSession.authenticate(second)
    assert Authentication.get_user_by_session_token(browser).id == ctx.user.id
    assert :ok = Authentication.revoke_user_sessions(ctx.user)
    assert {:error, :unauthorized} = OperatorSession.authenticate(second)
  end

  test "operator sign-in shares the native account and MFA limits", ctx do
    enable_totp(ctx.user)
    for _ <- 1..5, do: RateLimit.check({:mfa, ctx.user.id}, 5, 300_000)
    denied = login(Map.put(ctx.body, "code", "123456"))
    assert json_response(denied, 429)["code"] == "rate_limited"
    assert ["300"] = get_resp_header(denied, "retry-after")

    key = {:native_auth_email, :crypto.hash(:sha256, String.downcase(ctx.user.email))}
    for _ <- 1..10, do: RateLimit.check(key, 10, 300_000)
    assert json_response(login(%{ctx.body | "email" => String.upcase(ctx.user.email)}), 429)
  end

  defp enable_totp(user) do
    secret = TOTP.generate_secret()
    user |> Ecto.Changeset.change(totp_enabled: true, totp_secret: secret) |> Repo.update!()
    secret
  end

  defp issue(body), do: json_response(login(body), 201)["data"]["token"]

  defp login(body, query \\ "") do
    build_conn()
    |> Map.put(:remote_ip, Process.get(:operator_test_ip))
    |> put_req_header("content-type", "application/json")
    |> post(@session <> query, Jason.encode!(body))
  end

  defp bearer(token), do: put_req_header(build_conn(), "authorization", "Bearer " <> token)
  defp authorize(conn), do: OperatorAuth.call(conn, OperatorAuth.init([]))
end

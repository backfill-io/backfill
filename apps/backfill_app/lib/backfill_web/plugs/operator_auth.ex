# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Plugs.OperatorAuth do
  @moduledoc """
  Authenticates only proposal review sessions. Browser cookies, API clients,
  query parameters and request bodies never select an operator or company.
  """

  use Plug.Builder
  import Phoenix.Controller, only: [json: 2]

  alias Backfill.Accounts.OperatorSession
  alias Backfill.TenantContext
  alias BackfillWeb.Api.ResponseHelpers
  alias BackfillWeb.Plugs.RateLimit

  plug(:no_store)
  plug(RateLimit, max: 120, window_ms: 60_000, bucket: "operator:review", pool: :api_pre_auth)
  plug(:authenticate)

  defp no_store(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")

  defp authenticate(conn, _opts) do
    case OperatorSession.authenticate(bearer(conn)) do
      {:ok, actor} ->
        TenantContext.put(actor.tenant.id)

        conn
        |> assign(:actor, actor)
        |> assign(:current_user, actor.user)
        |> assign(:current_tenant, actor.tenant)
        |> register_before_send(fn conn ->
          TenantContext.clear()
          conn
        end)

      {:error, reason} ->
        deny(conn, reason)
    end
  end

  def bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> token
      _ -> nil
    end
  end

  def deny(conn, :forbidden),
    do: respond(conn, :forbidden, "forbidden", "Proposal review access denied.")

  def deny(conn, :mfa_required),
    do: respond(conn, :unauthorized, "mfa_required", "Enter your authenticator code.")

  def deny(conn, :rate_limited) do
    conn
    |> put_resp_header("retry-after", "300")
    |> respond(:too_many_requests, "rate_limited", "Too many attempts. Please try again later.")
  end

  def deny(conn, _), do: respond(conn, :unauthorized, "unauthorized", "Unauthorized")

  defp respond(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(
      ResponseHelpers.with_request_id(conn, %{status: "error", code: code, message: message})
    )
    |> halt()
  end
end

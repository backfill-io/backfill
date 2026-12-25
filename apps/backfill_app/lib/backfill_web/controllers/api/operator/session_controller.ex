# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Operator.SessionController do
  @moduledoc "Issues and revokes short-lived human proposal review credentials."
  use BackfillWeb, :controller

  alias Backfill.Accounts.OperatorSession
  alias BackfillWeb.Plugs.{OperatorAuth, RateLimit}
  alias Plug.Conn.Utils

  plug(:no_store)
  plug(RateLimit, [max: 10, window_ms: 60_000, bucket: "operator:login"] when action == :create)
  plug(RateLimit, [max: 120, window_ms: 60_000, bucket: "operator:logout"] when action == :delete)

  defp no_store(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")

  def create(conn, _params) do
    with [] <- get_req_header(conn, "authorization"),
         [type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Utils.media_type(type),
         %{"email" => email} when is_binary(email) and byte_size(email) in 1..640 <-
           conn.body_params,
         :ok <- limit_email(email),
         {:ok, session} <- OperatorSession.create(conn.body_params, &limit_mfa/1) do
      conn |> put_status(:created) |> json(%{object: "operator_session", data: session})
    else
      {:error, reason} -> OperatorAuth.deny(conn, reason)
      _ -> OperatorAuth.deny(conn, :unauthorized)
    end
  end

  def delete(conn, _params) do
    case OperatorSession.revoke(OperatorAuth.bearer(conn)) do
      :ok -> json(conn, %{object: "operator_session", data: %{revoked: true}})
      {:error, reason} -> OperatorAuth.deny(conn, reason)
    end
  end

  # Share the browser's account and MFA counters across both login surfaces.
  defp limit_email(email) do
    hash = :crypto.hash(:sha256, email |> String.trim() |> String.downcase())
    RateLimit.check({:native_auth_email, hash}, 10, 5 * 60_000)
  end

  defp limit_mfa(user_id), do: RateLimit.check({:mfa, user_id}, 5, 5 * 60_000)
end

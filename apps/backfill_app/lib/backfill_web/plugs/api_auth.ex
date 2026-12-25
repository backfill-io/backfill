# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Plugs.ApiAuth do
  @moduledoc """
  Verifies inbound API requests using Bearer token authentication and assigns the current tenant.
  """
  import Plug.Conn
  alias Backfill.ApiClients
  alias Backfill.TenantContext
  alias BackfillWeb.Api.ResponseHelpers

  def init(opts), do: opts

  def call(conn, _opts) do
    conn =
      if conn.private[:api_surface] in [:summary, :access, :proposal] do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("x-request-id", Plug.RequestId.generate())
      else
        conn
      end

    with {:ok, token} <- fetch_bearer_token(conn),
         %{} = client <- ApiClients.get_by_token(token),
         true <- ApiClients.Profile.allows?(client.profile, conn.private[:api_surface]) do
      TenantContext.put(client.tenant_id)

      actor =
        Backfill.Actor.for_api_client(client.tenant,
          scopes: client.scopes || [],
          api_client_id: client.id,
          api_client_name: client.name
        )

      conn
      |> assign(:api_client, client)
      |> assign(:current_tenant, client.tenant)
      |> assign(:actor, actor)
      |> register_before_send(fn conn ->
        TenantContext.clear()
        conn
      end)
    else
      false ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          :forbidden,
          Jason.encode!(%{status: "error", code: "forbidden", message: "Forbidden"})
        )
        |> halt()

      _ ->
        unauthorized(conn)
    end
  end

  defp fetch_bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when byte_size(token) > 0 -> {:ok, token}
      _ -> {:error, :missing_token}
    end
  end

  defp unauthorized(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      :unauthorized,
      Jason.encode!(
        ResponseHelpers.with_request_id(conn, %{
          status: "error",
          message: "Unauthorized",
          code: "unauthorized"
        })
      )
    )
    |> halt()
  end
end

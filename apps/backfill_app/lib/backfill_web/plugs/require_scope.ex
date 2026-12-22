# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Plugs.RequireScope do
  @moduledoc """
  Route-level plug that requires the authenticated API client to have a specific scope.

  Returns 403 Forbidden (not 401) — the client is authenticated but lacks the required scope.

  ## Usage

      plug BackfillWeb.Plugs.RequireScope, scope: "finance:write"

  Scope matching honors wildcards (`*`, `domain:*`) via `Backfill.Permissions`,
  so a token granted `finance:*` or `*` satisfies `finance:write`. This keeps the
  plug consistent with the rest of the authorization system (e.g. the bank-feeds
  controller and resource policies), which all match through `Permissions`.

  Use `explicit_scope:` when only an exact grant on the credential is valid.
  """
  import Plug.Conn

  alias Backfill.Permissions
  alias BackfillWeb.Api.ResponseHelpers

  def init(explicit_scope: scope), do: {:explicit, scope}
  def init(opts), do: Keyword.get(opts, :scopes) || Keyword.fetch!(opts, :scope)

  def allowed?(conn, required_scope) do
    actor = conn.assigns[:actor]

    actor_allowed?(actor, required_scope)
  end

  def call(conn, required_scope) do
    if allowed?(conn, required_scope) do
      conn
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        :forbidden,
        Jason.encode!(
          ResponseHelpers.with_request_id(conn, %{
            status: "error",
            code: "forbidden",
            message: forbidden_message(required_scope)
          })
        )
      )
      |> halt()
    end
  end

  defp actor_allowed?(nil, _required_scope), do: false
  defp actor_allowed?(actor, {:explicit, scope}), do: scope in (actor.scopes || [])

  defp actor_allowed?(actor, required_scope) do
    scopes = (actor.scopes || []) ++ Permissions.get_effective_permissions(actor)
    scope_allowed?(scopes, required_scope)
  end

  defp scope_allowed?(scopes, required_scopes) when is_list(required_scopes) do
    Enum.any?(required_scopes, &Permissions.permission_matches?(scopes, &1))
  end

  defp scope_allowed?(scopes, required_scope) do
    Permissions.permission_matches?(scopes, required_scope)
  end

  defp forbidden_message({:explicit, scope}), do: forbidden_message(scope)

  defp forbidden_message(required_scopes) when is_list(required_scopes) do
    "This endpoint requires one of these scopes: #{Enum.join(required_scopes, ", ")}"
  end

  defp forbidden_message(required_scope) do
    "This endpoint requires the '#{required_scope}' scope"
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BrowserApi do
  @moduledoc "Short-lived, membership-checked tokens for browser API requests on the instance origin."

  import Plug.Conn

  alias Backfill.{Accounts, Actor, TokenSalts}
  alias Backfill.Accounts.Authentication

  @max_age 60 * 60
  @impersonation_max_age 15 * 60

  @doc """
  Returns the base URL for the public API host.
  """
  def base_url, do: BackfillWeb.Endpoint.url()

  @doc """
  Signs a short-lived token for app UI calls to browser API endpoints.
  """
  def sign(user, tenant, tenant_user, session_token, impersonation_token \\ nil)

  def sign(
        %{id: user_id, deactivated_at: nil},
        %{id: tenant_id},
        %{id: membership_id, user_id: user_id, tenant_id: tenant_id, invite_status: :accepted},
        session_token,
        impersonation_token
      )
      when is_binary(session_token) and session_token != "" do
    # Encrypt the native session binding so the browser token does not disclose
    # the HttpOnly session credential in its client-readable payload.
    Phoenix.Token.encrypt(BackfillWeb.Endpoint, token_salt(), %{
      "user_id" => user_id,
      "tenant_id" => tenant_id,
      "tenant_user_id" => membership_id,
      "session_token" => session_token,
      "impersonation_token" => impersonation_token
    })
  end

  def sign(_user, _tenant, _tenant_user, _session_token, _impersonation_token), do: nil

  @doc """
  Verifies a browser API token and returns user, tenant, tenant_user, and actor.
  """
  def verify(token) when is_binary(token) do
    case Phoenix.Token.decrypt(BackfillWeb.Endpoint, token_salt(), token, max_age: @max_age) do
      {:ok,
       %{
         "user_id" => user_id,
         "tenant_id" => tenant_id,
         "tenant_user_id" => tenant_user_id,
         "session_token" => session_token
       } = claims} ->
        session_context(
          user_id,
          tenant_id,
          tenant_user_id,
          session_token,
          claims["impersonation_token"]
        )

      _ ->
        :error
    end
  end

  def verify(_token), do: :error

  @doc "Refreshes a mounted browser actor against its native session and original impersonation grant."
  def refresh_actor(
        %Actor{
          user: %{id: user_id},
          tenant: %{id: tenant_id},
          tenant_user: %{id: membership_id},
          ip_address: ip
        },
        session_token,
        impersonation_token
      )
      when is_binary(session_token) do
    case session_context(user_id, tenant_id, membership_id, session_token, impersonation_token) do
      {:ok, %{actor: actor}} -> {:ok, %{actor | ip_address: ip}}
      :error -> {:error, :forbidden}
    end
  end

  def refresh_actor(_actor, _session_token, _impersonation_token), do: {:error, :forbidden}

  defp session_context(user_id, tenant_id, tenant_user_id, session_token, impersonation_token) do
    with %{deactivated_at: nil} = session_user <-
           Authentication.get_user_by_session_token(session_token),
         {:ok, user, impersonator} <-
           resolve_user(session_user, user_id, tenant_id, impersonation_token),
         {:ok, tenant_user} <- Accounts.get_tenant_user_for_user_and_tenant(user_id, tenant_id),
         true <- tenant_user.id == tenant_user_id,
         true <- tenant_user.invite_status == :accepted,
         true <- tenant_user.tenant_id == tenant_id,
         tenant when not is_nil(tenant) <- tenant_user.tenant do
      {:ok,
       %{
         user: user,
         tenant: tenant,
         tenant_user: tenant_user,
         actor: Actor.new(user, tenant, tenant_user, impersonator: impersonator)
       }}
    else
      _ -> :error
    end
  end

  defp resolve_user(%{id: user_id} = user, user_id, _tenant_id, nil),
    do: {:ok, user, nil}

  defp resolve_user(%{id: admin_id, is_system_admin: true} = admin, user_id, tenant_id, token)
       when is_binary(token) do
    # Recheck the original signed grant so minting a browser token never extends
    # impersonation beyond its own expiry or a loss of system administration.
    with {:ok, %{admin_id: ^admin_id, target_id: ^user_id, tenant_id: ^tenant_id}} <-
           Phoenix.Token.verify(BackfillWeb.Endpoint, TokenSalts.salt!(:impersonation), token,
             max_age: @impersonation_max_age
           ),
         %{deactivated_at: nil} = user <- Accounts.get_user(user_id) do
      {:ok, user, admin}
    else
      _ -> :error
    end
  end

  defp resolve_user(_session_user, _user_id, _tenant_id, _token), do: :error

  @doc """
  Fetches and verifies the browser API token from request headers.
  """
  def verify_conn(conn) do
    conn
    |> get_req_header("x-backfill-browser-api-token")
    |> case do
      [token | _] -> verify(token)
      _ -> :error
    end
  end

  defp token_salt, do: TokenSalts.salt!(:browser_api)
end

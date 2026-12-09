# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.UserAuthHooks do
  @moduledoc """
  LiveView on_mount hooks for native authentication.

  Provides authentication hooks that can be used in live_session definitions
  to require or optionally mount authenticated users.

  ## Usage

      live_session :authenticated,
        on_mount: [{BackfillWeb.Live.UserAuthHooks, :require_auth}] do

        live "/dashboard", DashboardLive, :index
      end

      live_session :public,
        on_mount: [{BackfillWeb.Live.UserAuthHooks, :mount_user}] do

        live "/", HomeLive, :index
      end
  """
  import Phoenix.LiveView
  import Phoenix.Component

  alias Backfill.Actor
  alias Backfill.TokenSalts
  alias BackfillWeb.AuthReturnTo
  alias BackfillWeb.BrowserApi
  alias BackfillWeb.Plugs.UserAuth
  alias BackfillWeb.TenantResolver

  require Logger

  @doc """
  LiveView on_mount callback for native authentication.

  Supported actions:
  - `:require_auth` - Requires authentication. Redirects to login if not authenticated.
  - `:mount_user` - Optionally mounts the user. Does not redirect if not authenticated.
  - `:redirect_if_authenticated` - Redirects to dashboard if already authenticated.
  """
  def on_mount(action, params, session, socket)

  def on_mount(:require_auth, _params, session, socket) do
    case authenticate_session(session) do
      {:ok, user, tenant, tenant_user, session_token} ->
        socket =
          maybe_apply_impersonation(socket, session, user, tenant, tenant_user, session_token)

        # Subscribe to deactivation events for the authenticated user
        if connected?(socket) do
          [user.id, socket.assigns.current_user.id]
          |> Enum.uniq()
          |> Enum.each(&Phoenix.PubSub.subscribe(Backfill.PubSub, "user:#{&1}"))
        end

        socket =
          attach_hook(socket, :session_invalidation, :handle_info, fn
            {:user_deactivated, _user_id}, socket ->
              {:halt,
               socket
               |> put_flash(:error, "Your account has been deactivated.")
               |> redirect(to: "/log-in")}

            {:force_logout, _user_id}, socket ->
              {:halt,
               socket
               |> put_flash(:info, "Your session has been invalidated. Please log in again.")
               |> redirect(to: "/log-in")}

            _msg, socket ->
              {:cont, socket}
          end)

        {:cont, socket}

      :error ->
        socket =
          socket
          |> redirect(to: AuthReturnTo.login_path(session["return_to"]))

        {:halt, socket}
    end
  end

  def on_mount(:mount_user, _params, session, socket) do
    case authenticate_session(session) do
      {:ok, user, tenant, tenant_user, session_token} ->
        # Create actor for Ash authorization
        ip = extract_client_ip(socket)
        actor = %{Actor.new(user, tenant, tenant_user) | ip_address: ip}

        Sentry.Context.set_user_context(%{id: user.id})
        Logger.metadata(user_id: user.id)

        socket =
          socket
          |> assign(:current_user, user)
          |> assign(:current_tenant, tenant)
          |> assign(:current_tenant_user, tenant_user)
          |> assign(:user_token, session_token)
          |> assign(:impersonation_token, nil)
          |> assign(:actor, actor)
          |> assign(:is_admin, tenant_user && tenant_user.role == :admin)

        {:cont, socket}

      :error ->
        socket =
          socket
          |> assign(:current_user, nil)
          |> assign(:current_tenant, nil)
          |> assign(:current_tenant_user, nil)
          |> assign(:user_token, nil)
          |> assign(:impersonation_token, nil)
          |> assign(:actor, nil)
          |> assign(:is_admin, false)

        {:cont, socket}
    end
  end

  def on_mount(:redirect_if_authenticated, params, session, socket) do
    case authenticate_session(session) do
      {:ok, _user, _tenant, _tenant_user, _session_token} ->
        socket =
          socket
          |> redirect(
            to:
              AuthReturnTo.safe_path(params["return_to"]) ||
                AuthReturnTo.safe_path(session["return_to"]) || "/dashboard"
          )

        {:halt, socket}

      :error ->
        {:cont, socket}
    end
  end

  @doc "Runs a LiveView or component event with the current session and tenant membership."
  def with_fresh_actor(socket, handle_event) do
    assigns = socket.assigns

    case BrowserApi.refresh_actor(
           assigns[:actor],
           assigns[:user_token],
           assigns[:impersonation_token]
         ) do
      {:ok, actor} ->
        handle_event.(assign(socket, :actor, actor))

      {:error, :forbidden} ->
        {:noreply,
         socket
         |> put_flash(:error, "Your access has changed. Please sign in again.")
         |> redirect(to: "/log-in")}
    end
  end

  # Private helpers

  # Checks session for a signed impersonation token and swaps user context if valid.
  # The token is cryptographically signed and has a 15-minute TTL.
  # The real admin user is stored as :real_user for the admin auth hook.
  defp maybe_apply_impersonation(
         socket,
         session,
         real_user,
         real_tenant,
         real_tenant_user,
         session_token
       ) do
    with {:ok, %{admin_id: admin_id, target_id: target_id, tenant_id: tenant_id}}
         when admin_id == real_user.id and real_user.is_system_admin and is_binary(tenant_id) <-
           verify_impersonation_token(session),
         {:ok, imp_user, imp_tenant, imp_tenant_user} <-
           TenantResolver.impersonation_context(target_id, tenant_id) do
      ip = extract_client_ip(socket)

      actor = %{
        Actor.new(imp_user, imp_tenant, imp_tenant_user, impersonator: real_user)
        | ip_address: ip
      }

      Sentry.Context.set_user_context(%{id: imp_user.id})
      Logger.metadata(user_id: imp_user.id)

      socket
      |> assign(:current_user, imp_user)
      |> assign(:current_tenant, imp_tenant)
      |> assign(:current_tenant_user, imp_tenant_user)
      |> assign(:user_token, session_token)
      |> assign(:impersonation_token, session["impersonation_token"])
      |> assign(:actor, actor)
      |> assign(:is_admin, imp_tenant_user && imp_tenant_user.role == :admin)
      |> assign(:real_user, real_user)
      |> assign(:impersonating_as, %{user: imp_user, admin_id: admin_id})
    else
      _ -> assign_normal_auth(socket, real_user, real_tenant, real_tenant_user, session_token)
    end
  end

  @impersonation_max_age 15 * 60

  defp verify_impersonation_token(session) do
    case session["impersonation_token"] do
      nil ->
        {:error, :no_token}

      token ->
        Phoenix.Token.verify(BackfillWeb.Endpoint, TokenSalts.salt!(:impersonation), token,
          max_age: @impersonation_max_age
        )
    end
  end

  defp assign_normal_auth(socket, user, tenant, tenant_user, session_token) do
    ip = extract_client_ip(socket)
    actor = %{Actor.new(user, tenant, tenant_user) | ip_address: ip}

    Sentry.Context.set_user_context(%{id: user.id})
    Logger.metadata(user_id: user.id)

    socket
    |> assign(:current_user, user)
    |> assign(:current_tenant, tenant)
    |> assign(:current_tenant_user, tenant_user)
    |> assign(:user_token, session_token)
    |> assign(:impersonation_token, nil)
    |> assign(:actor, actor)
    |> assign(:is_admin, tenant_user && tenant_user.role == :admin)
    |> assign(:real_user, nil)
    |> assign(:impersonating_as, nil)
  end

  defp extract_client_ip(socket) do
    if connected?(socket) do
      case get_connect_info(socket, :peer_data) do
        %{address: ip_tuple} -> ip_tuple |> :inet.ntoa() |> to_string()
        _ -> nil
      end
    else
      nil
    end
  end

  defp authenticate_session(session), do: UserAuth.authenticate_session(session)
end

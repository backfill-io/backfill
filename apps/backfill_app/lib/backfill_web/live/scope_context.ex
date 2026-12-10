# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.ScopeContext do
  @moduledoc """
  LiveView on_mount hook for managing company context.

  Native authentication selects an accepted company membership for the user.
  Switching companies updates the selected tenant in the native session.
  """

  import Phoenix.Component
  import Phoenix.LiveView

  alias Backfill.Accounts
  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Notifications
  alias Backfill.Finance.BankAccountService
  alias Backfill.NavCounts
  alias Backfill.Repo
  alias Backfill.Resources.Tenant
  alias BackfillWeb.TenantResolver

  # Sticky LiveViews rendered via live_render that should skip scope injection
  @non_routed_views [
    BackfillWeb.CommandPaletteLive,
    BackfillWeb.UploadPanelLive,
    BackfillWeb.ChatPanelLive
  ]

  @doc """
  Injects company context into the LiveView socket.

  The company comes from the authenticated user's selected tenant.
  """
  def on_mount(:inject_scope, _params, _session, socket) do
    cond do
      socket.view in @non_routed_views ->
        {:cont, socket}

      TenantResolver.single_tenant_mode?() ->
        handle_single_tenant_mount(socket)

      true ->
        handle_multi_tenant_mount(socket)
    end
  end

  defp handle_single_tenant_mount(socket) do
    primary_id = TenantResolver.primary_tenant_id()

    case {socket.assigns[:current_tenant], socket.assigns[:actor]} do
      {%Tenant{id: ^primary_id} = company,
       %Actor{
         tenant: %{id: ^primary_id},
         user: %{id: user_id},
         tenant_user: %{tenant_id: ^primary_id, user_id: user_id, invite_status: :accepted}
       }} ->
        {:cont, assign_scope(socket, company)}

      _ ->
        {:halt, redirect(socket, to: "/log-in")}
    end
  end

  defp handle_multi_tenant_mount(socket) do
    # SECURITY: Get company from authenticated user
    # Users can only access their own company
    company =
      case socket.assigns[:current_tenant] do
        %Tenant{} = tenant -> tenant
        _ -> nil
      end

    {:cont, assign_scope(socket, company)}
  end

  defp assign_scope(socket, company) do
    socket =
      socket
      |> assign(:selected_tenant, company)
      |> assign(:user_tenants, [])
      |> assign_nav_counts(nil)
      |> attach_notification_hook()

    if connected?(socket) do
      if company, do: send(self(), {:load_shell_navigation, company.id})

      socket
      |> assign(
        :user_tenants,
        if(TenantResolver.single_tenant_mode?(),
          do: [],
          else: load_user_tenants(socket.assigns[:current_user])
        )
      )
      |> attach_hook(:shell_navigation, :handle_info, fn
        {:load_shell_navigation, tenant_id}, socket ->
          {:halt, assign_nav_counts(socket, tenant_id)}

        _message, socket ->
          {:cont, socket}
      end)
    else
      socket
    end
  end

  defp load_user_tenants(nil), do: []

  defp load_user_tenants(user) do
    case Accounts.list_tenant_users_for_user(user.id) do
      {:ok, tenant_users} ->
        Enum.sort_by(tenant_users, fn tu ->
          ((tu.tenant && tu.tenant.name) || "") |> String.downcase()
        end)

      _ ->
        []
    end
  end

  # Assign navigation counts for a company
  defp assign_nav_counts(socket, nil) do
    socket
    |> assign(:open_inbox_count, 0)
    |> assign(:unread_notification_count, 0)
    |> assign(:notifications, [])
    |> assign(:bank_accounts, [])
    |> assign(:unlinked_gl_accounts, [])
  end

  defp assign_nav_counts(socket, tenant_id) do
    user_id = socket.assigns[:current_user] && socket.assigns.current_user.id
    actor = socket.assigns[:actor]

    assign_async(socket, :shell_navigation, fn ->
      navigation =
        Repo.with_tenant(tenant_id, fn ->
          {bank_accounts, manual_accounts} = load_banking_navigation(tenant_id, actor)

          Map.merge(NavCounts.badges(tenant_id, user_id), %{
            notifications: load_recent_notifications(tenant_id, user_id, actor),
            bank_accounts: bank_accounts,
            unlinked_gl_accounts: manual_accounts
          })
        end)

      {:ok, %{shell_navigation: navigation}}
    end)
  end

  defp load_banking_navigation(tenant_id, actor) do
    case Banking.list_bank_accounts(tenant: tenant_id, actor: actor) do
      {:ok, accounts} ->
        active =
          accounts
          |> Enum.filter(&(&1.status == :active))
          |> Enum.sort_by(&String.downcase(&1.name || &1.institution_name || ""))

        {active, load_nav_gl_accounts(tenant_id, accounts, actor)}

      {:error, _reason} ->
        {[], []}
    end
  end

  defp load_nav_gl_accounts(tenant_id, bank_accounts, actor) do
    case BankAccountService.list_unlinked_gl_accounts(tenant_id, bank_accounts, actor: actor) do
      {:ok, accounts} -> accounts
      {:error, _reason} -> []
    end
  end

  defp load_recent_notifications(_tenant_id, nil, _actor), do: []

  defp load_recent_notifications(tenant_id, user_id, actor) do
    case Notifications.list_recent_notifications(user_id, 10, tenant: tenant_id, actor: actor) do
      {:ok, notifications} -> notifications
      _ -> []
    end
  end

  defp attach_notification_hook(socket) do
    attach_hook(socket, :notification_read, :handle_event, fn
      "mark_notification_read", %{"id" => id}, socket ->
        {:halt, open_notification(socket, id)}

      _event, _params, socket ->
        {:cont, socket}
    end)
  end

  defp open_notification(socket, id) do
    user_id = socket.assigns.current_user.id

    tenant_id = socket.assigns.selected_tenant.id
    notifications = load_recent_notifications(tenant_id, user_id, socket.assigns[:actor])

    with %{user_id: ^user_id} = notification <- Enum.find(notifications, &(&1.id == id)),
         {:ok, notification} <-
           Notifications.mark_notification_read(notification,
             tenant: socket.assigns.selected_tenant.id,
             actor: socket.assigns[:actor]
           ) do
      case notification.link do
        link when is_binary(link) and link != "" -> push_navigate(socket, to: link)
        _ -> assign_nav_counts(socket, tenant_id)
      end
    else
      _ -> put_flash(socket, :error, "Notification could not be opened")
    end
  end
end

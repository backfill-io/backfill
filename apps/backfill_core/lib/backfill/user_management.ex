# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.UserManagement do
  @moduledoc """
  User management context for tenant team administration.

  Provides high-level functions for managing team members including:
  - Inviting new users by email
  - Removing users from tenants
  - Updating user roles

  All operations use local memberships and native authentication. Mutations require
  a current tenant admin actor. Trusted internal callers must pass `Actor.system()`
  explicitly; omitting an actor never grants mutation authority.

  ## Guards

  - Can't remove yourself from a tenant
  - Can't remove the sole admin
  - Can't demote the sole admin
  """

  require Logger
  require Ash.Query

  alias Backfill.Accounts
  alias Backfill.Accounts.Authentication
  alias Backfill.Accounts.User
  alias Backfill.Actor
  alias Backfill.Domains.Platform
  alias Backfill.Repo
  alias Backfill.Resources.TenantUser

  @doc """
  Invites a new user to join a tenant.

  Creates a pending TenantUser record and sends an invitation email.

  ## Options

    - `:role` - The role to assign (`:admin` or `:member`). Defaults to `:member`.
    - `:invite_redirect_url` - URL to redirect to after accepting the invite.
    - `:notify_inviter?` - Whether to create an in-app confirmation notification.
      Defaults to `true`.

  ## Returns

    - `{:ok, tenant_user}` - The pending TenantUser record
    - `{:error, :already_member}` - User is already a member of this tenant
    - `{:error, reason}` - Other errors

  ## Examples

      iex> invite_user(tenant, "new@example.com", role: :admin, actor: current_actor)
      {:ok, %TenantUser{invite_status: :pending}}
  """
  @spec invite_user(map(), String.t(), keyword()) ::
          {:ok, TenantUser.t()} | {:error, atom()} | {:error, atom(), map()}
  def invite_user(tenant, email, opts \\ []) do
    role = Keyword.get(opts, :role, :member)
    invite_redirect_url = opts[:invite_redirect_url]
    notify_inviter? = Keyword.get(opts, :notify_inviter?, true)
    inviter_user_id = extract_user_id(opts[:actor])
    ash_opts = ash_opts_for_tenant(tenant.id, opts)

    with_tenant_admin(tenant.id, opts[:actor], fn ->
      with {:ok, :no_existing} <- check_existing_membership(tenant, email, ash_opts),
           {:ok, tenant_user} <-
             do_invite_user(tenant, email, role, invite_redirect_url, inviter_user_id, ash_opts) do
        notify_inviter? && notify_invite_sent(tenant.id, email, inviter_user_id)
        {:ok, tenant_user}
      end
    end)
  end

  defp check_existing_membership(tenant, email, ash_opts) do
    # Check for existing user with this email
    case Accounts.get_user_by_email(email) do
      nil ->
        # No user exists, also check for pending invites
        check_pending_invite(tenant.id, email, ash_opts)

      user ->
        # User exists, check if already a member
        case Accounts.get_tenant_user_for_user_and_tenant(user.id, tenant.id) do
          {:ok, _tenant_user} ->
            {:error, :already_member}

          _ ->
            check_pending_invite(tenant.id, email, ash_opts)
        end
    end
  end

  defp check_pending_invite(tenant_id, email, ash_opts) do
    case TenantUser
         |> Ash.Query.for_read(:pending_for_email, %{email: email})
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.read_one(ash_opts) do
      {:ok, nil} -> {:ok, :no_existing}
      {:ok, _pending} -> {:error, :invite_pending}
      {:error, _} -> {:ok, :no_existing}
    end
  end

  defp do_invite_user(tenant, email, role, invite_redirect_url, inviter_user_id, ash_opts) do
    result =
      TenantUser
      |> Ash.Changeset.for_create(
        :create_invite,
        %{
          tenant_id: tenant.id,
          role: role,
          invited_email: email,
          invited_by_user_id: inviter_user_id
        },
        ash_opts
      )
      |> Ash.create()

    with {:ok, invite} <- result do
      url =
        invite_redirect_url ||
          (System.get_env("BACKFILL_PUBLIC_URL") ||
             Application.fetch_env!(:backfill_core, :public_url)) <> "/reset-password"

      case Authentication.deliver(
             email,
             "You've been invited to Backfill",
             "You've been invited to #{tenant.name}. Set a password to accept your invitation:\n\n#{url}"
           ) do
        {:ok, _} ->
          {:ok, invite}

        {:error, reason} ->
          Ash.destroy(invite, ash_opts)
          {:error, :email_delivery_failed, reason}
      end
    end
  end

  @doc """
  Removes a user from a tenant.

  Removes the TenantUser record and revokes existing authentication sessions.

  ## Guards

    - Can't remove yourself (use `:force` option to override)
    - Can't remove the sole admin

  ## Options

    - `:actor` - The actor performing the removal (for self-removal check)
    - `:force` - Set to `true` to allow self-removal

  ## Returns

    - `:ok` - User removed successfully
    - `{:error, :cannot_remove_self}` - Attempted to remove self
    - `{:error, :cannot_remove_sole_admin}` - Can't remove the only admin

  ## Examples

      iex> remove_user(tenant, tenant_user, actor: current_actor)
      :ok
  """
  @spec remove_user(map(), TenantUser.t(), keyword()) ::
          :ok | {:error, atom()} | {:error, atom(), map()}
  def remove_user(tenant, tenant_user, opts \\ []) do
    actor = opts[:actor]
    force = Keyword.get(opts, :force, false)
    ash_opts = ash_opts_for_tenant(tenant.id, opts)

    result =
      with_tenant_admin(tenant.id, actor, fn ->
        with {:ok, current} <- Platform.get_tenant_user(tenant_user.id, ash_opts),
             :ok <- check_self_removal(current, actor, force),
             :ok <- check_sole_admin(tenant, current, opts),
             :ok <- Ash.destroy(current, ash_opts) do
          {:ok, current}
        end
      end)

    case result do
      {:ok, removed} ->
        revoke_membership_sessions(removed)
        :ok

      error ->
        error
    end
  end

  defp check_self_removal(tenant_user, actor, false) when not is_nil(actor) do
    actor_user_id = extract_user_id(actor)

    if tenant_user.user_id == actor_user_id do
      {:error, :cannot_remove_self}
    else
      :ok
    end
  end

  defp check_self_removal(_tenant_user, _actor, _force), do: :ok

  defp check_sole_admin(tenant, tenant_user, opts) do
    if tenant_user.role == :admin and tenant_user.invite_status == :accepted and
         not is_nil(tenant_user.user_id) do
      admin_count = count_admins(tenant.id, opts)

      if admin_count <= 1 do
        {:error, :cannot_remove_sole_admin}
      else
        :ok
      end
    else
      :ok
    end
  end

  @doc """
  Updates a user's role within a tenant.

  ## Guards

    - Can't demote the sole admin

  ## Returns

    - `{:ok, tenant_user}` - Updated TenantUser
    - `{:error, :cannot_demote_sole_admin}` - Can't demote the only admin

  ## Examples

      iex> update_user_role(tenant_user, :admin, actor: current_actor)
      {:ok, %TenantUser{role: :admin}}
  """
  @spec update_user_role(TenantUser.t(), atom(), keyword()) ::
          {:ok, TenantUser.t()} | {:error, atom()}
  def update_user_role(tenant_user, new_role, opts \\ []) do
    ash_opts = ash_opts_for_tenant(tenant_user.tenant_id, opts)

    result =
      with_tenant_admin(tenant_user.tenant_id, opts[:actor], fn ->
        with {:ok, current} <- Platform.get_tenant_user(tenant_user.id, ash_opts),
             :ok <- check_role_change(current, new_role, opts),
             {:ok, updated} <- Platform.update_tenant_user(current, %{role: new_role}, ash_opts) do
          {:ok, updated, current.role != updated.role}
        end
      end)

    case result do
      {:ok, updated, changed?} ->
        if changed?, do: revoke_membership_sessions(updated)
        {:ok, updated}

      error ->
        error
    end
  end

  defp check_role_change(
         %{role: :admin, invite_status: :accepted, user_id: user_id} = tenant_user,
         new_role,
         opts
       )
       when new_role != :admin and is_binary(user_id) do
    if count_admins(tenant_user.tenant_id, opts) <= 1,
      do: {:error, :cannot_demote_sole_admin},
      else: :ok
  end

  defp check_role_change(_tenant_user, _new_role, _opts), do: :ok

  defp revoke_membership_sessions(%{user_id: user_id}) when is_binary(user_id) do
    if user = Accounts.get_user(user_id), do: Authentication.revoke_user_sessions(user)
  end

  defp revoke_membership_sessions(_membership), do: :ok

  @doc """
  Checks current database-backed tenant administration authority.

  Cached actor roles and system-admin flags do not establish authority. The
  explicit system actor is reserved for trusted internal operations.
  """
  @spec authorize_tenant_admin(String.t(), Actor.t() | nil) :: :ok | {:error, :forbidden}
  def authorize_tenant_admin(_tenant_id, %Actor{
        user: nil,
        tenant: nil,
        tenant_user: nil,
        is_system_admin: true
      }),
      do: :ok

  def authorize_tenant_admin(tenant_id, %Actor{user: %{id: user_id}, tenant: actor_tenant})
      when is_binary(user_id) do
    case Accounts.get_user(user_id) do
      %User{deactivated_at: nil, is_system_admin: true} ->
        :ok

      %User{deactivated_at: nil} when actor_tenant != nil ->
        with true <- actor_tenant.id == tenant_id,
             {:ok, %{role: :admin, invite_status: :accepted}} <-
               Accounts.get_tenant_user_for_user_and_tenant(user_id, tenant_id,
                 load_tenant?: false
               ) do
          :ok
        else
          _ -> {:error, :forbidden}
        end

      _ ->
        {:error, :forbidden}
    end
  end

  def authorize_tenant_admin(_tenant_id, _actor), do: {:error, :forbidden}

  @doc "Checks current system-administrator authority for instance administration."
  @spec authorize_system_admin(Actor.t() | nil) :: :ok | {:error, :forbidden}
  def authorize_system_admin(%Actor{
        user: nil,
        tenant: nil,
        tenant_user: nil,
        is_system_admin: true
      }),
      do: :ok

  def authorize_system_admin(%Actor{user: %{id: user_id}}) when is_binary(user_id) do
    case Accounts.get_user(user_id) do
      %User{deactivated_at: nil, is_system_admin: true} -> :ok
      _ -> {:error, :forbidden}
    end
  end

  def authorize_system_admin(_actor), do: {:error, :forbidden}

  defp with_tenant_admin(tenant_id, actor, fun) do
    Repo.with_tenant(tenant_id, fn ->
      # Serialize membership changes so stale target records and concurrent
      # removals/demotions cannot bypass the sole-admin check.
      Repo.advisory_xact_lock("tenant_team", tenant_id)

      with :ok <- authorize_tenant_admin(tenant_id, actor), do: fun.()
    end)
  end

  @doc """
  Lists all tenant users for a tenant.

  Returns both accepted and pending members.
  Loads the associated User record for accepted members.

  ## Options

    - `:status` - Filter by invite_status (`:pending`, `:accepted`, or `:all`). Defaults to `:all`.

  ## Returns

    - `{:ok, [tenant_user]}` - List of TenantUser records
  """
  @spec list_tenant_users(String.t(), keyword()) :: {:ok, [TenantUser.t()]}
  def list_tenant_users(tenant_id, opts \\ []) do
    status = Keyword.get(opts, :status, :all)
    ash_opts = ash_opts_for_tenant(tenant_id, opts)

    query =
      TenantUser
      |> Ash.Query.for_read(:for_tenant, %{tenant_id: tenant_id})

    query =
      case status do
        :all -> query
        status -> Ash.Query.filter(query, invite_status == ^status)
      end

    case Ash.read(query, ash_opts) do
      {:ok, tenant_users} ->
        # Load user info for accepted members
        tenant_users_with_users = load_users_for_tenant_users(tenant_users)
        {:ok, tenant_users_with_users}

      error ->
        error
    end
  end

  defp load_users_for_tenant_users(tenant_users) do
    user_ids =
      tenant_users
      |> Enum.filter(& &1.user_id)
      |> Enum.map(& &1.user_id)

    users_by_id =
      if Enum.empty?(user_ids) do
        %{}
      else
        Accounts.get_users_by_ids(user_ids)
        |> Map.new(fn user -> {user.id, user} end)
      end

    Enum.map(tenant_users, fn tu ->
      if tu.user_id do
        Map.put(tu, :user, users_by_id[tu.user_id])
      else
        Map.put(tu, :user, nil)
      end
    end)
  end

  @doc """
  Counts accepted admins in a tenant. Pending invitations cannot replace the last admin.
  """
  @spec count_admins(String.t(), keyword()) :: integer()
  def count_admins(tenant_id, opts \\ []) do
    ash_opts = ash_opts_for_tenant(tenant_id, opts)

    TenantUser
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and role == :admin and invite_status == :accepted and
        not is_nil(user_id)
    )
    |> Ash.count!(ash_opts)
  end

  # Helper to extract user_id from various actor formats
  defp extract_user_id(%{user: %{id: id}}), do: id
  defp extract_user_id(%{user_id: id}), do: id
  defp extract_user_id(%{id: id}), do: id
  defp extract_user_id(_), do: nil

  defp ash_opts_for_tenant(tenant_id, opts) do
    opts
    |> Keyword.take([:actor])
    |> Keyword.put(:tenant, tenant_id)
    |> Keyword.put(:authorize?, false)
  end

  defp notify_invite_sent(tenant_id, email, inviter_user_id) do
    Backfill.Notifications.notify!(tenant_id, %{
      type: :invite_sent,
      title: "Invite sent",
      body: "Invitation sent to #{email}",
      severity: :info,
      link: "/settings/team",
      user_id: inviter_user_id,
      metadata: %{invited_email: email}
    })
  rescue
    e -> Logger.warning("Failed to send invite notification: #{inspect(e)}")
  end
end

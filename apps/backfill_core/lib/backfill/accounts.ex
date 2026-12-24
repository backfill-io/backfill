# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Accounts do
  @moduledoc """
  The Accounts context.

  Handles users and memberships for native authentication.
  Users can belong to multiple tenants via the `tenant_users` junction table.
  """

  import Ecto.Query, warn: false
  require Ash.Query
  require Logger

  alias Backfill.Domains.Platform
  alias Backfill.Privacy.Deletion
  alias Backfill.Repo

  alias Backfill.Accounts.{OperatorSession, User}
  alias Backfill.Resources.TenantUser

  ## Database getters

  @doc """
  Gets a user by email.

  ## Examples

      iex> get_user_by_email("foo@example.com")
      %User{}

      iex> get_user_by_email("unknown@example.com")
      nil

  """
  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email)
  end

  @doc """
  Gets a single user.

  Raises `Ecto.NoResultsError` if the User does not exist.

  ## Examples

      iex> get_user!(123)
      %User{}

      iex> get_user!(456)
      ** (Ecto.NoResultsError)

  """
  def get_user!(id), do: Repo.get!(User, id)

  @doc """
  Gets a user by ID, returns nil if not found.
  """
  def get_user(id), do: Repo.get(User, id)

  @doc """
  Gets multiple users by their IDs.

  Returns a list of users (may be shorter than input if some IDs don't exist).
  """
  def get_users_by_ids(ids) when is_list(ids) do
    from(u in User, where: u.id in ^ids)
    |> Repo.all()
  end

  ## User registration

  @doc """
  Registers a user along with their tenant (company).

  Creates the tenant, user, and tenant_user membership in a single transaction.
  The user becomes an admin of the new tenant.

  ## Params
    * `:email` - The user's email address (required)
    * `:company_name` - The company/business name (required)
    * `:business_type` - The type of business (llc, sole_proprietor, etc.)
    * `:industry` - The industry the business operates in

  ## Examples

      iex> register_user_with_tenant(%{
      ...>   email: "user@example.com",
      ...>   company_name: "Acme Corp",
      ...>   business_type: "llc",
      ...>   industry: "Technology"
      ...> })
      {:ok, %{user: %User{}, tenant: %Tenant{}, tenant_user: %TenantUser{}}}

  """
  def register_user_with_tenant(attrs) do
    alias Backfill.Tenants

    result =
      Repo.transact(fn ->
        # Create tenant first
        tenant_attrs = %{
          name: attr(attrs, :company_name),
          email: attr(attrs, :email),
          business_type: attr(attrs, :business_type),
          industry: attr(attrs, :industry),
          onboarding_step: :welcome
        }

        # Use return_notifications? since we're inside a transaction
        with {:ok, tenant, notifications} <-
               Tenants.create_tenant(tenant_attrs, return_notifications?: true),
             user_attrs <- %{
               email: attr(attrs, :email),
               first_name: attr(attrs, :first_name),
               last_name: attr(attrs, :last_name)
             },
             changeset <- User.registration_changeset(%User{}, user_attrs),
             {:ok, user} <- Repo.insert(changeset),
             # Create the tenant_user membership with admin role
             {:ok, tenant_user} <-
               Platform.create_tenant_user(
                 %{
                   user_id: user.id,
                   tenant_id: tenant.id,
                   role: :admin
                 },
                 tenant: tenant.id
               ) do
          {:ok,
           %{user: user, tenant: tenant, tenant_user: tenant_user, notifications: notifications}}
        else
          {:error, %Ecto.Changeset{} = changeset} ->
            {:error, changeset}

          {:error, %Ash.Error.Invalid{} = error} ->
            # Convert Ash error to a more user-friendly format
            {:error, ash_error_to_changeset(error, attrs)}

          error ->
            error
        end
      end)

    # Send Ash notifications after transaction commits
    case result do
      {:ok, %{notifications: notifications} = data} ->
        Ash.Notifier.notify(notifications)

        {:ok, Map.delete(data, :notifications)}

      other ->
        other
    end
  end

  defp ash_error_to_changeset(error, attrs) do
    # Create a changeset with the Ash validation errors
    changeset =
      User.registration_changeset(%User{}, %{
        email: attr(attrs, :email)
      })

    error.errors
    |> Enum.reduce(changeset, fn err, cs ->
      field = err.field || :base
      message = Exception.message(err)
      Ecto.Changeset.add_error(cs, field, message)
    end)
  end

  defp attr(attrs, key), do: attrs[key] || attrs[to_string(key)]

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking registration changes.
  """
  def change_user_registration(user, attrs \\ %{}) do
    User.registration_changeset(user, attrs)
  end

  ## Settings

  @doc """
  Checks whether the user is in sudo mode.

  The user is in sudo mode when the last authentication was done no further
  than 20 minutes ago. The limit can be given as second argument in minutes.
  """
  def sudo_mode?(user, minutes \\ -20)

  def sudo_mode?(%User{authenticated_at: ts}, minutes) when is_struct(ts, DateTime) do
    DateTime.after?(ts, DateTime.utc_now() |> DateTime.add(minutes, :minute))
  end

  def sudo_mode?(_user, _minutes), do: false

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user email.

  See `Backfill.Accounts.User.email_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_email(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user_email(user, attrs \\ %{}, opts \\ []) do
    User.email_changeset(user, attrs, opts)
  end

  @doc "Creates a native identity; password establishment is a separate verified operation."
  def create_user(attrs) do
    %User{}
    |> User.registration_changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Creates a user and their first tenant_user membership.
  Returns {:ok, user, tenant_user} on success.
  """
  def create_user_with_tenant_user(attrs) do
    tenant_id = attrs[:tenant_id] || attrs["tenant_id"]
    role = attrs[:role] || attrs["role"] || role_for_new_membership(tenant_id)

    result =
      Repo.transact(fn ->
        with {:ok, user} <- create_user(attrs),
             {:ok, tenant_user} <-
               Platform.create_tenant_user(
                 %{
                   user_id: user.id,
                   tenant_id: tenant_id,
                   role: role
                 },
                 tenant: tenant_id
               ) do
          {:ok, %{user: user, tenant_user: tenant_user}}
        end
      end)

    case result do
      {:ok, %{user: user, tenant_user: tenant_user}} ->
        {:ok, user, tenant_user}

      error ->
        error
    end
  end

  @doc """
  Creates a tenant_user for an existing user joining a new tenant.
  """
  def create_tenant_user_for_user(user, tenant_id, role \\ :member) do
    case Platform.create_tenant_user(
           %{
             user_id: user.id,
             tenant_id: tenant_id,
             role: role
           },
           tenant: tenant_id
         ) do
      {:ok, tenant_user} ->
        {:ok, user, tenant_user}

      error ->
        error
    end
  end

  # First membership in a tenant is treated as creator/admin.
  defp role_for_new_membership(tenant_id) do
    count =
      TenantUser
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.count!(tenant: tenant_id)

    if count == 0, do: :admin, else: :member
  end

  @doc "Accepts a pending invitation after native authentication verifies the user's email."
  def accept_verified_invitation(invite, user) do
    accepted =
      invite
      |> Ash.Changeset.for_update(:accept_invite, %{user_id: user.id},
        tenant: invite.tenant_id,
        authorize?: false
      )
      |> Ash.update!()

    notify_invite_accepted(accepted, user)
    accepted
  end

  defp notify_invite_accepted(
         %TenantUser{tenant_id: tenant_id, invited_by_user_id: inviter_user_id},
         user
       )
       when not is_nil(inviter_user_id) do
    if inviter_user_id != user.id do
      Backfill.Notifications.notify!(tenant_id, %{
        type: :invite_accepted,
        title: "Invite accepted",
        body: "#{user.email} joined your Backfill workspace.",
        severity: :info,
        link: "/settings/team",
        user_id: inviter_user_id,
        metadata: %{accepted_user_id: user.id, accepted_email: user.email, send_email: false}
      })
    end

    :ok
  rescue
    e -> Logger.warning("Failed to send invite acceptance notification: #{inspect(e)}")
  end

  defp notify_invite_accepted(_tenant_user, _user), do: :ok

  @doc """
  Gets all tenant_users (memberships) for a user.
  """
  def list_tenant_users_for_user(user_id) do
    Repo.with_cross_tenant_lookup(fn ->
      Platform.list_tenant_users_for_user(user_id, load: [:tenant])
    end)
  end

  @doc """
  Gets a specific tenant_user for a user and tenant.

  The tenant relationship is loaded by default. Historical pre-authentication
  passes `load_tenant?: false` so it can load its explicit non-secret tenant
  projection separately.
  """
  def get_tenant_user_for_user_and_tenant(user_id, tenant_id, opts \\ []) do
    # Note: TenantUser only has :tenant relationship, not :user (User is Ecto, not Ash)
    load = if Keyword.get(opts, :load_tenant?, true), do: [:tenant], else: []

    Platform.get_tenant_user_for_user_and_tenant(user_id, tenant_id,
      load: load,
      tenant: tenant_id
    )
  end

  @doc """
  Updates a user's profile settings (name, etc.).
  """
  def update_user_profile(%User{} = user, attrs) do
    user
    |> User.profile_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking user profile changes.
  """
  def change_user_profile(%User{} = user, attrs \\ %{}) do
    User.profile_changeset(user, attrs)
  end

  @doc """
  Updates a user's TOTP (MFA) enabled status.
  """
  def update_user_totp_status(%User{} = user, enabled) when is_boolean(enabled) do
    Repo.transact(fn ->
      with {:ok, updated} <- user |> User.totp_changeset(enabled) |> Repo.update() do
        if updated.totp_enabled != user.totp_enabled, do: OperatorSession.revoke_all(updated)
        {:ok, updated}
      end
    end)
  end

  @doc """
  Returns the count of tenants a user belongs to.
  """
  def count_tenants_for_user(user_id) do
    case list_tenant_users_for_user(user_id) do
      {:ok, tenant_users} -> length(tenant_users)
      tenant_users when is_list(tenant_users) -> length(tenant_users)
    end
  end

  @doc """
  Deletes a user account and handles cleanup of their tenant memberships.

  For each tenant the user belongs to:
  - If user is the sole admin: deletes the entire tenant (cascades via DB)
  - If other admins exist: just removes the user's membership

  Revokes native browser sessions.
  Finally deletes the user record itself.

  Returns {:ok, user} on success, {:error, reason} on failure.
  """
  def delete_user_account(%User{} = user) do
    Repo.transact(fn ->
      # Wait for private workspace writes before collecting their files and
      # prevent new writes throughout the cleanup of every company.
      owner = Repo.one(from(u in User, where: u.id == ^user.id, select: u.id, lock: "FOR UPDATE"))
      if is_nil(owner), do: Repo.rollback(:not_found)

      tenant_users =
        case list_tenant_users_for_user(user.id) do
          {:ok, list} -> list
          list when is_list(list) -> list
        end

      Deletion.delete_private_user_data(user.id)
      Enum.each(tenant_users, &remove_account_membership(user, &1))

      # Finally delete the user record
      case Repo.delete(user) do
        {:ok, deleted_user} -> {:ok, deleted_user}
        {:error, reason} -> throw({:error, {:user_delete_failed, reason}})
      end
    end)
    |> tap(fn
      {:ok, _} ->
        Phoenix.PubSub.broadcast(Backfill.PubSub, "user:#{user.id}", {:force_logout, user.id})

      _ ->
        :ok
    end)
  catch
    {:error, reason} -> {:error, reason}
  end

  defp remove_account_membership(user, tenant_user) do
    tenant = tenant_user.tenant

    result =
      if sole_admin_of_tenant?(user.id, tenant.id) do
        Backfill.Tenants.delete_tenant(tenant)
      else
        # This runs inside the account transaction, where an atomic Ash destroy
        # does not set the tenant that RLS needs to see the membership.
        Repo.with_tenant(tenant.id, fn ->
          Platform.destroy_tenant_user(tenant_user, tenant: tenant.id)
        end)
      end

    case result do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> throw({:error, {:membership_cleanup_failed, reason}})
    end
  end

  @doc """
  Checks if a user is the sole admin of a tenant.
  """
  def sole_admin_of_tenant?(user_id, tenant_id) do
    admins =
      TenantUser
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(tenant_id == ^tenant_id and role == :admin)
      |> Ash.read!(tenant: tenant_id)

    case admins do
      [single_admin] -> single_admin.user_id == user_id
      _ -> false
    end
  end
end

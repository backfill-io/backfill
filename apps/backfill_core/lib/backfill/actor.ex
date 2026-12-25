# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Actor do
  @moduledoc """
  Standardized actor context for Ash authorization.

  This struct encapsulates the user, tenant, and tenant_user information
  needed for policy checks. It provides a consistent interface for
  authorization across the application.

  ## Usage

  Create an actor from authenticated session data:

      actor = Backfill.Actor.new(user, tenant, tenant_user)

  Pass the actor to Ash operations:

      Invoice
      |> Ash.Query.for_read(:read)
      |> Ash.read!(actor: actor)

  ## Fields

  - `user` - The authenticated User (Ecto schema)
  - `tenant` - The current Tenant (Ash resource)
  - `tenant_user` - The TenantUser membership (Ash resource)
  - `impersonator` - The real admin user when acting through impersonation
  - `role` - Convenience accessor for `tenant_user.role`
  - `is_system_admin` - Flag for system-level admin bypasses (default: false)

  ## Policy Integration

  The actor struct is designed to work with Ash policy checks:

      policy action_type(:read) do
        authorize_if({Backfill.Checks.HasPermission, permission: "finance:read"})
      end

  Checks can access actor fields directly:

      actor_attribute_equals(:role, :admin)
  """

  @enforce_keys [:user, :tenant, :tenant_user]
  defstruct [
    :user,
    :tenant,
    :tenant_user,
    :impersonator,
    :role,
    :ip_address,
    :scopes,
    :api_client_id,
    :api_client_name,
    :bookkeeping_operation,
    is_system_admin: false
  ]

  @type t :: %__MODULE__{
          user: map() | nil,
          tenant: map() | nil,
          tenant_user: map() | nil,
          impersonator: map() | nil,
          role: atom() | nil,
          ip_address: String.t() | nil,
          scopes: [String.t()] | nil,
          api_client_id: String.t() | nil,
          api_client_name: String.t() | nil,
          bookkeeping_operation:
            atom()
            | {:summary_activity, module()}
            | {:invoice_approve, String.t()}
            | {:invoice_deposit,
               %{txn_id: String.t(), invoice_id: String.t(), source_id: String.t()}}
            | nil,
          is_system_admin: boolean()
        }

  @doc """
  Creates a new Actor struct from user, tenant, and tenant_user.

  The role is extracted from the tenant_user for convenience.

  ## Examples

      iex> Backfill.Actor.new(user, tenant, tenant_user)
      %Backfill.Actor{
        user: user,
        tenant: tenant,
        tenant_user: tenant_user,
        role: :admin
      }
  """
  @spec new(map(), map(), map()) :: t()
  def new(user, tenant, tenant_user) do
    %__MODULE__{
      user: user,
      tenant: tenant,
      tenant_user: tenant_user,
      role: tenant_user && tenant_user.role
    }
  end

  @doc """
  Creates a new Actor struct with explicit options.

  ## Options

  - `:is_system_admin` - Set to `true` for system-level admin bypasses
  - `:impersonator` - Real admin user when this actor is impersonating another user
  """
  @spec new(map(), map(), map(), keyword()) :: t()
  def new(user, tenant, tenant_user, opts) do
    %__MODULE__{
      user: user,
      tenant: tenant,
      tenant_user: tenant_user,
      impersonator: Keyword.get(opts, :impersonator),
      role: tenant_user && tenant_user.role,
      is_system_admin: Keyword.get(opts, :is_system_admin, false)
    }
  end

  @doc """
  Creates an actor for API client authentication.

  API clients authenticate via HMAC signatures and don't have a user or
  tenant_user. They receive only the permissions derived from their explicit
  scopes; an empty scope list grants no permissions.

  ## Examples

      iex> Backfill.Actor.for_api_client(tenant)
      %Backfill.Actor{
        user: nil,
        tenant: tenant,
        tenant_user: nil,
        role: :member
      }
  """
  @spec for_api_client(map(), keyword()) :: t()
  def for_api_client(tenant, opts \\ []) do
    %__MODULE__{
      user: nil,
      tenant: tenant,
      tenant_user: nil,
      role: :member,
      scopes: Keyword.get(opts, :scopes, []),
      api_client_id: Keyword.get(opts, :api_client_id),
      api_client_name: Keyword.get(opts, :api_client_name)
    }
  end

  @doc """
  Creates a synthetic actor for unauthenticated extension route execution.

  Public and host-verified webhook routes do not authenticate as a user or API
  client, but mutations still need useful audit attribution. These actors are
  intentionally identifiable as extension-route actors so the runtime can keep
  the existing manifest/RLS authorization boundary while passing actor metadata
  through Ash notifications.
  """
  @spec for_extension_route(map(), keyword()) :: t()
  def for_extension_route(tenant, opts) do
    extension_key = Keyword.fetch!(opts, :extension_key)
    auth_mode = Keyword.fetch!(opts, :auth_mode)

    %__MODULE__{
      user: nil,
      tenant: tenant,
      tenant_user: nil,
      role: :member,
      scopes: ["extensions:route"],
      api_client_id: "extension_route:#{extension_key}:#{auth_mode}",
      api_client_name: "Extension route #{extension_key} (#{auth_mode})",
      ip_address: Keyword.get(opts, :ip_address)
    }
  end

  @doc """
  Returns true when the actor represents an unauthenticated extension route.
  """
  @spec extension_route?(t() | nil) :: boolean()
  def extension_route?(%__MODULE__{api_client_id: "extension_route:" <> _}), do: true
  def extension_route?(_actor), do: false

  @doc """
  Creates a system actor that bypasses all policy checks.

  Use sparingly for background jobs, migrations, or system operations
  that need to operate across all tenants.

  ## Example

      actor = Backfill.Actor.system()
      Ash.read!(SomeResource, actor: actor)
  """
  @spec system() :: t()
  def system do
    %__MODULE__{
      user: nil,
      tenant: nil,
      tenant_user: nil,
      role: nil,
      is_system_admin: true
    }
  end

  @doc """
  Returns the user ID from the actor, if present.
  """
  @spec user_id(t() | nil) :: String.t() | nil
  def user_id(nil), do: nil
  def user_id(%__MODULE__{user: nil}), do: nil
  def user_id(%__MODULE__{user: user}), do: user.id

  @doc """
  Returns the tenant ID from the actor, if present.
  """
  @spec tenant_id(t() | nil) :: String.t() | nil
  def tenant_id(nil), do: nil
  def tenant_id(%__MODULE__{tenant: nil}), do: nil
  def tenant_id(%__MODULE__{tenant: tenant}), do: tenant.id

  @doc """
  Returns the tenant_user ID from the actor, if present.
  """
  @spec tenant_user_id(t() | nil) :: String.t() | nil
  def tenant_user_id(nil), do: nil
  def tenant_user_id(%__MODULE__{tenant_user: nil}), do: nil
  def tenant_user_id(%__MODULE__{tenant_user: tenant_user}), do: tenant_user.id

  @doc """
  Checks if the actor is a tenant admin.
  """
  @spec admin?(t() | nil) :: boolean()
  def admin?(nil), do: false
  def admin?(%__MODULE__{role: :admin}), do: true
  def admin?(%__MODULE__{is_system_admin: true}), do: true
  def admin?(_), do: false
end

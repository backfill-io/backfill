# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Permissions do
  @moduledoc """
  Permission checking for Ash authorization.

  Uses a permission format of "domain:action" with wildcard support.
  This is a simple starting point designed to evolve toward
  NetSuite-level granularity when needed.

  ## Permission Format

  Permissions follow the pattern "domain:action":
  - `finance:read` - Read access to finance resources
  - `finance:write` - Write access to finance resources
  - `proposals:write` - Submit and track an API client's own proposals for human review
  - `ledger:read` - Read access to ledger resources
  - `ledger:write` - Post and modify ledger resources
  - `reports:read` - Read access to reports
  - `admin:read` - Read admin-only tenant configuration
  - `admin:write` - Modify admin-only tenant configuration
  - `*` - Full access (admin wildcard)

  ## Role-based Permissions

  - Admin: Full access via `*` wildcard
  - Member: Finance read/write, ledger read/write, reports read, connectors read, banking read/write
  - Accountant: Finance read, ledger read/write, reports read, connectors read, banking read
  - Viewer: Finance, ledger, reports, connectors, and banking read-only

  ## Future Expansion

  When ready for finer granularity:
  - `finance:invoices:create` - Resource-level permissions
  - `finance:invoices:create:own` - Owner-scoped permissions
  - Custom roles with `permission_overrides` on TenantUser
  """

  @admin_permissions ["*"]
  @member_permissions [
    "finance:read",
    "finance:write",
    "ledger:read",
    "ledger:write",
    "reports:read",
    "connectors:read",
    "banking:read",
    "banking:write",
    "files:read"
  ]
  @api_permissions @member_permissions ++ ["proposals:write"]
  @member_permissions @member_permissions ++ ["proposals:review"]
  @accountant_permissions [
    "proposals:review",
    "finance:read",
    "ledger:read",
    "ledger:write",
    "reports:read",
    "connectors:read",
    "banking:read",
    "files:read"
  ]
  @viewer_permissions [
    "finance:read",
    "ledger:read",
    "reports:read",
    "connectors:read",
    "banking:read",
    "files:read"
  ]

  @doc """
  Checks if the actor has the required permission.

  Returns `true` if the actor has the permission, `false` otherwise.

  ## Examples

      iex> has_permission?(%{role: :admin}, "finance:write")
      true

      iex> has_permission?(%{role: :member}, "finance:write")
      true

      iex> has_permission?(%{role: :member}, "finance:read")
      true
  """
  @spec has_permission?(map() | nil, String.t()) :: boolean()
  def has_permission?(nil, _required), do: false

  def has_permission?(%{role: role} = actor, required) when is_atom(role) do
    permissions = get_effective_permissions(actor)
    permission_matches?(permissions, required)
  end

  def has_permission?(%{tenant_user: %{role: role}} = actor, required) when is_atom(role) do
    permissions = get_effective_permissions(actor)
    permission_matches?(permissions, required)
  end

  def has_permission?(_, _required), do: false

  @doc "Checks the permission in the initiating actor's selected tenant."
  def permitted_in_tenant?(
        %Backfill.Actor{tenant: %{id: tenant_id}} = actor,
        tenant_id,
        permission
      )
      when is_binary(tenant_id), do: has_permission?(actor, permission)

  def permitted_in_tenant?(_actor, _tenant_id, _permission), do: false

  @doc "Rejects an unauthorized service call before checking out a database connection."
  def authorize_tenant!(actor, tenant_id, permission) do
    unless permitted_in_tenant?(actor, tenant_id, permission), do: raise(Ash.Error.Forbidden)
    :ok
  end

  @doc """
  Gets the effective permissions for an actor based on their role.

  For admins, returns `["*"]` for full access.
  For members, returns the base member permissions.

  ## Future Expansion

  This will be extended to:
  - Merge custom role permissions
  - Apply `permission_overrides` from TenantUser
  - Support tenant-specific custom roles
  """
  @scope_permissions %{
    "finance:read" => ["ledger:read"],
    "finance:write" => ["ledger:write"]
  }

  @spec get_effective_permissions(map()) :: [String.t()]
  def get_effective_permissions(%{role: :admin}), do: @admin_permissions

  def get_effective_permissions(%{role: :member, scopes: scopes}) when is_list(scopes) do
    # API clients receive only explicit grants and their derived permissions.
    # The proposal scope is available independently of human member permissions.
    base_granted = Enum.filter(scopes, &(&1 in @api_permissions))
    scope_perms = Enum.flat_map(scopes, &Map.get(@scope_permissions, &1, []))
    Enum.uniq(base_granted ++ scope_perms)
  end

  def get_effective_permissions(%{role: :member}), do: @member_permissions
  def get_effective_permissions(%{role: :accountant}), do: @accountant_permissions
  def get_effective_permissions(%{role: :viewer}), do: @viewer_permissions

  def get_effective_permissions(%{tenant_user: %{role: :admin}}), do: @admin_permissions
  def get_effective_permissions(%{tenant_user: %{role: :member}}), do: @member_permissions
  def get_effective_permissions(%{tenant_user: %{role: :accountant}}), do: @accountant_permissions
  def get_effective_permissions(%{tenant_user: %{role: :viewer}}), do: @viewer_permissions

  def get_effective_permissions(_), do: []

  @doc """
  Checks if the given permissions list grants the required permission.

  Supports wildcard matching:
  - `*` matches everything
  - `domain:*` matches all actions in that domain

  ## Examples

      iex> permission_matches?(["*"], "finance:write")
      true

      iex> permission_matches?(["finance:read"], "finance:read")
      true

      iex> permission_matches?(["finance:read"], "finance:write")
      false

      iex> permission_matches?(["finance:*"], "finance:write")
      true
  """
  @spec permission_matches?([String.t()], String.t()) :: boolean()
  def permission_matches?(permissions, required) when is_list(permissions) do
    Enum.any?(permissions, fn perm ->
      matches_permission?(perm, required)
    end)
  end

  # Full wildcard matches everything
  defp matches_permission?("*", _required), do: true

  # Exact match
  defp matches_permission?(perm, required) when perm == required, do: true

  # Domain wildcard (e.g., "finance:*" matches "finance:read")
  defp matches_permission?(perm, required) do
    case String.split(perm, ":") do
      [domain, "*"] ->
        String.starts_with?(required, domain <> ":")

      _ ->
        false
    end
  end

  @doc """
  Returns the base permissions for a role.

  This is useful for displaying permissions in the UI.
  """
  @spec permissions_for_role(atom()) :: [String.t()]
  def permissions_for_role(:admin), do: @admin_permissions
  def permissions_for_role(:member), do: @member_permissions
  def permissions_for_role(:accountant), do: @accountant_permissions
  def permissions_for_role(:viewer), do: @viewer_permissions
  def permissions_for_role(_), do: []

  @doc """
  Lists all available permissions in the system.

  Useful for building permission management UIs.
  """
  @spec all_permissions() :: [%{key: String.t(), description: String.t()}]
  def all_permissions do
    [
      %{key: "finance:read", description: "View financial data (invoices, transactions, etc.)"},
      %{key: "finance:write", description: "Create and modify financial data"},
      %{
        key: "proposals:review",
        description: "Review changes within this person’s bookkeeping permissions"
      },
      %{key: "proposals:write", description: "Submit and track this API client's own proposals"},
      %{key: "ledger:read", description: "View journal entries and ledger activity"},
      %{key: "ledger:write", description: "Create, update, and post journal entries"},
      %{key: "connectors:read", description: "View connector configurations and sync status"},
      %{key: "connectors:write", description: "Add, configure, and remove connectors"},
      %{key: "banking:read", description: "View linked bank accounts"},
      %{key: "banking:write", description: "Link, configure, and remove bank accounts"},
      %{key: "reports:read", description: "View financial reports"},
      %{key: "reports:write", description: "Create and export reports"},
      # Admin-scoped tenant configuration permissions are intentionally only
      # granted through the admin wildcard role today, but the strings are
      # first-class so resource policies can reference a concrete tier.
      %{key: "admin:read", description: "View admin-only tenant configuration"},
      %{key: "admin:write", description: "Modify admin-only tenant configuration"},
      %{key: "settings:read", description: "View company settings"},
      %{key: "settings:write", description: "Modify company settings"},
      %{key: "team:read", description: "View team members"},
      %{key: "team:write", description: "Manage team members (invite, remove, change roles)"},
      %{key: "files:read", description: "View files in the File Cabinet"}
    ]
  end

  @doc """
  Checks if the actor is a tenant admin.

  This is a convenience function for common authorization checks.
  """
  @spec tenant_admin?(map() | nil) :: boolean()
  def tenant_admin?(nil), do: false
  def tenant_admin?(%{role: :admin}), do: true
  def tenant_admin?(%{tenant_user: %{role: :admin}}), do: true
  def tenant_admin?(_), do: false
end

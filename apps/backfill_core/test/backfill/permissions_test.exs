# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.PermissionsTest do
  use ExUnit.Case, async: true

  alias Backfill.Permissions

  describe "has_permission?/2" do
    test "returns false for nil actor" do
      refute Permissions.has_permission?(nil, "finance:read")
    end

    test "admin has all permissions via wildcard" do
      actor = %{role: :admin}
      assert Permissions.has_permission?(actor, "finance:read")
      assert Permissions.has_permission?(actor, "finance:write")
      assert Permissions.has_permission?(actor, "settings:write")
      assert Permissions.has_permission?(actor, "anything:anything")
    end

    test "member has read permissions" do
      actor = %{role: :member}
      assert Permissions.has_permission?(actor, "finance:read")
      assert Permissions.has_permission?(actor, "finance:write")
      assert Permissions.has_permission?(actor, "ledger:write")
      assert Permissions.has_permission?(actor, "reports:read")
    end

    test "member has connectors:read and banking:read" do
      actor = %{role: :member}
      assert Permissions.has_permission?(actor, "connectors:read")
      assert Permissions.has_permission?(actor, "banking:read")
    end

    test "member does not have connectors:write" do
      actor = %{role: :member}
      refute Permissions.has_permission?(actor, "connectors:write")
    end

    test "member has banking:write" do
      actor = %{role: :member}
      assert Permissions.has_permission?(actor, "banking:write")
    end

    test "admin has all connector and banking permissions" do
      actor = %{role: :admin}
      assert Permissions.has_permission?(actor, "connectors:read")
      assert Permissions.has_permission?(actor, "connectors:write")
      assert Permissions.has_permission?(actor, "banking:read")
      assert Permissions.has_permission?(actor, "banking:write")
    end

    test "member does not have settings write permission" do
      actor = %{role: :member}
      refute Permissions.has_permission?(actor, "settings:write")
      refute Permissions.has_permission?(actor, "team:write")
    end

    test "accountant can read finance and post journal entries without broad finance writes" do
      actor = %{role: :accountant}

      assert Permissions.has_permission?(actor, "finance:read")
      assert Permissions.has_permission?(actor, "ledger:read")
      assert Permissions.has_permission?(actor, "ledger:write")
      assert Permissions.has_permission?(actor, "reports:read")
      assert Permissions.has_permission?(actor, "connectors:read")
      assert Permissions.has_permission?(actor, "banking:read")
      assert Permissions.has_permission?(actor, "files:read")

      refute Permissions.has_permission?(actor, "finance:write")
      refute Permissions.has_permission?(actor, "connectors:write")
      refute Permissions.has_permission?(actor, "banking:write")
      refute Permissions.has_permission?(actor, "settings:write")
      refute Permissions.has_permission?(actor, "team:write")
    end

    test "viewer has read-only tenant permissions" do
      actor = %{role: :viewer}

      assert Permissions.has_permission?(actor, "finance:read")
      assert Permissions.has_permission?(actor, "ledger:read")
      assert Permissions.has_permission?(actor, "reports:read")
      assert Permissions.has_permission?(actor, "connectors:read")
      assert Permissions.has_permission?(actor, "banking:read")
      assert Permissions.has_permission?(actor, "files:read")

      refute Permissions.has_permission?(actor, "finance:write")
      refute Permissions.has_permission?(actor, "ledger:write")
      refute Permissions.has_permission?(actor, "connectors:write")
      refute Permissions.has_permission?(actor, "banking:write")
      refute Permissions.has_permission?(actor, "settings:write")
      refute Permissions.has_permission?(actor, "team:write")
    end

    test "works with nested tenant_user structure" do
      actor = %{tenant_user: %{role: :admin}}
      assert Permissions.has_permission?(actor, "finance:read")
      assert Permissions.has_permission?(actor, "settings:write")

      accountant = %{tenant_user: %{role: :accountant}}
      assert Permissions.has_permission?(accountant, "ledger:write")
      refute Permissions.has_permission?(accountant, "finance:write")
    end

    test "returns false for unknown role" do
      actor = %{role: :unknown}
      refute Permissions.has_permission?(actor, "finance:read")
    end

    test "returns false for actor without role" do
      actor = %{name: "test"}
      refute Permissions.has_permission?(actor, "finance:read")
    end
  end

  describe "get_effective_permissions/1" do
    test "returns wildcard for admin" do
      actor = %{role: :admin}
      assert Permissions.get_effective_permissions(actor) == ["*"]
    end

    test "returns member permissions for member" do
      actor = %{role: :member}
      permissions = Permissions.get_effective_permissions(actor)
      assert "finance:read" in permissions
      assert "finance:write" in permissions
      assert "ledger:read" in permissions
      assert "ledger:write" in permissions
      assert "reports:read" in permissions
      assert "connectors:read" in permissions
      assert "banking:read" in permissions
      assert "banking:write" in permissions
      refute "connectors:write" in permissions
    end

    test "returns accountant permissions for accountant" do
      actor = %{role: :accountant}

      assert Permissions.get_effective_permissions(actor) == [
               "proposals:review",
               "finance:read",
               "ledger:read",
               "ledger:write",
               "reports:read",
               "connectors:read",
               "banking:read",
               "files:read"
             ]
    end

    test "returns viewer permissions for viewer" do
      actor = %{role: :viewer}

      assert Permissions.get_effective_permissions(actor) == [
               "finance:read",
               "ledger:read",
               "reports:read",
               "connectors:read",
               "banking:read",
               "files:read"
             ]
    end

    test "works with nested tenant_user structure" do
      actor = %{tenant_user: %{role: :admin}}
      assert Permissions.get_effective_permissions(actor) == ["*"]

      accountant = %{tenant_user: %{role: :accountant}}
      assert "ledger:write" in Permissions.get_effective_permissions(accountant)

      viewer = %{tenant_user: %{role: :viewer}}
      refute "ledger:write" in Permissions.get_effective_permissions(viewer)
    end

    test "returns empty list for unknown role" do
      actor = %{role: :unknown}
      assert Permissions.get_effective_permissions(actor) == []
    end

    test "scopes restrict member permissions to selected scopes" do
      actor = %{role: :member, scopes: ["finance:read"]}
      permissions = Permissions.get_effective_permissions(actor)
      assert "finance:read" in permissions
      assert "ledger:read" in permissions
      refute "finance:write" in permissions
      refute "ledger:write" in permissions
      refute "reports:read" in permissions
      refute "connectors:read" in permissions
    end

    test "finance write scopes preserve journal entry write access" do
      actor = %{role: :member, scopes: ["finance:write"]}
      permissions = Permissions.get_effective_permissions(actor)

      assert "finance:write" in permissions
      assert "ledger:write" in permissions
      refute "finance:read" in permissions
    end

    test "proposals require an independent grant and confer no financial access" do
      actor = %{role: :member, scopes: ["proposals:write"]}
      assert Permissions.get_effective_permissions(actor) == ["proposals:write"]
      writer = %{role: :member, scopes: ["finance:write", "ledger:write"]}
      refute Permissions.has_permission?(writer, "proposals:write")
      refute Permissions.has_permission?(%{role: :member}, "proposals:write")
    end

    test "retired extension deployment scope grants no permissions" do
      actor = %{role: :member, scopes: ["extensions:deploy"]}
      permissions = Permissions.get_effective_permissions(actor)
      assert permissions == []
      refute "finance:read" in permissions
      refute "finance:write" in permissions
    end

    test "multiple scopes grant only those permissions" do
      actor = %{role: :member, scopes: ["finance:read", "reports:read"]}
      permissions = Permissions.get_effective_permissions(actor)
      assert "finance:read" in permissions
      assert "reports:read" in permissions
      assert "ledger:read" in permissions
      refute "finance:write" in permissions
      refute "connectors:read" in permissions
    end

    test "empty scopes list returns no permissions" do
      actor = %{role: :member, scopes: []}
      assert Permissions.get_effective_permissions(actor) == []
      refute Permissions.has_permission?(actor, "finance:read")
      refute Permissions.has_permission?(actor, "finance:write")
      refute Permissions.has_permission?(actor, "reports:read")
    end
  end

  describe "permission_matches?/2" do
    test "wildcard matches everything" do
      assert Permissions.permission_matches?(["*"], "finance:read")
      assert Permissions.permission_matches?(["*"], "any:thing")
    end

    test "exact match works" do
      assert Permissions.permission_matches?(["finance:read"], "finance:read")
      refute Permissions.permission_matches?(["finance:read"], "finance:write")
    end

    test "domain wildcard matches all actions in domain" do
      assert Permissions.permission_matches?(["finance:*"], "finance:read")
      assert Permissions.permission_matches?(["finance:*"], "finance:write")
      refute Permissions.permission_matches?(["finance:*"], "reports:read")
    end

    test "multiple permissions are checked" do
      permissions = ["finance:read", "reports:read"]
      assert Permissions.permission_matches?(permissions, "finance:read")
      assert Permissions.permission_matches?(permissions, "reports:read")
      refute Permissions.permission_matches?(permissions, "finance:write")
    end
  end

  describe "tenant_admin?/1" do
    test "returns true for admin role" do
      assert Permissions.tenant_admin?(%{role: :admin})
    end

    test "returns true for nested admin" do
      assert Permissions.tenant_admin?(%{tenant_user: %{role: :admin}})
    end

    test "returns false for member" do
      refute Permissions.tenant_admin?(%{role: :member})
    end

    test "returns false for accountant and viewer" do
      refute Permissions.tenant_admin?(%{role: :accountant})
      refute Permissions.tenant_admin?(%{role: :viewer})
      refute Permissions.tenant_admin?(%{tenant_user: %{role: :accountant}})
      refute Permissions.tenant_admin?(%{tenant_user: %{role: :viewer}})
    end

    test "returns false for nil" do
      refute Permissions.tenant_admin?(nil)
    end
  end

  describe "permissions_for_role/1" do
    test "returns wildcard for admin" do
      assert Permissions.permissions_for_role(:admin) == ["*"]
    end

    test "returns member permissions" do
      permissions = Permissions.permissions_for_role(:member)
      assert is_list(permissions)
      assert "finance:read" in permissions
      assert "ledger:write" in permissions
    end

    test "returns accountant permissions" do
      permissions = Permissions.permissions_for_role(:accountant)
      assert "finance:read" in permissions
      assert "ledger:write" in permissions
      refute "finance:write" in permissions
    end

    test "returns viewer permissions" do
      permissions = Permissions.permissions_for_role(:viewer)
      assert "finance:read" in permissions
      refute "ledger:write" in permissions
    end

    test "returns empty for unknown role" do
      assert Permissions.permissions_for_role(:unknown) == []
    end
  end

  describe "all_permissions/0" do
    test "returns list of permission definitions" do
      permissions = Permissions.all_permissions()
      assert is_list(permissions)
      assert [first | _] = permissions
      assert Map.has_key?(first, :key)
      assert Map.has_key?(first, :description)
      assert Enum.any?(permissions, &(&1.key == "ledger:read"))
      assert Enum.any?(permissions, &(&1.key == "ledger:write"))
    end

    test "defines tenant feature admin permission tier" do
      permissions = Permissions.all_permissions()

      assert Enum.any?(permissions, &(&1.key == "admin:read"))
      assert Enum.any?(permissions, &(&1.key == "admin:write"))

      actor = %{role: :admin}
      assert Permissions.has_permission?(actor, "admin:read")
      assert Permissions.has_permission?(actor, "admin:write")
    end
  end
end

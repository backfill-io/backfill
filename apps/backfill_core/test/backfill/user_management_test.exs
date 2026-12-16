# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.UserManagementTest do
  use Backfill.DataCase, async: false

  import Swoosh.TestAssertions
  require Ash.Query

  alias Backfill.Accounts
  alias Backfill.Accounts.Authentication
  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Domains.Platform
  alias Backfill.Notifications
  alias Backfill.Resources.TenantUser
  alias Backfill.UserManagement

  setup do
    {:ok, tenant} =
      Backfill.Tenants.create_tenant(%{
        name: "Test Company",
        business_type: :llc
      })

    # Create an admin user
    {:ok, admin_user} =
      Backfill.Accounts.create_user(%{
        email: "admin@example.com",
        name: "Admin User"
      })

    {:ok, admin_tenant_user} =
      Platform.create_tenant_user(
        %{
          user_id: admin_user.id,
          tenant_id: tenant.id,
          role: :admin
        },
        tenant: tenant.id
      )

    admin_actor = Backfill.Actor.new(admin_user, tenant, admin_tenant_user)

    %{
      tenant: tenant,
      admin_user: admin_user,
      admin_tenant_user: admin_tenant_user,
      admin_actor: admin_actor
    }
  end

  describe "invite_user/3" do
    test "creates a pending membership and sends an invitation", %{
      tenant: tenant,
      admin_user: admin_user,
      admin_actor: admin_actor
    } do
      assert {:ok, tenant_user} =
               UserManagement.invite_user(tenant, "newuser@example.com",
                 role: :member,
                 actor: admin_actor
               )

      assert tenant_user.invited_email == "newuser@example.com"
      assert tenant_user.invited_by_user_id == admin_user.id
      assert tenant_user.invite_status == :pending
      assert tenant_user.role == :member
      assert_email_sent(subject: "You've been invited to Backfill")
      assert is_nil(tenant_user.stytch_member_id)
      assert is_nil(tenant_user.user_id)
    end

    test "invitation notifications link to the team settings page", %{
      tenant: tenant,
      admin_user: admin_user,
      admin_actor: admin_actor
    } do
      Notifications.subscribe(admin_user.id)
      user = AccountsFixtures.user_fixture()
      {:ok, invite} = UserManagement.invite_user(tenant, user.email, actor: admin_actor)
      assert_receive {:new_notification, %{type: "invite_sent", link: "/settings/team"}}

      Accounts.accept_verified_invitation(invite, user)
      assert_receive {:new_notification, %{type: "invite_accepted", link: "/settings/team"}}
    end

    test "returns error if user is already a member", %{tenant: tenant, admin_user: admin_user} do
      assert {:error, :already_member} =
               UserManagement.invite_user(tenant, admin_user.email, actor: Actor.system())
    end

    test "returns error if invite is already pending", %{tenant: tenant} do
      {:ok, _} = UserManagement.invite_user(tenant, "pending@example.com", actor: Actor.system())

      assert {:error, :invite_pending} =
               UserManagement.invite_user(tenant, "pending@example.com", actor: Actor.system())
    end
  end

  describe "remove_user/3" do
    test "removes the local membership", %{
      tenant: tenant,
      admin_actor: admin_actor
    } do
      # Create a member to remove
      {:ok, member_user} =
        Backfill.Accounts.create_user(%{email: "member@example.com"})

      {:ok, member_tenant_user} =
        Platform.create_tenant_user(
          %{
            user_id: member_user.id,
            tenant_id: tenant.id,
            role: :member
          },
          tenant: tenant.id
        )

      assert :ok = UserManagement.remove_user(tenant, member_tenant_user, actor: admin_actor)

      # Verify user was removed
      assert {:ok, []} =
               TenantUser
               |> Ash.Query.filter(id == ^member_tenant_user.id)
               |> Ash.read(tenant: tenant.id)
    end

    test "prevents removing self", %{
      tenant: tenant,
      admin_tenant_user: admin_tenant_user,
      admin_actor: admin_actor
    } do
      assert {:error, :cannot_remove_self} =
               UserManagement.remove_user(tenant, admin_tenant_user, actor: admin_actor)
    end

    test "prevents removing sole admin", %{tenant: tenant, admin_tenant_user: admin_tenant_user} do
      assert {:error, :cannot_remove_sole_admin} =
               UserManagement.remove_user(tenant, admin_tenant_user, actor: Actor.system())
    end
  end

  describe "update_user_role/3" do
    test "updates user role", %{tenant: tenant} do
      {:ok, member_user} =
        Backfill.Accounts.create_user(%{email: "member2@example.com"})

      {:ok, member_tenant_user} =
        Platform.create_tenant_user(
          %{
            user_id: member_user.id,
            tenant_id: tenant.id,
            role: :member
          },
          tenant: tenant.id
        )

      assert {:ok, updated} =
               UserManagement.update_user_role(member_tenant_user, :admin, actor: Actor.system())

      assert updated.role == :admin
    end

    test "prevents demoting sole admin", %{admin_tenant_user: admin_tenant_user} do
      assert {:error, :cannot_demote_sole_admin} =
               UserManagement.update_user_role(admin_tenant_user, :member, actor: Actor.system())
    end

    test "allows demoting admin when other admins exist", %{tenant: tenant} do
      # Create another admin
      {:ok, admin2_user} =
        Backfill.Accounts.create_user(%{email: "admin2@example.com"})

      {:ok, admin2_tenant_user} =
        Platform.create_tenant_user(
          %{
            user_id: admin2_user.id,
            tenant_id: tenant.id,
            role: :admin
          },
          tenant: tenant.id
        )

      # Now we can demote the second admin
      assert {:ok, updated} =
               UserManagement.update_user_role(admin2_tenant_user, :member, actor: Actor.system())

      assert updated.role == :member
    end
  end

  describe "current administration authority" do
    test "demotion revokes sessions and rejects every mutation from the cached admin actor", %{
      tenant: tenant,
      admin_user: admin_user,
      admin_tenant_user: membership,
      admin_actor: stale_actor
    } do
      {_other_user, _, other_membership} =
        AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant, role: :admin})

      token = Authentication.generate_session_token(admin_user)
      Phoenix.PubSub.subscribe(Backfill.PubSub, "user:#{admin_user.id}")

      assert {:ok, demoted} =
               UserManagement.update_user_role(membership, :viewer, actor: Actor.system())

      assert demoted.role == :viewer
      refute Authentication.get_user_by_session_token(token)
      assert_receive {:force_logout, user_id}
      assert user_id == admin_user.id

      assert {:error, :forbidden} =
               UserManagement.update_user_role(membership, :admin, actor: stale_actor)

      assert {:error, :forbidden} =
               UserManagement.invite_user(tenant, "stale-admin@example.com",
                 role: :admin,
                 actor: stale_actor
               )

      assert {:error, :forbidden} =
               UserManagement.remove_user(tenant, other_membership, actor: stale_actor)

      assert {:ok, current} = Platform.get_tenant_user(membership.id, tenant: tenant.id)
      assert current.role == :viewer
      refute_email_sent(to: "stale-admin@example.com")
    end

    test "rejects missing actors and requires an explicit trusted system actor", %{
      tenant: tenant,
      admin_tenant_user: membership
    } do
      assert {:error, :forbidden} = UserManagement.invite_user(tenant, "anonymous@example.com")
      assert {:error, :forbidden} = UserManagement.update_user_role(membership, :admin)
      assert {:error, :forbidden} = UserManagement.remove_user(tenant, membership, force: true)

      assert {:ok, _invite} =
               UserManagement.invite_user(tenant, "internal@example.com", actor: Actor.system())
    end

    test "checks the actor's current tenant, accepted membership and account status", %{
      tenant: tenant,
      admin_user: admin_user,
      admin_actor: actor
    } do
      {_other_user, other_tenant, _membership} = AccountsFixtures.user_with_tenant_fixture()

      assert {:error, :forbidden} =
               UserManagement.authorize_tenant_admin(other_tenant.id, actor)

      assert :ok = UserManagement.authorize_tenant_admin(tenant.id, actor)
      {:ok, _} = Backfill.Admin.deactivate_user(admin_user)
      assert {:error, :forbidden} = UserManagement.authorize_tenant_admin(tenant.id, actor)
    end

    test "pending admin invitations grant no authority and cannot replace the last admin", %{
      tenant: tenant,
      admin_tenant_user: membership,
      admin_actor: actor
    } do
      pending_user = AccountsFixtures.user_fixture()

      pending_membership =
        Platform.create_tenant_user!(
          %{
            user_id: pending_user.id,
            tenant_id: tenant.id,
            role: :admin,
            invite_status: :pending,
            invited_email: pending_user.email
          },
          tenant: tenant.id,
          authorize?: false
        )

      pending_actor = Actor.new(pending_user, tenant, pending_membership)

      assert {:error, :forbidden} =
               UserManagement.authorize_tenant_admin(tenant.id, pending_actor)

      assert {:error, :cannot_demote_sole_admin} =
               UserManagement.update_user_role(membership, :member, actor: actor)

      assert {:error, :cannot_remove_sole_admin} =
               UserManagement.remove_user(tenant, membership, actor: actor, force: true)

      assert :ok = UserManagement.remove_user(tenant, pending_membership, actor: actor)
    end

    test "checks persisted target roles so stale member records cannot remove the sole admin", %{
      tenant: tenant,
      admin_tenant_user: first_admin
    } do
      {_member_user, _, stale_member} =
        AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant, role: :member})

      assert {:ok, _} =
               UserManagement.update_user_role(stale_member, :admin, actor: Actor.system())

      assert {:ok, _} =
               UserManagement.update_user_role(first_admin, :member, actor: Actor.system())

      assert {:error, :cannot_demote_sole_admin} =
               UserManagement.update_user_role(stale_member, :viewer, actor: Actor.system())

      assert {:error, :cannot_remove_sole_admin} =
               UserManagement.remove_user(tenant, stale_member, actor: Actor.system())
    end

    test "unchanged role does not revoke valid sessions", %{
      admin_user: user,
      admin_tenant_user: membership,
      admin_actor: actor
    } do
      token = Authentication.generate_session_token(user)
      Phoenix.PubSub.subscribe(Backfill.PubSub, "user:#{user.id}")

      assert {:ok, _} = UserManagement.update_user_role(membership, :admin, actor: actor)
      assert Authentication.get_user_by_session_token(token).id == user.id
      refute_received {:force_logout, _}
    end
  end

  describe "list_tenant_users/2" do
    test "returns all tenant users with user info", %{tenant: tenant} do
      assert {:ok, users} = UserManagement.list_tenant_users(tenant.id)
      assert length(users) >= 1

      # Verify user info is loaded for accepted members
      admin = Enum.find(users, &(&1.role == :admin))
      assert admin.user != nil
      assert admin.user.email == "admin@example.com"
    end

    test "includes pending invites", %{tenant: tenant} do
      {:ok, _} = UserManagement.invite_user(tenant, "invited@example.com", actor: Actor.system())

      assert {:ok, users} = UserManagement.list_tenant_users(tenant.id)
      pending = Enum.find(users, &(&1.invite_status == :pending))
      assert pending != nil
      assert pending.invited_email == "invited@example.com"
      assert is_nil(pending.user)
    end
  end

  describe "count_admins/1" do
    test "returns count of admins in tenant", %{tenant: tenant} do
      assert UserManagement.count_admins(tenant.id) == 1

      # Add another admin
      {:ok, admin2_user} =
        Backfill.Accounts.create_user(%{email: "admin3@example.com"})

      {:ok, _} =
        Platform.create_tenant_user(
          %{
            user_id: admin2_user.id,
            tenant_id: tenant.id,
            role: :admin
          },
          tenant: tenant.id
        )

      assert UserManagement.count_admins(tenant.id) == 2
    end
  end
end

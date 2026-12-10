# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.AdminTest do
  use Backfill.DataCase, async: false

  alias Backfill.Accounts.Authentication
  alias Backfill.AccountsFixtures
  alias Backfill.Actor
  alias Backfill.Admin
  alias Backfill.Admin.AuditLog
  alias Backfill.TenantContext
  alias Backfill.Tenants
  alias Backfill.TenantsFixtures

  defp make_system_admin(user) do
    user
    |> Ecto.Changeset.change(is_system_admin: true)
    |> Repo.update!()
  end

  defp create_user_and_tenant(_context) do
    {user, tenant, tenant_user} = AccountsFixtures.user_with_tenant_fixture()
    %{user: user, tenant: tenant, tenant_user: tenant_user}
  end

  describe "list_tenants/1" do
    setup :create_user_and_tenant

    test "returns tenants with total count", %{tenant: tenant} do
      {tenants, total} = Admin.list_tenants()
      assert total >= 1
      assert Enum.any?(tenants, &(&1.id == tenant.id))
    end

    test "filters by search term (name)", %{tenant: tenant} do
      # Search by a substring of the tenant name
      search = String.slice(tenant.name, 0, 8)
      {tenants, _total} = Admin.list_tenants(search: search)
      assert Enum.any?(tenants, &(&1.id == tenant.id))

      # Search with no match
      {tenants, total} = Admin.list_tenants(search: "zzz_nonexistent_zzz")
      assert total == 0
      assert tenants == []
    end

    test "paginates the filtered collection and returns its total even past the last page" do
      prefix = "Pageable-#{System.unique_integer([:positive])}"
      tenants = for n <- 1..3, do: TenantsFixtures.tenant_fixture(%{name: "#{prefix}-#{n}"})
      {expected, 3} = Admin.list_tenants(search: prefix)
      assert MapSet.new(expected, & &1.id) == MapSet.new(tenants, & &1.id)
      assert {first, 3} = Admin.list_tenants(search: prefix, page: 1, per_page: 2)
      assert {last, 3} = Admin.list_tenants(search: prefix, page: 2, per_page: 2)
      assert length(first) == 2
      assert first ++ last == expected
      assert {[], 3} = Admin.list_tenants(search: prefix, page: 3, per_page: 2)
    end
  end

  describe "rename_company/3" do
    setup :create_user_and_tenant

    test "a current system admin can rename another company with human audit attribution", %{
      user: user,
      tenant: tenant,
      tenant_user: membership
    } do
      user = make_system_admin(user)
      actor = %{Actor.new(user, tenant, membership) | ip_address: "192.0.2.1"}
      other_tenant = TenantsFixtures.tenant_fixture()

      updated =
        Repo.with_tenant(tenant.id, fn ->
          assert {:ok, updated} = Admin.rename_company(other_tenant, "Updated company", actor)
          assert TenantContext.current() == tenant.id

          assert %{rows: [[scope]]} =
                   Repo.query!("SELECT current_setting('app.current_tenant', true)")

          assert scope == tenant.id
          updated
        end)

      assert updated.name == "Updated company"
      assert updated.slug == other_tenant.slug
      assert Tenants.get_tenant!(tenant.id).name == tenant.name

      log = Repo.get_by!(AuditLog, action: "company.update", target_id: other_tenant.id)
      assert log.actor_id == user.id
      assert log.ip_address == "192.0.2.1"
      assert log.metadata == %{"name" => "Updated company"}

      assert {:error, _forbidden} =
               Tenants.update_tenant(updated, %{name: "Outside the admin boundary"}, actor: actor)

      assert Tenants.get_tenant!(other_tenant.id).name == "Updated company"
    end

    test "tenant admins and synthetic or missing actors cannot rename another company", %{
      user: user,
      tenant: tenant,
      tenant_user: membership
    } do
      other_tenant = TenantsFixtures.tenant_fixture()
      forged_actor = Actor.new(user, tenant, membership, is_system_admin: true)

      for actor <- [nil, Actor.new(user, tenant, membership), forged_actor, Actor.system()] do
        assert {:error, :forbidden} = Admin.rename_company(other_tenant, "Forbidden", actor)
      end

      assert Tenants.get_tenant!(other_tenant.id).name == other_tenant.name
      refute Repo.get_by(AuditLog, action: "company.update", target_id: other_tenant.id)
    end

    test "revoked or deactivated administrators cannot use a cached actor", %{
      user: user,
      tenant: tenant,
      tenant_user: membership
    } do
      user = make_system_admin(user)
      actor = Actor.new(user, tenant, membership)
      other_tenant = TenantsFixtures.tenant_fixture()

      assert {:ok, _} = Admin.toggle_system_admin(user, false)
      assert {:error, :forbidden} = Admin.rename_company(other_tenant, "Revoked", actor)

      user = user.id |> Backfill.Accounts.get_user!() |> make_system_admin()
      assert {:ok, _} = Admin.deactivate_user(user)
      assert {:error, :forbidden} = Admin.rename_company(other_tenant, "Deactivated", actor)

      assert Tenants.get_tenant!(other_tenant.id).name == other_tenant.name
      refute Repo.get_by(AuditLog, action: "company.update", target_id: other_tenant.id)
    end
  end

  describe "provision_account/2" do
    test "creates a tenant without a trial and a pending admin invite" do
      assert {:ok, %{tenant: tenant, tenant_user: tenant_user}} =
               Admin.provision_account(
                 %{
                   "company_name" => "Design Partner Co",
                   "invite_email" => "Founder@Example.com"
                 },
                 actor: Actor.system(),
                 invite_redirect_url: "https://backfill.test/reset-password"
               )

      assert tenant.name == "Design Partner Co"
      assert tenant.email == "founder@example.com"
      assert tenant.onboarding_step == :welcome
      assert is_nil(tenant.stytch_organization_id)

      assert tenant_user.tenant_id == tenant.id
      assert tenant_user.invited_email == "founder@example.com"
      assert tenant_user.role == :admin
      assert tenant_user.invite_status == :pending
      assert is_nil(tenant_user.user_id)

      assert [
               %{
                 invited_email: "founder@example.com",
                 invite_status: :pending,
                 role: :admin
               }
             ] = Admin.list_tenant_members(tenant.id)
    end

    test "validates required fields before provisioning" do
      assert {:error, {:invalid_params, errors}} =
               Admin.provision_account(%{"company_name" => "", "invite_email" => ""})

      assert errors["company_name"] == "Company name is required"
      assert errors["invite_email"] == "Invite email is required"
    end

    test "checks current system authority before creating a tenant or sending an invite" do
      {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture()
      user = make_system_admin(user)
      stale_actor = Actor.new(user, tenant, membership, is_system_admin: true)
      {:ok, _} = Admin.toggle_system_admin(user, false)
      {_tenants, initial_count} = Admin.list_tenants()

      assert {:error, :forbidden} =
               Admin.provision_account(
                 %{
                   company_name: "Unauthorized account",
                   invite_email: "forbidden-provision@example.com"
                 },
                 actor: stale_actor
               )

      {_tenants, final_count} = Admin.list_tenants()
      assert final_count == initial_count
      {invites, _count} = Admin.list_pending_invites()
      refute Enum.any?(invites, &(&1.invited_email == "forbidden-provision@example.com"))
    end
  end

  describe "pending invites" do
    test "lists and revokes pending account invites" do
      assert {:ok, %{tenant: tenant, tenant_user: tenant_user}} =
               Admin.provision_account(
                 %{
                   "company_name" => "Pending Partner",
                   "invite_email" => "pending@example.com"
                 },
                 actor: Actor.system()
               )

      tenant_id = tenant.id
      tenant_user_id = tenant_user.id

      {invites, total} = Admin.list_pending_invites()
      assert total >= 1

      assert %{
               id: ^tenant_user_id,
               tenant_id: ^tenant_id,
               tenant_name: "Pending Partner",
               invited_email: "pending@example.com",
               role: :admin
             } = Enum.find(invites, &(&1.id == tenant_user.id))

      assert {:ok, %{id: ^tenant_user_id, invited_email: "pending@example.com"}} =
               Admin.revoke_pending_invite(tenant_user.id)

      {invites, _total} = Admin.list_pending_invites()
      refute Enum.any?(invites, &(&1.id == tenant_user.id))

      assert {:error, :not_found} = Admin.revoke_pending_invite(tenant_user.id)
    end
  end

  describe "list_users/1" do
    setup :create_user_and_tenant

    test "returns users with company count", %{user: user} do
      {results, total} = Admin.list_users()
      assert total >= 1
      entry = Enum.find(results, &(&1.user.id == user.id))
      assert entry
      assert entry.company_count == 1
    end

    test "filters by search term (email)", %{user: user} do
      {results, _total} = Admin.list_users(search: user.email)
      assert Enum.any?(results, &(&1.user.id == user.id))

      {results, total} = Admin.list_users(search: "zzz_nonexistent_zzz")
      assert total == 0
      assert results == []
    end

    test "filters by system_admin yes/no", %{user: user} do
      make_system_admin(user)

      {results, _total} = Admin.list_users(system_admin: "yes")
      assert Enum.any?(results, &(&1.user.id == user.id))

      {results, _total} = Admin.list_users(system_admin: "no")
      refute Enum.any?(results, &(&1.user.id == user.id))
    end

    test "filters by status (active/deactivated)", %{user: user} do
      {results, _total} = Admin.list_users(status: "active")
      assert Enum.any?(results, &(&1.user.id == user.id))

      {results, _total} = Admin.list_users(status: "deactivated")
      refute Enum.any?(results, &(&1.user.id == user.id))

      # Deactivate and re-check
      Admin.deactivate_user(user)

      {results, _total} = Admin.list_users(status: "deactivated")
      assert Enum.any?(results, &(&1.user.id == user.id))
    end
  end

  describe "toggle_system_admin/2" do
    setup :create_user_and_tenant

    test "sets is_system_admin to true", %{user: user} do
      refute user.is_system_admin
      {:ok, updated} = Admin.toggle_system_admin(user, true)
      assert updated.is_system_admin == true
    end

    test "sets is_system_admin to false", %{user: user} do
      user = make_system_admin(user)
      {:ok, updated} = Admin.toggle_system_admin(user, false)
      assert updated.is_system_admin == false
    end

    test "removal revokes sessions and notifies LiveViews even with a stale target", %{user: user} do
      _admin = make_system_admin(user)
      token = Authentication.generate_session_token(user)
      Phoenix.PubSub.subscribe(Backfill.PubSub, "user:#{user.id}")

      assert {:ok, updated} = Admin.toggle_system_admin(user, false)
      refute updated.is_system_admin
      refute Authentication.get_user_by_session_token(token)
      assert_receive {:force_logout, user_id}
      assert user_id == user.id
    end

    test "a cached system-admin flag cannot authorize cross-tenant management after removal", %{
      user: user,
      tenant: tenant,
      tenant_user: membership
    } do
      user = make_system_admin(user)
      stale_actor = Actor.new(user, tenant, membership, is_system_admin: true)
      {_other_user, other_tenant, _other_membership} = AccountsFixtures.user_with_tenant_fixture()

      assert :ok = Backfill.UserManagement.authorize_tenant_admin(other_tenant.id, stale_actor)
      assert {:ok, _updated} = Admin.toggle_system_admin(user, false)

      assert {:error, :forbidden} =
               Backfill.UserManagement.authorize_tenant_admin(other_tenant.id, stale_actor)
    end
  end

  describe "deactivate_user/1 and reactivate_user/1" do
    setup :create_user_and_tenant

    test "deactivate sets deactivated_at", %{user: user} do
      assert is_nil(user.deactivated_at)
      {:ok, deactivated} = Admin.deactivate_user(user)
      assert deactivated.deactivated_at != nil
    end

    test "deactivation revokes native sessions, including after reactivation" do
      {user, _, _} = AccountsFixtures.user_with_tenant_fixture()
      token = Authentication.generate_session_token(user)
      assert {:ok, deactivated} = Admin.deactivate_user(user)
      refute Authentication.get_user_by_session_token(token)
      assert {:ok, _} = Admin.reactivate_user(deactivated)
      refute Authentication.get_user_by_session_token(token)
    end

    test "reactivate clears deactivated_at", %{user: user} do
      {:ok, deactivated} = Admin.deactivate_user(user)
      assert deactivated.deactivated_at != nil

      {:ok, reactivated} = Admin.reactivate_user(deactivated)
      assert is_nil(reactivated.deactivated_at)
    end
  end

  describe "log_action/6 and list_audit_logs/1" do
    setup :create_user_and_tenant

    test "logs an action and retrieves it", %{user: user} do
      {:ok, log} =
        Admin.log_action(user.id, "test.action", "user", user.id, %{foo: "bar"}, "127.0.0.1")

      assert log.action == "test.action"
      assert log.target_type == "user"
      assert log.ip_address == "127.0.0.1"

      {logs, total} = Admin.list_audit_logs()
      assert total >= 1
      assert Enum.any?(logs, &(&1.id == log.id))
    end

    test "filters audit logs by action type", %{user: user} do
      Admin.log_action(user.id, "user.deactivate", "user", user.id)
      Admin.log_action(user.id, "company.update", "tenant", user.id)

      {logs, _total} = Admin.list_audit_logs(action: "user.deactivate")
      assert Enum.all?(logs, &(&1.action == "user.deactivate"))
      refute Enum.any?(logs, &(&1.action == "company.update"))
    end
  end
end

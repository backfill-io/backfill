# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.AccountsTest do
  use Backfill.DataCase
  use Oban.Testing, repo: Backfill.Repo

  alias Backfill.Accounts

  import Backfill.AccountsFixtures
  alias Backfill.Accounts.User
  alias Backfill.Domains.Platform

  describe "get_user_by_email/1" do
    test "does not return the user if the email does not exist" do
      refute Accounts.get_user_by_email("unknown@example.com")
    end

    test "returns the user if the email exists" do
      %{id: id} = user = user_fixture()
      assert %User{id: ^id} = Accounts.get_user_by_email(user.email)
    end
  end

  describe "get_user!/1" do
    test "raises if id is not found" do
      # Use a valid UUID format that doesn't exist
      assert_raise Ecto.NoResultsError, fn ->
        Accounts.get_user!("00000000-0000-0000-0000-000000000000")
      end
    end

    test "returns the user with the given id" do
      %{id: id} = user = user_fixture()
      assert %User{id: ^id} = Accounts.get_user!(user.id)
    end
  end

  describe "register_user_with_tenant/1" do
    test "creates both user and tenant atomically" do
      email = unique_user_email()

      attrs = %{
        email: email,
        company_name: "Test Company",
        business_type: "llc",
        industry: "Technology / SaaS"
      }

      assert {:ok, %{user: user, tenant: tenant, tenant_user: tenant_user}} =
               Accounts.register_user_with_tenant(attrs)

      assert user.email == email
      # User-tenant relationship is via tenant_user membership
      assert tenant_user.user_id == user.id
      assert tenant_user.tenant_id == tenant.id
      assert tenant_user.role == :admin
      assert tenant.name == "Test Company"
      assert tenant.business_type == :llc
      assert tenant.industry == "Technology / SaaS"
      assert tenant.onboarding_step == :welcome

      refute_enqueued(
        worker: "Backfill.Workers.TrialLifecycleWorker",
        args: %{"tenant_id" => tenant.id, "email_key" => "trial_welcome"}
      )
    end

    test "generates unique slug from company name" do
      email = unique_user_email()

      attrs = %{
        email: email,
        company_name: "Acme Corp",
        business_type: "llc",
        industry: "Technology / SaaS"
      }

      assert {:ok, %{tenant: tenant}} = Accounts.register_user_with_tenant(attrs)
      assert tenant.slug == "acme-corp"
    end

    test "generates unique slug when company name conflicts" do
      # Create first tenant
      {:ok, %{tenant: tenant1}} =
        Accounts.register_user_with_tenant(%{
          email: unique_user_email(),
          company_name: "Duplicate Corp",
          business_type: "llc",
          industry: "Technology / SaaS"
        })

      assert tenant1.slug == "duplicate-corp"

      # Create second tenant with same name
      {:ok, %{tenant: tenant2}} =
        Accounts.register_user_with_tenant(%{
          email: unique_user_email(),
          company_name: "Duplicate Corp",
          business_type: "llc",
          industry: "Technology / SaaS"
        })

      # Should have different slugs with suffix
      assert tenant2.slug != tenant1.slug
      assert String.starts_with?(tenant2.slug, "duplicate-corp-")
    end

    test "returns error when email already taken" do
      existing_user = user_fixture()

      attrs = %{
        email: existing_user.email,
        company_name: "New Company",
        business_type: "llc",
        industry: "Technology / SaaS"
      }

      assert {:error, _} = Accounts.register_user_with_tenant(attrs)
    end

    test "returns error when email is invalid" do
      attrs = %{
        email: "not-an-email",
        company_name: "Test Company",
        business_type: "llc",
        industry: "Technology / SaaS"
      }

      assert {:error, _} = Accounts.register_user_with_tenant(attrs)
    end

    test "returns error when company_name is missing" do
      attrs = %{
        email: unique_user_email(),
        company_name: "",
        business_type: "llc",
        industry: "Technology / SaaS"
      }

      assert {:error, _} = Accounts.register_user_with_tenant(attrs)
    end
  end

  describe "sudo_mode?/2" do
    test "validates the authenticated_at time" do
      now = DateTime.utc_now()

      assert Accounts.sudo_mode?(%User{authenticated_at: DateTime.utc_now()})
      assert Accounts.sudo_mode?(%User{authenticated_at: DateTime.add(now, -19, :minute)})
      refute Accounts.sudo_mode?(%User{authenticated_at: DateTime.add(now, -21, :minute)})

      # minute override
      refute Accounts.sudo_mode?(
               %User{authenticated_at: DateTime.add(now, -11, :minute)},
               -10
             )

      # not authenticated
      refute Accounts.sudo_mode?(%User{})
    end
  end

  describe "change_user_email/3" do
    test "returns a user changeset" do
      assert %Ecto.Changeset{} = changeset = Accounts.change_user_email(%User{})
      assert changeset.required == [:email]
    end
  end

  describe "Native identity creation" do
    test "create_user_with_tenant_user/1 creates user and tenant_user" do
      {:ok, tenant} =
        Backfill.Tenants.create_tenant(%{
          name: "Native Test Company",
          business_type: :llc,
          industry: "Technology"
        })

      stytch_member_id = "member-test-#{System.unique_integer()}"

      attrs = %{
        email: unique_user_email(),
        stytch_member_id: stytch_member_id,
        tenant_id: tenant.id,
        first_name: "Test",
        last_name: "User"
      }

      assert {:ok, user, tenant_user} = Accounts.create_user_with_tenant_user(attrs)
      assert user.email == attrs.email
      assert user.first_name == "Test"
      assert user.last_name == "User"
      assert user.name == "Test User"
      # Native identity creation does not populate historical provider IDs.
      assert is_nil(tenant_user.stytch_member_id)
      assert tenant_user.tenant_id == tenant.id
      assert tenant_user.user_id == user.id

      refute_enqueued(
        worker: "Backfill.Workers.TrialLifecycleWorker",
        args: %{"tenant_id" => tenant.id, "email_key" => "trial_welcome"}
      )
    end
  end

  describe "update_user_profile/2" do
    test "updates user profile" do
      user = user_fixture()

      assert {:ok, updated} =
               Accounts.update_user_profile(user, %{first_name: "New", last_name: "Name"})

      assert updated.first_name == "New"
      assert updated.last_name == "Name"
      assert updated.name == "New Name"
    end

    test "validates name length" do
      user = user_fixture()
      long_name = String.duplicate("a", 150)

      assert {:error, changeset} =
               Accounts.update_user_profile(user, %{first_name: long_name, last_name: "Test"})

      assert "should be at most 100 character(s)" in errors_on(changeset).first_name
    end
  end

  describe "change_user_profile/2" do
    test "returns a changeset" do
      user = user_fixture()
      assert %Ecto.Changeset{} = Accounts.change_user_profile(user)
    end

    test "casts default_tenant_id and persists it" do
      {user, tenant, _tenant_user} = user_with_tenant_fixture()

      assert {:ok, updated} =
               Accounts.update_user_profile(user, %{
                 first_name: "Jane",
                 last_name: "Doe",
                 default_tenant_id: tenant.id
               })

      assert updated.default_tenant_id == tenant.id
    end

    test "clears default_tenant_id when set to nil" do
      {user, tenant, _tenant_user} = user_with_tenant_fixture()

      {:ok, user} =
        Accounts.update_user_profile(user, %{
          first_name: "Jane",
          last_name: "Doe",
          default_tenant_id: tenant.id
        })

      assert {:ok, cleared} =
               Accounts.update_user_profile(user, %{
                 first_name: "Jane",
                 last_name: "Doe",
                 default_tenant_id: nil
               })

      assert cleared.default_tenant_id == nil
    end
  end

  describe "count_tenants_for_user/1" do
    test "returns count of tenants a user belongs to" do
      user = user_fixture()
      assert Accounts.count_tenants_for_user(user.id) == 1
    end

    test "returns correct count when user has multiple tenants" do
      # Create first user with first tenant
      user = user_fixture()

      # Create second tenant and add user to it
      {:ok, tenant2} =
        Backfill.Tenants.create_tenant(%{
          name: "Second Company",
          business_type: :llc,
          industry: "Technology"
        })

      create_membership!(user, tenant2.id, :admin)

      assert Accounts.count_tenants_for_user(user.id) == 2
    end
  end

  describe "sole_admin_of_tenant?/2" do
    test "returns true when user is the only admin" do
      user = user_fixture()
      tenant_user = List.first(user.tenant_users)
      assert Accounts.sole_admin_of_tenant?(user.id, tenant_user.tenant_id)
    end

    test "returns false when there are multiple admins" do
      # Create first user with tenant
      user1 = user_fixture()
      tenant_user1 = List.first(user1.tenant_users)

      # Create second user and add as admin to the same tenant
      {:ok, user2} =
        Accounts.create_user(%{
          email: unique_user_email(),
          name: "Second Admin"
        })

      create_membership!(user2, tenant_user1.tenant_id, :admin)

      refute Accounts.sole_admin_of_tenant?(user1.id, tenant_user1.tenant_id)
      refute Accounts.sole_admin_of_tenant?(user2.id, tenant_user1.tenant_id)
    end

    test "returns false when user is just a member" do
      # Create admin user with tenant
      admin = user_fixture()
      tenant_user = List.first(admin.tenant_users)

      # Create second user as member
      {:ok, member} =
        Accounts.create_user(%{
          email: unique_user_email(),
          name: "Member"
        })

      create_membership!(member, tenant_user.tenant_id, :member)

      # Admin is still sole admin
      assert Accounts.sole_admin_of_tenant?(admin.id, tenant_user.tenant_id)
      # Member is not an admin
      refute Accounts.sole_admin_of_tenant?(member.id, tenant_user.tenant_id)
    end
  end

  describe "delete_user_account/1" do
    test "deletes user when user is sole admin - deletes tenant" do
      user = user_fixture()
      tenant_user = List.first(user.tenant_users)
      tenant_id = tenant_user.tenant_id

      # Verify user and tenant exist
      assert Accounts.get_user(user.id)
      assert {:ok, _} = Backfill.Tenants.get_tenant(tenant_id)

      # Delete the user account
      Phoenix.PubSub.subscribe(Backfill.PubSub, "user:#{user.id}")
      assert {:ok, _deleted_user} = Accounts.delete_user_account(user)
      assert_receive {:force_logout, user_id}
      assert user_id == user.id

      # User should be deleted
      refute Accounts.get_user(user.id)

      # Tenant should also be deleted (sole admin)
      assert {:error, :not_found} = Backfill.Tenants.get_tenant(tenant_id)
    end

    test "deletes user when user is not sole admin - removes membership, keeps tenant" do
      # Create first user with tenant
      admin = user_fixture()
      tenant_user = List.first(admin.tenant_users)
      tenant_id = tenant_user.tenant_id

      # Create second user as another admin
      {:ok, user2} =
        Accounts.create_user(%{
          email: unique_user_email(),
          name: "Second Admin"
        })

      create_membership!(user2, tenant_id, :admin)

      # Delete user2's account
      assert {:ok, _deleted_user} = Accounts.delete_user_account(user2)

      # User2 should be deleted
      refute Accounts.get_user(user2.id)

      # Tenant should still exist (admin user still there)
      assert {:ok, _} = Backfill.Tenants.get_tenant(tenant_id)

      # Original admin should still have access
      assert Accounts.count_tenants_for_user(admin.id) == 1
    end

    test "handles multiple tenants correctly" do
      # Create user with first tenant
      user = user_fixture()

      # Create second tenant where user is sole admin
      {:ok, tenant2} =
        Backfill.Tenants.create_tenant(%{
          name: "Second Company",
          business_type: :llc,
          industry: "Technology"
        })

      create_membership!(user, tenant2.id, :admin)

      # Create third tenant where user is not sole admin
      {:ok, tenant3} =
        Backfill.Tenants.create_tenant(%{
          name: "Third Company",
          business_type: :llc,
          industry: "Technology"
        })

      create_membership!(user, tenant3.id, :admin)

      # Create another admin for tenant3
      {:ok, other_user} =
        Accounts.create_user(%{
          email: unique_user_email(),
          name: "Other Admin"
        })

      create_membership!(other_user, tenant3.id, :admin)

      tenant1_id = List.first(user.tenant_users).tenant_id

      # Delete user account
      assert {:ok, _} = Accounts.delete_user_account(user)

      # User should be deleted
      refute Accounts.get_user(user.id)

      # Tenant1 and Tenant2 should be deleted (sole admin)
      assert {:error, :not_found} = Backfill.Tenants.get_tenant(tenant1_id)
      assert {:error, :not_found} = Backfill.Tenants.get_tenant(tenant2.id)

      # Tenant3 should still exist (had another admin)
      assert {:ok, _} = Backfill.Tenants.get_tenant(tenant3.id)
    end

    for role <- [:viewer, :member, :admin] do
      test "deletes a #{role} from every shared company without a leftover tenant scope" do
        role = unquote(role)
        {owner, tenant, _, _} = user_with_role_fixture(:admin)
        {other_owner, other_tenant, _, _} = user_with_role_fixture(:admin)
        {user, _} = add_user_to_tenant(tenant, role: role)
        create_membership!(user, other_tenant.id, role)

        # Fixtures leave their tenant on the shared sandbox connection. A real
        # request starts without one, and RLS then hides the membership.
        Backfill.Repo.clear_tenant()

        assert {:ok, _} = Accounts.delete_user_account(Accounts.get_user(user.id))

        refute Accounts.get_user(user.id)
        assert Accounts.count_tenants_for_user(user.id) == 0

        for {admin, company} <- [{owner, tenant}, {other_owner, other_tenant}] do
          assert {:ok, _} = Backfill.Tenants.get_tenant(company.id)
          assert Accounts.count_tenants_for_user(admin.id) == 1
        end
      end
    end
  end

  defp create_membership!(user, tenant_id, role) do
    Platform.create_tenant_user!(
      %{
        user_id: user.id,
        tenant_id: tenant_id,
        role: role
      },
      tenant: tenant_id
    )
  end
end

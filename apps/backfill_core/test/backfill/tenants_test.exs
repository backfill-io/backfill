# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.TenantsTest do
  use Backfill.DataCase

  alias Backfill.Actor
  alias Backfill.Domains.{Ledger, Platform}
  alias Backfill.Resources.Tenant
  alias Backfill.Tenants
  import Backfill.TenantsFixtures

  describe "list_tenants/1" do
    test "returns tenants sorted alphabetically" do
      tenant_fixture(%{name: "Globex"})
      tenant_fixture(%{name: "Acme"})

      assert Enum.map(Tenants.list_tenants(), & &1.name) == ["Acme", "Globex"]
    end

    test "filters by search term" do
      tenant_fixture(%{name: "Acme"})
      tenant_fixture(%{name: "Globex"})

      assert Enum.map(Tenants.list_tenants(search: "glob"), & &1.name) == ["Globex"]
    end
  end

  describe "create_tenant/1" do
    test "auto-generates slug when omitted" do
      assert {:ok, tenant} = Tenants.create_tenant(%{"name" => "New Tenant"})
      assert tenant.slug == "new-tenant"
      assert tenant.currency_capability == :single_currency
    end

    test "validates format" do
      {:error, error} = Tenants.create_tenant(%{"name" => "Tenant", "slug" => "BAD SLUG"})
      assert Exception.message(error) =~ "must match the pattern"
    end
  end

  describe "update_tenant_functional_currency" do
    test "the currency lock does not require a writer to read the ledger" do
      post_journal_entry!(tenant_fixture())
      tenant = tenant_fixture()
      writer = Actor.for_api_client(tenant, scopes: ["finance:write"])
      opts = [actor: writer, tenant: tenant.id, authorize?: true]
      assert {:error, %Ash.Error.Forbidden{}} = Ledger.list_journal_entries(opts)

      # Only wildcard admins can invoke the action today. Exercise its hooks with the narrower
      # writer scope so a finance:read dependency in either internal read is observable.
      changeset =
        Ash.Changeset.for_update(
          tenant,
          :update_functional_currency,
          %{functional_currency: "EUR"},
          opts
        )

      check_lock = fn ->
        Ash.Changeset.with_hooks(changeset, fn
          %{valid?: true} = checked -> {:ok, checked.data}
          invalid -> {:error, invalid.errors}
        end)
      end

      assert {:ok, _, _, _} = check_lock.()
      post_journal_entry!(tenant)
      assert {:error, errors} = check_lock.()

      assert Exception.message(Ash.Error.to_error_class(errors)) =~
               "cannot change after the first posted journal entry"
    end

    test "an admin can change currency until the tenant's first posting" do
      tenant = tenant_fixture(%{functional_currency: "eur"})
      assert tenant.functional_currency == "EUR"
      actor = Actor.new(nil, tenant, %{role: :admin})
      opts = [actor: actor, tenant: tenant.id, authorize?: true]

      updated =
        Platform.update_tenant_functional_currency!(tenant, %{functional_currency: "gbp"}, opts)

      assert updated.functional_currency == "GBP"

      post_journal_entry!(tenant)

      assert_raise Ash.Error.Invalid,
                   ~r/cannot change after the first posted journal entry/,
                   fn ->
                     Platform.update_tenant_functional_currency!(
                       updated,
                       %{functional_currency: "USD"},
                       opts
                     )
                   end

      assert %{functional_currency: "GBP"} = Platform.get_tenant!(tenant.id, tenant: tenant.id)
    end

    test "a finance writer without admin:write cannot change currency" do
      tenant = tenant_fixture()
      actor = Actor.for_api_client(tenant, scopes: ["finance:write"])

      assert {:error, %Ash.Error.Forbidden{}} =
               Platform.update_tenant_functional_currency(tenant, %{functional_currency: "EUR"},
                 actor: actor,
                 tenant: tenant.id,
                 authorize?: true
               )

      assert %{functional_currency: "USD"} = Platform.get_tenant!(tenant.id, tenant: tenant.id)
    end
  end

  test "atomic tenant updates refresh RLS context outside a transaction" do
    tenant = tenant_fixture()
    actor = Actor.new(nil, tenant, %{role: :admin})
    handler = {__MODULE__, make_ref()}
    caller = self()

    # The sandbox keeps transaction-local settings alive. Model production,
    # where a setting made outside a real transaction expires before the write.
    :telemetry.attach(
      handler,
      [:backfill, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == caller and not Repo.in_transaction?() and
             metadata.query == "SELECT set_config('app.current_tenant', $1, true)" do
          Repo.clear_tenant()
        end
      end,
      nil
    )

    try do
      with_rls_role(fn ->
        for previous_tenant <- ["", Ecto.UUID.generate()] do
          Repo.put_tenant(previous_tenant)
          Process.delete(:current_tenant)

          assert {:ok, updated} =
                   Tenants.update_tenant(
                     tenant,
                     %{onboarding_step: :complete, onboarding_completed_at: DateTime.utc_now()},
                     actor: actor
                   )

          assert updated.onboarding_step == :complete
          assert updated.onboarding_completed_at
        end

        # An explicit transaction's tenant takes precedence over process state.
        Repo.with_tenant(Ecto.UUID.generate(), fn ->
          query = from(row in Tenant, where: row.id == ^tenant.id)
          assert {0, _} = Repo.update_all(query, set: [name: "Wrong tenant"])
          assert {0, _} = Repo.delete_all(query)
        end)
      end)
    after
      :telemetry.detach(handler)
    end
  end

  describe "delete_tenant/1" do
    test "tenant mutations use Tenant.id as the FORCE RLS context" do
      tenant = tenant_fixture(%{name: "RLS Tenant Mutation"})
      foreign_tenant = tenant_fixture(%{name: "Foreign RLS Context"})

      with_rls_role(fn ->
        Process.put(:current_tenant, foreign_tenant.id)

        assert {:ok, transitioned} =
                 Platform.transition_tenant_currency_capability(
                   tenant,
                   :foreign_documents,
                   tenant: tenant.id,
                   authorize?: false
                 )

        assert transitioned.currency_capability == :foreign_documents

        assert {:ok, renamed} =
                 Tenants.update_tenant(transitioned, %{name: "RLS Tenant Renamed"})

        assert renamed.name == "RLS Tenant Renamed"

        assert {:ok, configured} =
                 Tenants.update_tenant(renamed, %{posting_mode: :require_approval})

        assert configured.posting_mode == :require_approval

        assert {:ok, updated} =
                 Tenants.set_closing_date(configured, %{
                   books_closed_through: ~D[2026-06-30],
                   closing_date_enforcement: :hard_block
                 })

        assert updated.books_closed_through == ~D[2026-06-30]
        assert Process.get(:current_tenant) == foreign_tenant.id
        assert {:ok, deleted} = Tenants.delete_tenant(updated)
        assert deleted.id == tenant.id
      end)

      assert {:error, :not_found} = Tenants.get_tenant(tenant.id)
    end

    test "deletes a tenant" do
      tenant = tenant_fixture(%{name: "To Delete"})

      assert {:ok, deleted} = Tenants.delete_tenant(tenant)
      assert deleted.id == tenant.id

      # Verify tenant is gone
      assert {:error, :not_found} = Tenants.get_tenant(tenant.id)
    end

    test "deletes a tenant with associated finance data (cascade)" do
      tenant = tenant_fixture(%{name: "Cascade Test", with_default_chart: true})

      # Verify chart of accounts was created
      Repo.put_tenant(tenant.id)
      accounts = Backfill.Domains.Ledger.list_accounts_by_type!("asset", tenant: tenant.id)
      assert length(accounts) > 0, "Expected accounts to be created"
      Repo.clear_tenant()

      # Delete the tenant - should cascade delete all associated data
      assert {:ok, _deleted} = Tenants.delete_tenant(tenant)

      # Verify tenant is gone
      assert {:error, :not_found} = Tenants.get_tenant(tenant.id)
    end
  end

  defp post_journal_entry!(tenant) do
    Repo.put_tenant(tenant.id)

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        entry_date: ~D[2026-07-10],
        status: :posted,
        approval_status: :approved,
        lines: []
      },
      tenant: tenant.id,
      authorize?: false
    )
  end
end

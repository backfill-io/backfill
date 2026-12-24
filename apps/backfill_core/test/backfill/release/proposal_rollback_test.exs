# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Release.ProposalRollbackTest do
  use Backfill.DataCase, async: false

  alias Backfill.{AccountsFixtures, ApiClientsFixtures, TenantsFixtures}
  alias Backfill.ApiClients.ApiClient
  alias Backfill.FinancialProposals.Workspace.Store.{Batch, Request}
  alias Backfill.Test.MaintenanceRepo

  @moduletag maintenance_sandbox: :owner
  @opts [migration_lock: false, skip_table_creation: true, log: false]
  @profiles {20_261_222_214_900, "purpose_bound_api_keys"}
  @batches {20_261_222_213_900, "proposal_batches"}

  test "sequential rollback restores exactly the pre-proposal release" do
    path = Ecto.Migrator.migrations_path(Repo)
    migrations = Ecto.Migrator.migrations(MaintenanceRepo, path, @opts)
    {:up, first, _} = Enum.find(migrations, &(elem(&1, 2) == "financial_proposals"))

    sources = for {:up, version, name} <- migrations, version >= first, do: load({version, name})

    # Release.rollback/2 uses Ecto's inclusive :to. The last migration of
    # the previous release must still be installed when this finishes.
    Ecto.Migrator.run(MaintenanceRepo, sources, :down, [to: first] ++ @opts)

    assert Repo.query!("SELECT version FROM schema_migrations ORDER BY version").rows == [
             [20_261_204_010_000],
             [20_261_204_010_100],
             [20_261_204_010_200],
             [20_261_204_010_300],
             [20_261_209_214_601],
             [20_261_210_003_958],
             [20_261_210_182_822],
             [20_261_211_060_000],
             [20_261_216_231_500]
           ]
  end

  test "rollback cannot silently turn a purpose-bound key into a legacy key" do
    client = ApiClientsFixtures.trial_operator_reader(TenantsFixtures.tenant_fixture())

    assert_raise Postgrex.Error, ~r/api_clients_rollback_requires_legacy_profiles/, fn ->
      rollback(@profiles)
    end

    assert Repo.get!(ApiClient, client.id).profile == "operator"
  end

  test "rollback preserves batches and their execution receipts" do
    tenant = TenantsFixtures.tenant_fixture()
    item_id = Ecto.UUID.generate()
    receipts = %{item_id => %{"status" => "applied", "document_id" => Ecto.UUID.generate()}}

    batch =
      Repo.insert!(%Batch{
        tenant_id: tenant.id,
        owner_id: AccountsFixtures.user_fixture().id,
        title: "Review",
        item_ids: [item_id],
        outcomes: receipts
      })

    request =
      Repo.insert!(%Request{
        tenant_id: tenant.id,
        owner_id: batch.owner_id,
        batch_id: batch.id,
        operation: "execute",
        key_hash: "key",
        request_hash: "request",
        receipts: receipts
      })

    assert_raise Postgrex.Error, ~r/proposal_batch(es|_requests)_rollback_requires_empty/, fn ->
      rollback(@batches)
    end

    assert Repo.reload!(batch).outcomes == receipts
    assert Repo.reload!(request).receipts == receipts
  end

  test "unused features can be rolled back without losing legacy keys" do
    client = ApiClientsFixtures.api_client_fixture()

    assert :ok = rollback(@profiles)
    assert :ok = rollback(@batches)

    assert Repo.exists?(from(c in ApiClient, where: c.id == ^client.id))

    assert [[nil, nil]] =
             Repo.query!(
               "SELECT to_regclass('proposal_batches'), to_regclass('proposal_batch_requests')"
             ).rows
  end

  defp rollback(source) do
    {version, migration} = load(source)
    Ecto.Migrator.down(MaintenanceRepo, version, migration, @opts)
  end

  defp load({version, file}) do
    migration = Module.concat(Backfill.Repo.Migrations, Macro.camelize(file))

    unless Code.ensure_loaded?(migration) do
      path = Ecto.Migrator.migrations_path(Repo)
      Code.require_file(Path.join(path, "#{version}_#{file}.exs"))
    end

    {version, migration}
  end
end

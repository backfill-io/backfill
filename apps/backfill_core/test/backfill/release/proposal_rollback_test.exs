# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Release.ProposalRollbackTest do
  use Backfill.DataCase, async: false

  alias Backfill.ApiClients.ApiClient
  alias Backfill.{ApiClientsFixtures, TenantsFixtures}
  alias Backfill.FinancialProposals.Workspace.Store.{Batch, Request}
  alias Backfill.Test.MaintenanceRepo

  @moduletag maintenance_sandbox: :owner
  @profiles {20_261_222_214_900, Backfill.Repo.Migrations.PurposeBoundApiKeys,
             "purpose_bound_api_keys"}
  @batches {20_261_222_213_900, Backfill.Repo.Migrations.ProposalBatches, "proposal_batches"}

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
        owner_id: Ecto.UUID.generate(),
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

  defp rollback({version, migration, file}) do
    unless Code.ensure_loaded?(migration) do
      path = Ecto.Migrator.migrations_path(Repo)
      Code.require_file(Path.join(path, "#{version}_#{file}.exs"))
    end

    Ecto.Migrator.down(MaintenanceRepo, version, migration,
      migration_lock: false,
      skip_table_creation: true,
      log: false
    )
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.ProposalBatches do
  use Ecto.Migration

  def up do
    create table(:proposal_batches, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:tenant_id, :uuid, null: false)
      add(:owner_id, references(:users, type: :uuid, on_delete: :delete_all), null: false)
      add(:title, :text, null: false)
      add(:revision, :integer, null: false, default: 1)
      add(:item_ids, {:array, :uuid}, null: false, default: [])
      add(:preview, :map)
      add(:execution_id, :uuid)
      add(:outcomes, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:proposal_batches, [:tenant_id, :owner_id, :updated_at]))
    create(unique_index(:proposal_batches, [:tenant_id, :owner_id, :id]))

    create table(:proposal_batch_requests, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:tenant_id, :uuid, null: false)
      add(:owner_id, :uuid, null: false)

      add(
        :batch_id,
        references(:proposal_batches,
          type: :uuid,
          with: [tenant_id: :tenant_id, owner_id: :owner_id],
          on_delete: :delete_all
        ),
        null: false
      )

      add(:key_hash, :text, null: false)
      add(:request_hash, :text, null: false)
      add(:operation, :text, null: false)
      add(:approval, :map)
      add(:receipts, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:proposal_batch_requests, [:tenant_id, :owner_id, :key_hash]))

    for name <- ~w(proposal_batches proposal_batch_requests) do
      execute("ALTER TABLE #{name} ENABLE ROW LEVEL SECURITY")
      execute("ALTER TABLE #{name} FORCE ROW LEVEL SECURITY")

      execute(
        "CREATE POLICY tenant_isolation ON #{name} USING (tenant_id::text = current_setting('app.current_tenant', true))"
      )
    end
  end

  def down do
    # PostgreSQL validates constraints across all tenants even under FORCE RLS.
    # Keep both tables locked until the migration commits or rolls back.
    create(
      constraint(:proposal_batches, :proposal_batches_rollback_requires_empty, check: "false")
    )

    create(
      constraint(:proposal_batch_requests, :proposal_batch_requests_rollback_requires_empty,
        check: "false"
      )
    )

    drop(table(:proposal_batch_requests))
    drop(table(:proposal_batches))
  end
end

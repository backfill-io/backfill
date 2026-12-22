# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.ProposalBatches do
  use Ecto.Migration

  def change do
    create table(:proposal_batches, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:tenant_id, :uuid, null: false)
      add(:owner_id, :uuid, null: false)
      add(:title, :text, null: false)
      add(:revision, :integer, null: false, default: 1)
      add(:item_ids, {:array, :uuid}, null: false, default: [])
      add(:preview, :map)
      add(:execution_id, :uuid)
      add(:outcomes, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:proposal_batches, [:tenant_id, :owner_id, :updated_at]))

    create table(:proposal_batch_requests, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:tenant_id, :uuid, null: false)
      add(:owner_id, :uuid, null: false)
      add(:batch_id, references(:proposal_batches, type: :uuid), null: false)
      add(:key_hash, :text, null: false)
      add(:request_hash, :text, null: false)
      add(:operation, :text, null: false)
      add(:approval, :map)
      add(:receipts, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:proposal_batch_requests, [:tenant_id, :owner_id, :key_hash]))

    for name <- ~w(proposal_batches proposal_batch_requests) do
      execute(
        "ALTER TABLE #{name} ENABLE ROW LEVEL SECURITY",
        "ALTER TABLE #{name} DISABLE ROW LEVEL SECURITY"
      )

      execute(
        "ALTER TABLE #{name} FORCE ROW LEVEL SECURITY",
        "ALTER TABLE #{name} NO FORCE ROW LEVEL SECURITY"
      )

      execute(
        "CREATE POLICY tenant_isolation_#{name} ON #{name} USING (tenant_id::text = current_setting('app.current_tenant', true))",
        "DROP POLICY tenant_isolation_#{name} ON #{name}"
      )
    end
  end
end

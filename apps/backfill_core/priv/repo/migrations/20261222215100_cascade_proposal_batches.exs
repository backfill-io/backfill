# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.CascadeProposalBatches do
  use Ecto.Migration

  def change do
    for table <- [:proposal_batches, :proposal_batch_requests] do
      execute(
        "ALTER TABLE #{table} ADD CONSTRAINT #{table}_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES tenants(id) ON DELETE CASCADE",
        "ALTER TABLE #{table} DROP CONSTRAINT #{table}_tenant_id_fkey"
      )
    end
  end
end

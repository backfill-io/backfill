# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.IndexProposalBatchRequests do
  use Ecto.Migration

  # Deleting a batch checks its requests, which had no index to find them by.
  def change do
    create(index(:proposal_batch_requests, [:batch_id]))
  end
end

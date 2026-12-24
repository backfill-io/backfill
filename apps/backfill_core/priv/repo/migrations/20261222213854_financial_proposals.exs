# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.FinancialProposals do
  use Ecto.Migration

  def up do
    # A constant default covers existing rows and inserts from older application versions.
    alter table(:assistant_proposals) do
      add(:origin, :text, null: false, default: "assistant")
      add(:proposed_by_id, :uuid)
      add(:approved_by_id, :uuid)
      modify(:conversation_id, :uuid, null: true)
      modify(:message_id, :uuid, null: true)
    end

    create(
      constraint(:assistant_proposals, :assistant_proposals_origin_check,
        check: """
        (origin = 'assistant' AND conversation_id IS NOT NULL AND message_id IS NOT NULL)
        OR (origin = 'manual' AND kind = 'payment' AND proposed_by_id IS NOT NULL
            AND conversation_id IS NULL AND message_id IS NULL)
        """
      )
    )
  end

  def down do
    # A validated constraint checks every tenant under forced RLS and holds the table
    # lock until commit. Refuse rollback if it would discard attribution or manual reviews.
    create(
      constraint(:assistant_proposals, :assistant_proposals_rollback_requires_legacy_rows,
        check: """
        origin = 'assistant' AND proposed_by_id IS NULL AND approved_by_id IS NULL
        AND status IN ('draft', 'complete')
        """
      )
    )

    drop(constraint(:assistant_proposals, :assistant_proposals_rollback_requires_legacy_rows))
    drop(constraint(:assistant_proposals, :assistant_proposals_origin_check))

    alter table(:assistant_proposals) do
      modify(:message_id, :uuid, null: false)
      modify(:conversation_id, :uuid, null: false)
      remove(:approved_by_id)
      remove(:proposed_by_id)
      remove(:origin)
    end
  end
end

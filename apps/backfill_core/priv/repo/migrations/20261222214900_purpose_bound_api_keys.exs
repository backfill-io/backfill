# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.PurposeBoundApiKeys do
  use Ecto.Migration

  def up do
    alter table(:api_clients) do
      add(:profile, :text, null: false, default: "legacy")
    end

    create(
      constraint(:api_clients, :api_client_profile,
        check: "profile IN ('legacy','private_agent','detailed_agent','submission','operator')"
      )
    )
  end

  def down do
    # Dropping a purpose-bound profile would remove restrictions on the key.
    create(
      constraint(:api_clients, :api_clients_rollback_requires_legacy_profiles,
        check: "profile = 'legacy'"
      )
    )

    drop(constraint(:api_clients, :api_clients_rollback_requires_legacy_profiles))
    drop(constraint(:api_clients, :api_client_profile))

    alter table(:api_clients) do
      remove(:profile)
    end
  end
end

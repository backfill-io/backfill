# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.PurposeBoundApiKeys do
  use Ecto.Migration

  def change do
    alter table(:api_clients) do
      add(:profile, :text, null: false, default: "legacy")
    end

    create(
      constraint(:api_clients, :api_client_profile,
        check: "profile IN ('legacy','private_agent','detailed_agent','submission','operator')"
      )
    )
  end
end

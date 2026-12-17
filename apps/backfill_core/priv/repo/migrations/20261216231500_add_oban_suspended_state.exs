# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.AddObanSuspendedState do
  use Ecto.Migration

  # Oban checks suspended jobs for uniqueness and metrics. Fresh installs already
  # have this label, while existing v11 databases need it added explicitly.
  def up do
    execute("""
    ALTER TYPE public.oban_job_state
    ADD VALUE IF NOT EXISTS 'suspended' BEFORE 'scheduled'
    """)
  end

  # PostgreSQL cannot drop an enum label in place. Leave jobs and their states intact.
  def down, do: :ok
end

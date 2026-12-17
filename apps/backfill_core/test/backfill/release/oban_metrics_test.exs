# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Release.ObanMetricsTest do
  use Backfill.DataCase, async: false

  alias Backfill.Test.MaintenanceRepo
  alias Backfill.Workers.RunPoliciesWorker
  alias Ecto.Adapters.SQL

  @version 20_261_216_231_500
  @migration Backfill.Repo.Migrations.AddObanSuspendedState
  @opts [migration_lock: false, skip_table_creation: true, log: false]

  @tag maintenance_sandbox: :owner
  test "a restricted enum owner can add suspended without upgrading the Oban schema" do
    make_migration_pending()
    before_version = Oban.Migration.migrated_version(repo: Repo)

    # Simulate a pre-upgrade database inside the sandbox transaction.
    Repo.query!("ALTER TYPE public.oban_job_state RENAME VALUE 'suspended' TO 'old_label'")
    assert :ok = migrate_as_restricted_owner()

    # Inspect the catalog because a new enum label cannot be used before commit.
    assert [["suspended"], ["scheduled"]] =
             Repo.query!("""
             SELECT enumlabel FROM pg_enum
             WHERE enumtypid = 'public.oban_job_state'::regtype
               AND enumlabel IN ('suspended', 'scheduled')
             ORDER BY enumsortorder
             """).rows

    assert Oban.Migration.migrated_version(repo: Repo) == before_version
  end

  test "the application role can deduplicate a suspended job" do
    SQL.query!(Repo, "SET LOCAL ROLE backfill_app", [])

    args = %{tenant_id: Ecto.UUID.generate()}
    job = Oban.insert!(RunPoliciesWorker.new(args))
    Repo.update!(Ecto.Changeset.change(job, state: "suspended"))

    assert Oban.insert!(RunPoliciesWorker.new(args)).id == job.id
  end

  test "the application role can collect job estimates without schema creation privileges" do
    SQL.query!(Repo, "SET LOCAL ROLE backfill_app", [])

    assert [[false]] =
             SQL.query!(Repo, "SELECT has_schema_privilege(current_user, 'public', 'CREATE')", []).rows

    assert [[estimate]] =
             SQL.query!(Repo, "SELECT public.oban_count_estimate('available', 'default')", []).rows

    assert is_integer(estimate)
  end

  defp make_migration_pending do
    unless Code.ensure_loaded?(@migration) do
      path = Ecto.Migrator.migrations_path(Repo)
      Code.require_file(Path.join(path, "#{@version}_add_oban_suspended_state.exs"))
    end

    assert :ok = Ecto.Migrator.down(MaintenanceRepo, @version, @migration, @opts)
  end

  defp migrate_as_restricted_owner do
    Repo.query!("ALTER TYPE public.oban_job_state OWNER TO backfill_app")
    Repo.query!("SET LOCAL ROLE backfill_app")

    assert [[false]] =
             Repo.query!("SELECT has_schema_privilege(current_user, 'public', 'CREATE')").rows

    Ecto.Migrator.up(MaintenanceRepo, @version, @migration, @opts)
  end
end

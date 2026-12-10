# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.SnapshotGlAccountType do
  use Ecto.Migration

  def up do
    alter table(:finance_bank_reconciliations) do
      add(:gl_account_type, :text)
    end

    # Legacy statements used their account's current type whenever the report was opened.
    execute("""
    DO $$
    DECLARE company uuid;
    BEGIN
      PERFORM set_config('app.cross_tenant_lookup', 'true', true);
      FOR company IN SELECT id FROM tenants LOOP
        PERFORM set_config('app.current_tenant', company::text, true);
        UPDATE finance_bank_reconciliations s
           SET gl_account_type = COALESCE(a.type, 'unclassified')
          FROM finance_accounts a
         WHERE s.tenant_id = company AND a.tenant_id = company
           AND s.gl_account_id = a.id AND s.bank_account_id IS NULL;
      END LOOP;
    END $$;
    """)
  end

  def down do
    alter table(:finance_bank_reconciliations) do
      remove(:gl_account_type)
    end
  end
end

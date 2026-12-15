# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Repo.Migrations.AlignBankInboxBadge do
  use Ecto.Migration

  def up do
    execute(
      navigation_badges(
        "'expense', 'credit_card_charge', 'bank_fee', 'refund', 'credit_card_credit'",
        "'deposit', 'invoice_payment'"
      )
    )
  end

  def down do
    execute(
      navigation_badges(
        "'expense', 'credit_card_charge', 'bank_fee'",
        "'deposit', 'refund', 'invoice_payment', 'credit_card_credit'"
      )
    )
  end

  defp navigation_badges(expense_types, revenue_types) do
    """
    CREATE OR REPLACE FUNCTION public.backfill_navigation_badges(company uuid, recipient uuid)
    RETURNS TABLE(open_inbox_count bigint, unread_notification_count bigint)
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
    DECLARE
      -- Function-level SET on a custom parameter requires extra privileges.
      previous_tenant text := current_setting('app.current_tenant', true);
    BEGIN
      PERFORM set_config('app.current_tenant', company::text, true);

      RETURN QUERY SELECT
        (SELECT count(*) FROM public.inbox_tasks
          WHERE tenant_id = company AND status IN ('open', 'in_progress'))
        +
        (SELECT count(*) FROM public.finance_bank_transactions
          WHERE tenant_id = company AND status = 'pending' AND (
            transaction_type IS NULL OR transaction_type IN ('', 'other')
            OR (transaction_type IN (#{expense_types}) AND expense_account_id IS NULL)
            OR (transaction_type IN (#{revenue_types}) AND revenue_account_id IS NULL)
            OR (transaction_type IN ('transfer_in', 'transfer_out', 'credit_card_payment')
                AND transfer_account_id IS NULL)
          )),
        (SELECT count(*) FROM public.notifications
          WHERE tenant_id = company AND recipient IS NOT NULL
            AND (user_id = recipient OR user_id IS NULL) AND read_at IS NULL);
      PERFORM set_config('app.current_tenant', coalesce(previous_tenant, ''), true);
    END
    $$;
    """
  end
end

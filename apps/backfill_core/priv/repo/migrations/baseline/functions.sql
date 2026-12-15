-- Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

DO $baseline$
BEGIN
CREATE FUNCTION public.backfill_navigation_badges(company uuid, recipient uuid) RETURNS TABLE(open_inbox_count bigint, unread_notification_count bigint)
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
        OR (transaction_type IN ('expense', 'credit_card_charge', 'bank_fee')
            AND expense_account_id IS NULL)
        OR (transaction_type IN ('deposit', 'refund', 'invoice_payment', 'credit_card_credit')
            AND revenue_account_id IS NULL)
        OR (transaction_type IN ('transfer_in', 'transfer_out', 'credit_card_payment')
            AND transfer_account_id IS NULL)
      )),
    (SELECT count(*) FROM public.notifications
      WHERE tenant_id = company AND recipient IS NOT NULL
        AND (user_id = recipient OR user_id IS NULL) AND read_at IS NULL);
  PERFORM set_config('app.current_tenant', coalesce(previous_tenant, ''), true);
END
$$;

CREATE FUNCTION public.backfill_scoped_row(prototype anyelement, company uuid, record_id uuid, standalone boolean) RETURNS SETOF anyelement
    LANGUAGE plpgsql ROWS 1
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $_$
DECLARE
  previous_tenant text := current_setting('app.current_tenant', true);
BEGIN
  PERFORM set_config('app.current_tenant', company::text, true);
  -- regtype renders the supplied row type as a quoted SQL identifier.
  -- Both UUID values remain bound parameters and the caller's RLS applies.
  RETURN QUERY EXECUTE format('SELECT r.* FROM %s r WHERE r.id = $1 AND r.tenant_id = $2',
                              pg_typeof(prototype))
    USING record_id, company;
  IF standalone THEN
    PERFORM set_config('app.current_tenant', '', false);
  ELSE
    PERFORM set_config('app.current_tenant', coalesce(previous_tenant, ''), true);
  END IF;
END
$_$;

CREATE FUNCTION public.check_canonical_version_immutable_fields() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF OLD.id IS DISTINCT FROM NEW.id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: id';
  END IF;
  IF OLD.tenant_id IS DISTINCT FROM NEW.tenant_id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: tenant_id';
  END IF;
  IF OLD.document_id IS DISTINCT FROM NEW.document_id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: document_id';
  END IF;
  IF OLD.document_type IS DISTINCT FROM NEW.document_type THEN
    RAISE EXCEPTION 'Cannot modify immutable field: document_type';
  END IF;

  IF OLD.payload_hash IS DISTINCT FROM NEW.payload_hash THEN
    RAISE EXCEPTION 'Cannot modify immutable field: payload_hash';
  END IF;
  IF OLD.canonical_content_hash IS DISTINCT FROM NEW.canonical_content_hash THEN
    RAISE EXCEPTION 'Cannot modify immutable field: canonical_content_hash';
  END IF;
  IF OLD.canonical_content_hash_version IS DISTINCT FROM NEW.canonical_content_hash_version THEN
    RAISE EXCEPTION 'Cannot modify immutable field: canonical_content_hash_version';
  END IF;
  IF OLD.parent_version_id IS DISTINCT FROM NEW.parent_version_id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: parent_version_id';
  END IF;
  IF OLD.version_sequence IS DISTINCT FROM NEW.version_sequence THEN
    RAISE EXCEPTION 'Cannot modify immutable field: version_sequence';
  END IF;
  IF OLD.payload IS DISTINCT FROM NEW.payload THEN
    RAISE EXCEPTION 'Cannot modify immutable field: payload';
  END IF;
  IF OLD.inserted_at IS DISTINCT FROM NEW.inserted_at THEN
    RAISE EXCEPTION 'Cannot modify immutable field: inserted_at';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.check_quarantine_record_immutable_fields() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  -- Check if any immutable fields were modified
  IF OLD.id IS DISTINCT FROM NEW.id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: id';
  END IF;
  IF OLD.workflow IS DISTINCT FROM NEW.workflow THEN
    RAISE EXCEPTION 'Cannot modify immutable field: workflow';
  END IF;
  IF OLD.reason IS DISTINCT FROM NEW.reason THEN
    RAISE EXCEPTION 'Cannot modify immutable field: reason';
  END IF;
  IF OLD.details IS DISTINCT FROM NEW.details AND NOT (
    (COALESCE(NEW.details, '{}'::jsonb) - 'retry_count' - 'last_retry_error' - 'last_retried_at')
      IS NOT DISTINCT FROM
    (COALESCE(OLD.details, '{}'::jsonb) - 'retry_count' - 'last_retry_error' - 'last_retried_at')
    AND NEW.details ? 'retry_count'
    AND NEW.details ? 'last_retry_error'
    AND NEW.details ? 'last_retried_at'
  ) THEN
    RAISE EXCEPTION 'Cannot modify immutable field: details';
  END IF;
  IF OLD.payload IS DISTINCT FROM NEW.payload THEN
    RAISE EXCEPTION 'Cannot modify immutable field: payload';
  END IF;
  IF OLD.tenant_id IS DISTINCT FROM NEW.tenant_id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: tenant_id';
  END IF;
  IF OLD.inserted_at IS DISTINCT FROM NEW.inserted_at THEN
    RAISE EXCEPTION 'Cannot modify immutable field: inserted_at';
  END IF;

  -- Allow the update for mutable fields (status, resolved_at, resolved_by,
  -- resolution, retry metadata in details, updated_at)
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.check_workflow_execution_immutable_fields() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  -- Check if any immutable fields were modified
  IF OLD.id IS DISTINCT FROM NEW.id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: id';
  END IF;
  IF OLD.workflow IS DISTINCT FROM NEW.workflow THEN
    RAISE EXCEPTION 'Cannot modify immutable field: workflow';
  END IF;
  IF OLD.step IS DISTINCT FROM NEW.step THEN
    RAISE EXCEPTION 'Cannot modify immutable field: step';
  END IF;
  IF OLD.started_at IS DISTINCT FROM NEW.started_at THEN
    RAISE EXCEPTION 'Cannot modify immutable field: started_at';
  END IF;
  IF OLD.tenant_id IS DISTINCT FROM NEW.tenant_id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: tenant_id';
  END IF;
  IF OLD.inserted_at IS DISTINCT FROM NEW.inserted_at THEN
    RAISE EXCEPTION 'Cannot modify immutable field: inserted_at';
  END IF;

  -- Allow the update for mutable fields (status, finished_at, error, document_id, document_version_id, updated_at)
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.current_tenant_id() RETURNS text
    LANGUAGE sql STABLE
    AS $$
  SELECT NULLIF(current_setting('app.current_tenant', true), '');
$$;

CREATE FUNCTION public.guard_connector_containment_transition() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF OLD.containment_state = NEW.containment_state THEN
    IF (to_jsonb(OLD) - ARRAY['updated_at']) IS DISTINCT FROM
       (to_jsonb(NEW) - ARRAY['updated_at']) AND
       (to_jsonb(OLD) - ARRAY[
          'connector_extension_id', 'label', 'provider_account_id', 'provider_account_name',
          'secret_ref', 'settings',
          'stream_settings', 'oauth_metadata', 'oauth_connected_at', 'oauth_refreshed_at',
          'oauth_revoked_at', 'oauth_last_error', 'status', 'execution_mode', 'updated_at'
        ]) IS DISTINCT FROM
       (to_jsonb(NEW) - ARRAY[
          'connector_extension_id', 'label', 'provider_account_id', 'provider_account_name',
          'secret_ref', 'settings',
          'stream_settings', 'oauth_metadata', 'oauth_connected_at', 'oauth_refreshed_at',
          'oauth_revoked_at', 'oauth_last_error', 'status', 'execution_mode', 'updated_at'
        ]) THEN
      RAISE EXCEPTION 'Connector containment fields are immutable outside transitions';
    END IF;

    IF OLD.containment_state <> 'open' AND
       (NEW.status = 'active' OR NEW.connector_extension_id <> OLD.connector_extension_id) THEN
      RAISE EXCEPTION 'Contained connector cannot be reactivated or repinned';
    END IF;

    RETURN NEW;
  END IF;

  IF NEW.connector_extension_id <> OLD.connector_extension_id OR
     NOT (
       (OLD.containment_state = 'open' AND NEW.containment_state = 'fencing' AND
         NEW.fencing_token = OLD.fencing_token + 1 AND
         NEW.containment_sequence = OLD.containment_sequence + 1) OR
       (OLD.containment_state = 'fencing' AND NEW.containment_state = 'draining' AND
         NEW.fencing_token = OLD.fencing_token AND
         NEW.containment_sequence = OLD.containment_sequence + 1) OR
       (OLD.containment_state = 'draining' AND NEW.containment_state = 'contained' AND
         NEW.fencing_token = OLD.fencing_token AND
         NEW.containment_sequence = OLD.containment_sequence + 1)
     ) THEN
    RAISE EXCEPTION 'Invalid connector containment transition or fencing token';
  END IF;

  IF OLD.containment_state = 'open' AND NOT EXISTS (
    SELECT 1
    FROM ledger_incidents AS incident
    WHERE incident.tenant_id = NEW.tenant_id
      AND incident.id = NEW.active_ledger_incident_id
      AND incident.connector_connection_id = NEW.id
      AND incident.current_connector_extension_id = NEW.connector_extension_id
      AND incident.state = 'requested'
  ) THEN
    RAISE EXCEPTION 'Connector containment lacks requested incident authority';
  END IF;

  IF OLD.containment_state <> 'open' AND
     NEW.active_ledger_incident_id IS DISTINCT FROM OLD.active_ledger_incident_id THEN
    RAISE EXCEPTION 'Connector containment incident authority cannot change';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.preserve_ledger_incident_origin() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF (to_jsonb(OLD) - ARRAY[
        'state', 'connector_fencing_token', 'scope_digest', 'failure_code',
        'failure_details', 'transition_sequence', 'transitioned_at', 'contained_at',
        'scope_ready_at', 'updated_at'
      ]) IS DISTINCT FROM
     (to_jsonb(NEW) - ARRAY[
        'state', 'connector_fencing_token', 'scope_digest', 'failure_code',
        'failure_details', 'transition_sequence', 'transitioned_at', 'contained_at',
        'scope_ready_at', 'updated_at'
      ]) THEN
    RAISE EXCEPTION 'Ledger incident origin fields are immutable';
  END IF;

  IF NEW.transition_sequence <> OLD.transition_sequence + 1 OR
     NEW.transitioned_at < OLD.transitioned_at OR
     NOT (
       (OLD.state = 'requested' AND NEW.state IN ('containing', 'failed')) OR
       (OLD.state = 'containing' AND NEW.state IN ('contained', 'failed')) OR
       (OLD.state = 'contained' AND NEW.state IN ('scope_resolving', 'failed')) OR
       (OLD.state = 'scope_resolving' AND NEW.state IN ('scope_ready', 'failed'))
     ) THEN
    RAISE EXCEPTION 'Invalid ledger incident lifecycle transition';
  END IF;

  IF NEW.state <> 'failed' AND NOT EXISTS (
    SELECT 1
    FROM connector_connections AS connection
    WHERE connection.tenant_id = NEW.tenant_id
      AND connection.id = NEW.connector_connection_id
      AND connection.active_ledger_incident_id = NEW.id
      AND connection.fencing_token = NEW.connector_fencing_token
      AND (
        (NEW.state = 'containing' AND
          connection.containment_state IN ('fencing', 'draining', 'contained')) OR
        (NEW.state IN ('contained', 'scope_resolving', 'scope_ready') AND
          connection.containment_state = 'contained')
      )
  ) THEN
    RAISE EXCEPTION 'Ledger incident transition lacks connector fencing authority';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.prevent_audit_log_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'UPDATE on audit_logs is not permitted. Audit logs are immutable.';
END;
$$;

CREATE FUNCTION public.prevent_bank_transaction_mutation_attempt_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'bank_transaction_mutation_attempts are immutable';
END;
$$;

CREATE FUNCTION public.prevent_delete() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'Deletion of audit log records is not permitted. Table: %',
    TG_TABLE_NAME;
END;
$$;

CREATE FUNCTION public.prevent_delete_unless_cascade() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  -- If the tenant no longer exists, this is a cascade delete - allow it
  IF NOT EXISTS (SELECT 1 FROM tenants WHERE id = OLD.tenant_id) THEN
    RETURN OLD;
  END IF;

  -- Otherwise, block the delete
  RAISE EXCEPTION 'Deletion of audit log records is not permitted. Table: %', TG_TABLE_NAME;
END;
$$;

CREATE FUNCTION public.prevent_mutation_provenance_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'Mutation provenance records are immutable. Table: %', TG_TABLE_NAME;
END;
$$;

CREATE FUNCTION public.protect_canonical_version_mutation_identity() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF OLD.mutation_id IS DISTINCT FROM NEW.mutation_id THEN
    RAISE EXCEPTION 'Cannot modify immutable field: mutation_id';
  END IF;

  IF OLD.provenance_coverage_state IS DISTINCT FROM NEW.provenance_coverage_state
     OR OLD.provenance_coverage_reason IS DISTINCT FROM NEW.provenance_coverage_reason THEN
    RAISE EXCEPTION 'Cannot modify immutable canonical version provenance coverage';
  END IF;

  IF OLD.legacy_event_claim_digest IS DISTINCT FROM NEW.legacy_event_claim_digest
     OR OLD.legacy_intent_digest IS DISTINCT FROM NEW.legacy_intent_digest THEN
    RAISE EXCEPTION 'Cannot modify immutable canonical version legacy event identity';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.protect_companion_posted_bank_transaction() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF OLD.status IN ('posted', 'reconciled')
     AND OLD.metadata ? 'bank_mutation_attempt_id'
     AND current_setting('app.bank_transaction_mutation_projection', true) IS DISTINCT FROM OLD.id::text
  THEN
    RAISE EXCEPTION 'companion-posted bank transactions require atomic mutation authority';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.protect_ledger_mutation_group_update() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF (to_jsonb(OLD) - ARRAY['status', 'finalized_at', 'updated_at']) IS DISTINCT FROM
     (to_jsonb(NEW) - ARRAY['status', 'finalized_at', 'updated_at']) THEN
    RAISE EXCEPTION 'Ledger mutation group origin fields are immutable';
  END IF;

  IF OLD.status <> 'open' OR NEW.status NOT IN ('committed', 'partial', 'failed') OR
     NEW.finalized_at IS NULL THEN
    RAISE EXCEPTION 'Invalid ledger mutation group finalization';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.require_open_mutation_group() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  group_status text;
BEGIN
  SELECT status INTO group_status
  FROM ledger_mutation_groups
  WHERE tenant_id = NEW.tenant_id AND id = NEW.mutation_group_id
  FOR UPDATE;

  IF group_status IS NULL THEN
    RAISE EXCEPTION 'Mutation group does not exist for tenant';
  END IF;

  IF group_status <> 'open' THEN
    RAISE EXCEPTION 'Cannot append mutation to finalized group';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.verify_canonical_mutation_document_types() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  base_document_type text;
  result_document_type text;
BEGIN
  IF NEW.expected_base_version_id IS NOT NULL THEN
    SELECT document_type INTO base_document_type
    FROM canonical_versions
    WHERE tenant_id = NEW.tenant_id
      AND document_id = NEW.document_id
      AND id = NEW.expected_base_version_id;
  END IF;

  IF NEW.result_version_id IS NOT NULL THEN
    SELECT document_type INTO result_document_type
    FROM canonical_versions
    WHERE tenant_id = NEW.tenant_id
      AND document_id = NEW.document_id
      AND id = NEW.result_version_id;
  END IF;

  IF NEW.operation = 'document_type_transition' THEN
    IF NEW.expected_base_version_id IS NULL
      OR base_document_type IS NULL
      OR NEW.command->>'codec' IS DISTINCT FROM
        'mutation_provenance.document_type_transition'
      OR NEW.command->>'codec_version' IS DISTINCT FROM '1'
      OR NEW.command->>'operation' IS DISTINCT FROM 'document_type_transition'
      OR NEW.command->>'document_id' IS DISTINCT FROM NEW.document_id::text
      OR NEW.command->>'observed_document_type' IS DISTINCT FROM base_document_type
      OR NEW.command->>'to_document_type' IS DISTINCT FROM NEW.document_type
      OR NEW.command->>'expected_base_version_id' IS DISTINCT FROM
        NEW.expected_base_version_id::text
      OR NEW.command->>'expected_base_content_hash' IS DISTINCT FROM
        NEW.expected_base_content_hash
      OR base_document_type NOT IN (
        NEW.command->>'from_document_type',
        NEW.command->>'to_document_type'
      )
      OR (
        result_document_type IS NOT NULL
        AND result_document_type IS DISTINCT FROM NEW.document_type
      )
    THEN
      RAISE EXCEPTION 'Canonical document-type transition link is not authenticated';
    END IF;
  ELSE
    IF (
      base_document_type IS NOT NULL
      AND base_document_type IS DISTINCT FROM NEW.document_type
    ) OR (
      result_document_type IS NOT NULL
      AND result_document_type IS DISTINCT FROM NEW.document_type
    )
    THEN
      RAISE EXCEPTION 'Canonical mutation document type does not match its versions';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.verify_canonical_mutation_version_link() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  linked_mutation_id uuid;
BEGIN
  SELECT mutation_id
    INTO linked_mutation_id
  FROM canonical_versions
  WHERE tenant_id = NEW.tenant_id AND id = NEW.result_version_id;

  IF linked_mutation_id IS DISTINCT FROM NEW.id OR NEW.outcome IS DISTINCT FROM 'version_created' THEN
    RAISE EXCEPTION 'Canonical mutation result link is not reciprocal';
  END IF;

  RETURN NEW;
END;
$$;

CREATE FUNCTION public.verify_canonical_version_mutation_link() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  linked_version_id uuid;
  linked_outcome text;
BEGIN
  IF NEW.mutation_id IS NOT NULL THEN
    SELECT result_version_id, outcome
      INTO linked_version_id, linked_outcome
    FROM canonical_mutations
    WHERE tenant_id = NEW.tenant_id AND id = NEW.mutation_id;

    IF linked_version_id IS DISTINCT FROM NEW.id OR linked_outcome IS DISTINCT FROM 'version_created' THEN
      RAISE EXCEPTION 'Canonical version mutation link is not reciprocal';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;
END
$baseline$;

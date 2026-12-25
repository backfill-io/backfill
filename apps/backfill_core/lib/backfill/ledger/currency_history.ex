# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.CurrencyHistory do
  @moduledoc """
  Classifies historical journal currency without inventing exchange rates.

  Classification is planned and applied under the same tenant-scoped database lock.
  Rows with one consistent persisted currency source are recovered automatically.
  Rows with no surviving currency provenance require an explicit, digest-bound
  single-currency operator attestation before their existing amounts may be copied
  into functional-currency fields.
  """

  alias Backfill.Repo

  @gl_statuses_sql "'posted', 'pending_reversal', 'reversed'"

  @evidence_cte """
  WITH target_entries AS (
    SELECT entry.*
    FROM finance_journal_entries AS entry
    WHERE entry.tenant_id = $1
      AND entry.status IN (#{@gl_statuses_sql})
      AND (
        entry.currency_conversion_status IS NULL
        OR entry.currency_conversion_status = 'legacy_unresolved'
      )
      AND ($ENTRY_IDS::uuid[] IS NULL OR entry.id = ANY($ENTRY_IDS::uuid[]))
  ),
  candidate_routes AS (
    SELECT entry.id AS entry_id,
           UPPER(entry.currency) AS currency,
           'journal_entry'::text AS route
    FROM target_entries AS entry
    WHERE entry.currency ~ '^[A-Za-z]{3}$'

    UNION ALL

    SELECT entry.id, UPPER(version.currency), 'direct_canonical_version'
    FROM target_entries AS entry
    JOIN canonical_versions AS version
      ON version.tenant_id = entry.tenant_id
     AND version.id = entry.canonical_document_version_id
    WHERE version.currency ~ '^[A-Za-z]{3}$'

    UNION ALL

    SELECT DISTINCT entry.id, UPPER(version.currency), 'policy_run_version'
    FROM target_entries AS entry
    JOIN policy_runs AS policy_run
      ON policy_run.tenant_id = entry.tenant_id
     AND (
       policy_run.id = entry.policy_id
       OR policy_run.journal_entry_id = entry.id
       OR policy_run.reversal_entry_id = entry.id
     )
    JOIN canonical_versions AS version
      ON version.tenant_id = entry.tenant_id
     AND version.id = policy_run.canonical_document_version_id
    WHERE version.currency ~ '^[A-Za-z]{3}$'

    UNION ALL

    SELECT entry.id, UPPER(original.currency), 'reversal_original_entry'
    FROM target_entries AS entry
    JOIN finance_journal_entries AS original
      ON original.tenant_id = entry.tenant_id
     AND original.id = entry.reverses_entry_id
    WHERE original.currency ~ '^[A-Za-z]{3}$'

    UNION ALL

    SELECT entry.id, UPPER(version.currency), 'reversal_original_canonical_version'
    FROM target_entries AS entry
    JOIN finance_journal_entries AS original
      ON original.tenant_id = entry.tenant_id
     AND original.id = entry.reverses_entry_id
    JOIN canonical_versions AS version
      ON version.tenant_id = original.tenant_id
     AND version.id = original.canonical_document_version_id
    WHERE version.currency ~ '^[A-Za-z]{3}$'

    UNION ALL

    SELECT DISTINCT entry.id, UPPER(version.currency), 'reversal_original_policy_run_version'
    FROM target_entries AS entry
    JOIN finance_journal_entries AS original
      ON original.tenant_id = entry.tenant_id
     AND original.id = entry.reverses_entry_id
    JOIN policy_runs AS policy_run
      ON policy_run.tenant_id = original.tenant_id
     AND (
       policy_run.id = original.policy_id
       OR policy_run.journal_entry_id = original.id
       OR policy_run.reversal_entry_id = original.id
     )
    JOIN canonical_versions AS version
      ON version.tenant_id = original.tenant_id
     AND version.id = policy_run.canonical_document_version_id
    WHERE version.currency ~ '^[A-Za-z]{3}$'
  ),
  line_stats AS (
    SELECT entry.id AS entry_id,
           COUNT(line.id) AS line_count,
           COUNT(line.id) FILTER (
             WHERE line.transaction_currency IS NOT NULL
                OR line.transaction_debit_amount IS NOT NULL
                OR line.transaction_credit_amount IS NOT NULL
                OR line.functional_currency IS NOT NULL
                OR line.functional_debit_amount IS NOT NULL
                OR line.functional_credit_amount IS NOT NULL
                OR line.exchange_rate IS NOT NULL
                OR line.exchange_rate_date IS NOT NULL
                OR line.exchange_rate_source IS NOT NULL
                OR line.exchange_rate_metadata IS NOT NULL
                OR line.valuation_basis IS NOT NULL
           ) AS valued_line_count,
           COUNT(version.id) AS linked_line_count,
           COUNT(DISTINCT UPPER(version.currency)) AS currency_count,
           MIN(UPPER(version.currency)) AS currency
    FROM target_entries AS entry
    JOIN finance_journal_entry_lines AS line
      ON line.tenant_id = entry.tenant_id
     AND line.journal_entry_id = entry.id
    LEFT JOIN canonical_versions AS version
      ON version.tenant_id = line.tenant_id
     AND version.id = line.source_version_id
     AND version.currency ~ '^[A-Za-z]{3}$'
    GROUP BY entry.id
  ),
  line_candidates AS (
    SELECT entry_id, currency, 'all_line_source_versions'::text AS route
    FROM line_stats
    WHERE line_count > 0
      AND linked_line_count = line_count
      AND currency_count = 1
  ),
  document_stats AS (
    SELECT entry.id AS entry_id,
           COUNT(version.id) AS version_count,
           BOOL_AND(version.currency ~ '^[A-Za-z]{3}$') AS all_valid,
           COUNT(DISTINCT UPPER(version.currency)) AS currency_count,
           MIN(UPPER(version.currency)) AS currency
    FROM target_entries AS entry
    JOIN canonical_versions AS version
      ON version.tenant_id = entry.tenant_id
     AND version.document_id = entry.canonical_document_id
    WHERE entry.canonical_document_id IS NOT NULL
    GROUP BY entry.id
  ),
  document_candidates AS (
    SELECT entry_id, currency, 'all_document_versions'::text AS route
    FROM document_stats
    WHERE version_count > 0
      AND all_valid
      AND currency_count = 1
  ),
  all_candidates AS (
    SELECT entry_id, currency, route FROM candidate_routes
    UNION ALL
    SELECT entry_id, currency, route FROM line_candidates
    UNION ALL
    SELECT entry_id, currency, route FROM document_candidates
  ),
  candidate_summary AS (
    SELECT entry_id,
           COUNT(DISTINCT currency) AS candidate_count,
           MIN(currency) AS candidate_currency,
           ARRAY_AGG(DISTINCT route ORDER BY route) AS evidence_routes
    FROM all_candidates
    GROUP BY entry_id
  )
  """

  @categories_cte """
  , line_snapshots AS (
    SELECT entry.id AS entry_id,
           COALESCE(
             JSONB_AGG(TO_JSONB(line) ORDER BY line.id)
               FILTER (WHERE line.id IS NOT NULL),
             '[]'::jsonb
           ) AS lines
    FROM target_entries AS entry
    LEFT JOIN finance_journal_entry_lines AS line
      ON line.tenant_id = entry.tenant_id
     AND line.journal_entry_id = entry.id
    GROUP BY entry.id
  ),
  plan_rows AS (
    SELECT entry.id::text AS id,
           TO_JSONB(entry) AS entry,
           line_snapshots.lines,
           COALESCE(line_stats.line_count, 0) AS line_count,
           COALESCE(line_stats.valued_line_count, 0) AS valued_line_count,
           COALESCE(candidate_summary.candidate_count, 0) AS candidate_count,
           candidate_summary.candidate_currency,
           COALESCE(candidate_summary.evidence_routes, ARRAY[]::text[]) AS evidence_routes
    FROM target_entries AS entry
    JOIN line_snapshots ON line_snapshots.entry_id = entry.id
    LEFT JOIN line_stats ON line_stats.entry_id = entry.id
    LEFT JOIN candidate_summary ON candidate_summary.entry_id = entry.id
  ),
  categorized_rows AS (
    SELECT plan_rows.*,
           CASE
             WHEN candidate_count > 1 THEN 'conflicting_evidence'
             WHEN candidate_count = 1 AND candidate_currency <> $2 THEN 'known_foreign'
             WHEN line_count = 0 OR valued_line_count > 0 THEN 'other_unresolved'
             WHEN candidate_count = 1 AND candidate_currency = $2 THEN 'provable_same'
             WHEN candidate_count = 0 AND entry->>'currency' IS NULL THEN 'attestable'
             ELSE 'other_unresolved'
           END AS category
    FROM plan_rows
  )
  """

  @type plan :: %{
          schema_version: pos_integer(),
          tenant_id: Ecto.UUID.t(),
          functional_currency: String.t(),
          target_count: non_neg_integer(),
          provable_same_currency_count: non_neg_integer(),
          attestable_count: non_neg_integer(),
          known_foreign_count: non_neg_integer(),
          conflicting_evidence_count: non_neg_integer(),
          other_unresolved_count: non_neg_integer(),
          target_digest: String.t()
        }

  @type category ::
          :provable_same
          | :attestable
          | :known_foreign
          | :conflicting_evidence
          | :other_unresolved
  @categories Map.new(
                ~w(provable_same attestable known_foreign conflicting_evidence other_unresolved)a,
                &{Atom.to_string(&1), &1}
              )

  @doc """
  Returns an aggregate, content-addressed plan without changing journal data.

  Pass entry IDs to plan only those entries.
  """
  @spec plan_tenant!(Ecto.UUID.t(), [Ecto.UUID.t()] | nil) :: plan()
  def plan_tenant!(tenant_id, entry_ids \\ nil) do
    tenant_id = validate_tenant_id!(tenant_id)

    Repo.with_tenant(tenant_id, fn ->
      functional_currency = functional_currency!(tenant_id)
      plan_in_context!(tenant_id, functional_currency, entry_ids)
    end)
  end

  @doc "Explains, for each given entry awaiting classification, whether it can be classified."
  @spec categorize_entries(Ecto.UUID.t(), [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => %{category: category(), evidence_currency: String.t() | nil}
        }
  def categorize_entries(tenant_id, entry_ids) do
    tenant_id = validate_tenant_id!(tenant_id)

    sql =
      evidence_cte("$3") <>
        @categories_cte <> "SELECT id, category, candidate_currency FROM categorized_rows"

    Repo.with_tenant(tenant_id, fn ->
      params = [
        Ecto.UUID.dump!(tenant_id),
        functional_currency!(tenant_id),
        dump_ids(entry_ids)
      ]

      for [id, category, currency] <- Repo.query!(sql, params).rows, into: %{} do
        {id, %{category: @categories[category], evidence_currency: currency}}
      end
    end)
  end

  @doc """
  Classifies one tenant's unresolved history atomically.

  Every apply requires the retained plan's `:expected_plan_digest`. When the plan
  contains entries without trustworthy database currency evidence,
  callers must provide `:attested_currency`, `:expected_attestable_count`,
  `:expected_plan_digest`, and `:attestation_ref`. The attested currency must equal
  the tenant's functional currency because this operation never invents an FX rate.

  Pass `:entry_ids` to classify only those entries, using a plan made for the same IDs.
  """
  @spec classify_tenant!(Ecto.UUID.t(), keyword()) :: map()
  def classify_tenant!(tenant_id, opts) do
    tenant_id = validate_tenant_id!(tenant_id)
    entry_ids = Keyword.get(opts, :entry_ids)

    Repo.with_tenant(tenant_id, fn ->
      Repo.advisory_xact_lock("currency_history_classification", tenant_id)
      lock_targets!(tenant_id, entry_ids)

      functional_currency = functional_currency!(tenant_id)
      plan = plan_in_context!(tenant_id, functional_currency, entry_ids)
      validate_expected_plan!(plan, opts)
      validate_no_blockers!(plan)
      attestation = validate_attestation!(plan, opts)

      resolved_entries =
        resolve_same_currency!(tenant_id, functional_currency, plan.target_digest, entry_ids)

      attested_entries =
        attest_unproven!(tenant_id, functional_currency, plan, attestation, entry_ids)

      resolve_same_currency_lines!(tenant_id, plan.target_digest)

      remaining = plan_in_context!(tenant_id, functional_currency, entry_ids).target_count

      if remaining != 0 do
        raise "historical-currency classification left #{remaining} target entries; rolling back"
      end

      %{
        resolved: resolved_entries,
        attested: attested_entries,
        reconstructed: 0,
        unresolved: 0,
        plan_digest: plan.target_digest
      }
    end)
  end

  defp functional_currency!(tenant_id) do
    case Repo.query!(
           "SELECT functional_currency FROM tenants WHERE id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ).rows do
      [[currency]] when is_binary(currency) -> String.upcase(currency)
      [] -> raise ArgumentError, "tenant not found"
    end
  end

  defp evidence_cte(entry_ids), do: String.replace(@evidence_cte, "$ENTRY_IDS", entry_ids)

  defp dump_ids(nil), do: nil
  defp dump_ids(ids), do: Enum.map(ids, &Ecto.UUID.dump!/1)

  defp plan_in_context!(tenant_id, functional_currency, entry_ids) do
    sql =
      evidence_cte("$3") <>
        @categories_cte <>
        """
        SELECT COUNT(*)::bigint AS target_count,
               COUNT(*) FILTER (WHERE category = 'provable_same')::bigint
                 AS provable_same_currency_count,
               COUNT(*) FILTER (WHERE category = 'attestable')::bigint AS attestable_count,
               COUNT(*) FILTER (WHERE category = 'known_foreign')::bigint
                 AS known_foreign_count,
               COUNT(*) FILTER (WHERE category = 'conflicting_evidence')::bigint
                 AS conflicting_evidence_count,
               COUNT(*) FILTER (WHERE category = 'other_unresolved')::bigint
                 AS other_unresolved_count,
               ENCODE(
                 DIGEST(
                   $2 || E'\\n' ||
                     COALESCE(
                       STRING_AGG(TO_JSONB(categorized_rows)::text, E'\\n' ORDER BY id),
                       ''
                     ),
                   'sha256'
                 ),
                 'hex'
               ) AS target_digest
        FROM categorized_rows
        """

    [
      [
        target_count,
        provable_same_currency_count,
        attestable_count,
        known_foreign_count,
        conflicting_evidence_count,
        other_unresolved_count,
        target_digest
      ]
    ] =
      Repo.query!(sql, [
        Ecto.UUID.dump!(tenant_id),
        functional_currency,
        dump_ids(entry_ids)
      ]).rows

    %{
      schema_version: 1,
      tenant_id: tenant_id,
      functional_currency: functional_currency,
      target_count: target_count,
      provable_same_currency_count: provable_same_currency_count,
      attestable_count: attestable_count,
      known_foreign_count: known_foreign_count,
      conflicting_evidence_count: conflicting_evidence_count,
      other_unresolved_count: other_unresolved_count,
      target_digest: "sha256:" <> target_digest
    }
  end

  defp validate_expected_plan!(plan, opts) do
    case Keyword.get(opts, :expected_plan_digest) do
      digest when digest == plan.target_digest ->
        :ok

      digest ->
        raise ArgumentError,
              "currency-history plan digest changed: expected #{inspect(digest)}, " <>
                "found #{plan.target_digest}"
    end
  end

  defp validate_no_blockers!(plan) do
    blockers =
      plan
      |> Map.take([:known_foreign_count, :conflicting_evidence_count, :other_unresolved_count])
      |> Enum.reject(fn {_kind, count} -> count == 0 end)

    if blockers != [] do
      raise ArgumentError,
            "currency-history plan contains rows that cannot be classified as functional currency: " <>
              inspect(Map.new(blockers))
    end
  end

  defp validate_attestation!(%{attestable_count: 0}, _opts), do: nil

  defp validate_attestation!(plan, opts) do
    currency =
      opts
      |> Keyword.get(:attested_currency)
      |> normalize_currency!()

    expected_count = Keyword.get(opts, :expected_attestable_count)
    attestation_ref = Keyword.get(opts, :attestation_ref)

    if currency != plan.functional_currency do
      raise ArgumentError,
            "attested currency must equal tenant functional currency #{plan.functional_currency}"
    end

    if expected_count != plan.attestable_count do
      raise ArgumentError,
            "attestable count changed: expected #{inspect(expected_count)}, " <>
              "found #{plan.attestable_count}"
    end

    if not is_binary(attestation_ref) or String.trim(attestation_ref) == "" do
      raise ArgumentError, "attestation_ref must be a non-empty evidence reference"
    end

    %{
      currency: currency,
      expected_count: expected_count,
      plan_digest: plan.target_digest,
      ref: String.trim(attestation_ref)
    }
  end

  defp normalize_currency!(currency) when is_binary(currency) do
    currency = currency |> String.trim() |> String.upcase()

    if Regex.match?(~r/^[A-Z]{3}$/, currency) do
      currency
    else
      raise ArgumentError, "attested_currency must be a three-letter ISO-shaped code"
    end
  end

  defp normalize_currency!(_currency) do
    raise ArgumentError, "attested_currency is required for unproven history"
  end

  defp lock_targets!(tenant_id, entry_ids) do
    params = [Ecto.UUID.dump!(tenant_id), dump_ids(entry_ids)]

    Repo.query!(
      """
      SELECT id
      FROM finance_journal_entries
      WHERE tenant_id = $1
        AND status IN (#{@gl_statuses_sql})
        AND (
          currency_conversion_status IS NULL
          OR currency_conversion_status = 'legacy_unresolved'
        )
        AND ($2::uuid[] IS NULL OR id = ANY($2::uuid[]))
      ORDER BY id
      FOR UPDATE
      """,
      params
    )

    Repo.query!(
      """
      SELECT line.id
      FROM finance_journal_entry_lines AS line
      JOIN finance_journal_entries AS entry
        ON entry.tenant_id = line.tenant_id
       AND entry.id = line.journal_entry_id
      WHERE entry.tenant_id = $1
        AND entry.status IN (#{@gl_statuses_sql})
        AND (
          entry.currency_conversion_status IS NULL
          OR entry.currency_conversion_status = 'legacy_unresolved'
        )
        AND ($2::uuid[] IS NULL OR entry.id = ANY($2::uuid[]))
      ORDER BY line.id
      FOR UPDATE OF line
      """,
      params
    )
  end

  defp resolve_same_currency!(tenant_id, functional_currency, plan_digest, entry_ids) do
    sql =
      evidence_cte("$4") <>
        """
        UPDATE finance_journal_entries AS entry
        SET currency = candidate_summary.candidate_currency,
            functional_currency = $2,
            primary_transaction_currency = candidate_summary.candidate_currency,
            rate_date = entry.entry_date,
            rate_provenance = JSONB_BUILD_OBJECT(
              'lookup_method', 'not_required',
              'source', 'currency_history_classification',
              'migration_source', 'persisted_currency_evidence',
              'evidence_routes', TO_JSONB(candidate_summary.evidence_routes),
              'plan_digest', $3::text
            ),
            currency_schema_version = 1,
            currency_conversion_status = 'not_required'
        FROM candidate_summary
        JOIN line_stats ON line_stats.entry_id = candidate_summary.entry_id
        WHERE entry.id = candidate_summary.entry_id
          AND entry.tenant_id = $1
          AND line_stats.line_count > 0
          AND line_stats.valued_line_count = 0
          AND candidate_summary.candidate_count = 1
          AND candidate_summary.candidate_currency = $2
        """

    Repo.query!(sql, [
      Ecto.UUID.dump!(tenant_id),
      functional_currency,
      plan_digest,
      dump_ids(entry_ids)
    ]).num_rows
  end

  defp attest_unproven!(_tenant_id, _functional_currency, _plan, nil, _entry_ids), do: 0

  defp attest_unproven!(tenant_id, functional_currency, plan, attestation, entry_ids) do
    sql =
      evidence_cte("$6") <>
        """
        UPDATE finance_journal_entries AS entry
        SET currency = $2::text,
            functional_currency = $2::text,
            primary_transaction_currency = $2::text,
            rate_date = entry.entry_date,
            rate_provenance = JSONB_BUILD_OBJECT(
              'lookup_method', 'operator_attested_single_currency',
              'source', 'currency_history_classification',
              'migration_source', 'operator_attestation',
              'attested_currency', $2::text,
              'attestation_ref', $3::text,
              'expected_attestable_count', $4::bigint,
              'plan_digest', $5::text,
              'attested_at', TO_CHAR(
                CURRENT_TIMESTAMP AT TIME ZONE 'UTC',
                'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'
              )
            ),
            currency_schema_version = 1,
            currency_conversion_status = 'not_required'
        FROM target_entries
        JOIN line_stats ON line_stats.entry_id = target_entries.id
        LEFT JOIN candidate_summary ON candidate_summary.entry_id = target_entries.id
        WHERE entry.id = target_entries.id
          AND entry.tenant_id = $1
          AND entry.currency IS NULL
          AND line_stats.line_count > 0
          AND line_stats.valued_line_count = 0
          AND COALESCE(candidate_summary.candidate_count, 0) = 0
        """

    count =
      Repo.query!(sql, [
        Ecto.UUID.dump!(tenant_id),
        functional_currency,
        attestation.ref,
        attestation.expected_count,
        attestation.plan_digest,
        dump_ids(entry_ids)
      ]).num_rows

    if count != plan.attestable_count do
      raise "attested currency-history update changed #{count} rows; expected #{plan.attestable_count}"
    end

    count
  end

  defp resolve_same_currency_lines!(tenant_id, plan_digest) do
    Repo.query!(
      """
      UPDATE finance_journal_entry_lines AS line
      SET transaction_currency = entry.primary_transaction_currency,
          transaction_debit_amount = line.debit_amount,
          transaction_credit_amount = line.credit_amount,
          functional_currency = entry.functional_currency,
          functional_debit_amount = line.debit_amount,
          functional_credit_amount = line.credit_amount,
          exchange_rate = 1,
          exchange_rate_date = entry.entry_date,
          exchange_rate_source = 'not_required',
          exchange_rate_metadata = JSONB_BUILD_OBJECT(
            'lookup_method', 'not_required',
            'source', 'currency_history_classification',
            'entry_plan_digest', entry.rate_provenance->>'plan_digest'
          ),
          valuation_basis = 'current'
      FROM finance_journal_entries AS entry
      WHERE line.journal_entry_id = entry.id
        AND line.tenant_id = $1
        AND entry.tenant_id = $1
        AND entry.currency_conversion_status = 'not_required'
        AND entry.rate_provenance->>'source' = 'currency_history_classification'
        AND entry.rate_provenance->>'plan_digest' = $2
        AND line.transaction_currency IS NULL
        AND line.transaction_debit_amount IS NULL
        AND line.transaction_credit_amount IS NULL
        AND line.functional_currency IS NULL
        AND line.functional_debit_amount IS NULL
        AND line.functional_credit_amount IS NULL
        AND line.exchange_rate IS NULL
        AND line.exchange_rate_date IS NULL
        AND line.exchange_rate_source IS NULL
        AND line.exchange_rate_metadata IS NULL
        AND line.valuation_basis IS NULL
      """,
      [Ecto.UUID.dump!(tenant_id), plan_digest]
    )
  end

  defp validate_tenant_id!(tenant_id) when is_binary(tenant_id) do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, normalized} -> normalized
      :error -> raise ArgumentError, "tenant_id must be a valid UUID"
    end
  end

  defp validate_tenant_id!(_tenant_id), do: raise(ArgumentError, "tenant_id must be a UUID")
end

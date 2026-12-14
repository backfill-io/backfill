# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Testing.Audit.Ledger do
  @moduledoc false

  import Ecto.Query

  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{Account, JournalEntry, JournalEntryLine}
  alias Backfill.Testing.Check

  @gl_document_types ~w(
    finance.invoice finance.expense finance.payment finance.vendor_bill
    finance.sales_receipt finance.bill_payment finance.bank_transfer
    finance.credit_memo finance.deposit invoice expense payment vendor_bill
    sales_receipt bill_payment bank_transfer credit_memo deposit
  )
  @active_entry_statuses [:draft, :posted, :pending_reversal, :reversed]

  @spec balanced(String.t()) :: map()
  def balanced(tenant_id) do
    rows =
      Repo.all(
        from(entry in JournalEntry,
          join: line in JournalEntryLine,
          on: line.journal_entry_id == entry.id,
          where: entry.tenant_id == ^tenant_id and line.tenant_id == ^tenant_id,
          where: entry.status in ^@active_entry_statuses,
          group_by: entry.id,
          select: %{
            id: entry.id,
            debits:
              fragment(
                "COALESCE(SUM(COALESCE(?, ?, 0)), 0)",
                line.functional_debit_amount,
                line.debit_amount
              ),
            credits:
              fragment(
                "COALESCE(SUM(COALESCE(?, ?, 0)), 0)",
                line.functional_credit_amount,
                line.credit_amount
              )
          }
        )
      )

    unbalanced = Enum.reject(rows, &Decimal.equal?(&1.debits, &1.credits))

    Check.result("ledger.balanced", unbalanced == [],
      expected: %{unbalanced_entries: 0},
      actual: %{entries_checked: length(rows), unbalanced_entries: length(unbalanced)},
      record_ids: Enum.map(unbalanced, & &1.id),
      message:
        if(unbalanced == [],
          do: "all #{length(rows)} journal entries balance in functional currency",
          else: "#{length(unbalanced)} journal entries are unbalanced"
        )
    )
  end

  @spec transaction_currency_balanced(String.t()) :: map()
  def transaction_currency_balanced(tenant_id) do
    rows =
      Repo.all(
        from(entry in JournalEntry,
          join: line in JournalEntryLine,
          on: line.journal_entry_id == entry.id,
          where: entry.tenant_id == ^tenant_id and line.tenant_id == ^tenant_id,
          where: entry.status in ^@active_entry_statuses,
          group_by: entry.id,
          having: fragment("COUNT(DISTINCT ?) = 1", line.transaction_currency),
          select: %{
            id: entry.id,
            debits:
              fragment(
                "COALESCE(SUM(COALESCE(?, ?, 0)), 0)",
                line.transaction_debit_amount,
                line.debit_amount
              ),
            credits:
              fragment(
                "COALESCE(SUM(COALESCE(?, ?, 0)), 0)",
                line.transaction_credit_amount,
                line.credit_amount
              )
          }
        )
      )

    unbalanced = Enum.reject(rows, &Decimal.equal?(&1.debits, &1.credits))

    Check.result("ledger.transaction_currency_balanced", unbalanced == [],
      expected: %{unbalanced_single_currency_entries: 0},
      actual: %{
        entries_checked: length(rows),
        unbalanced_single_currency_entries: length(unbalanced)
      },
      record_ids: Enum.map(unbalanced, & &1.id),
      message:
        if(unbalanced == [],
          do: "all #{length(rows)} single-transaction-currency entries balance natively",
          else: "#{length(unbalanced)} single-transaction-currency entries are unbalanced"
        )
    )
  end

  @spec no_silent_posting_gaps(String.t()) :: map()
  def no_silent_posting_gaps(tenant_id) do
    versions =
      Repo.all(
        from(version in CanonicalVersion,
          where:
            version.tenant_id == ^tenant_id and version.latest == true and
              version.document_status == :active and version.document_type in ^@gl_document_types,
          select: %{id: version.id, status: version.status, document_id: version.document_id}
        )
      )

    posting_counts =
      Repo.all(
        from(entry in JournalEntry,
          where:
            entry.tenant_id == ^tenant_id and
              entry.canonical_document_version_id in ^Enum.map(versions, & &1.id) and
              entry.status in ^@active_entry_statuses,
          where: is_nil(entry.reverses_entry_id),
          group_by: entry.canonical_document_version_id,
          select: {entry.canonical_document_version_id, count(entry.id)}
        )
      )
      |> Map.new()

    pending_version_ids = pending_policy_version_ids(tenant_id)

    gaps =
      Enum.reject(versions, fn version ->
        Map.get(posting_counts, version.id, 0) == 1 or
          (version.status == :pending and MapSet.member?(pending_version_ids, version.id))
      end)

    Check.result("ledger.no_silent_posting_gaps", gaps == [],
      expected: %{unexplained_versions: 0},
      actual: %{versions_checked: length(versions), unexplained_versions: length(gaps)},
      record_ids: Enum.map(gaps, & &1.id),
      message:
        if(gaps == [],
          do: "every GL version has one posting or a pending policy job",
          else: "#{length(gaps)} GL versions have no acceptable posting outcome"
        )
    )
  end

  @spec account_ownership(String.t()) :: map()
  def account_ownership(tenant_id) do
    invalid =
      Repo.all(
        from(line in JournalEntryLine,
          left_join: account in Account,
          on: account.id == line.account_id,
          where: line.tenant_id == ^tenant_id,
          where: is_nil(account.id) or account.tenant_id != ^tenant_id or account.active == false,
          select: line.id
        )
      )

    Check.result("ledger.account_ownership", invalid == [],
      expected: %{invalid_lines: 0},
      actual: %{invalid_lines: length(invalid)},
      record_ids: invalid,
      message:
        if(invalid == [],
          do: "all journal lines reference active accounts by account_id in this tenant",
          else: "#{length(invalid)} journal lines have invalid account ownership"
        )
    )
  end

  @spec source_identities_unique(String.t()) :: map()
  def source_identities_unique(tenant_id) do
    canonical_duplicates = duplicate_version_identities(tenant_id)

    duplicate_entries =
      Repo.all(
        from(entry in JournalEntry,
          where:
            entry.tenant_id == ^tenant_id and not is_nil(entry.source_id) and
              entry.status in ^@active_entry_statuses,
          group_by: [entry.source_system, entry.source_id],
          having: count(entry.id) > 1,
          select: %{source_system: entry.source_system, source_id: entry.source_id}
        )
      )

    passed? = canonical_duplicates == 0 and duplicate_entries == []

    Check.result("ledger.source_identities_unique", passed?,
      expected: %{canonical_duplicates: 0, journal_duplicates: 0},
      actual: %{
        canonical_duplicates: canonical_duplicates,
        journal_duplicates: length(duplicate_entries)
      },
      message:
        if(passed?,
          do: "canonical and journal source identities are unique within the tenant",
          else: "duplicate canonical or journal source identities detected"
        )
    )
  end

  # Match CanonicalVersion's three unique indexes. A reversal can restore
  # a previous payload under a different mutation or legacy event.
  defp duplicate_version_identities(tenant_id) do
    duplicates =
      from(version in CanonicalVersion,
        where: version.tenant_id == ^tenant_id,
        having: count() > 1,
        select: %{occurrences: count()}
      )

    mutations =
      from(v in duplicates, where: not is_nil(v.mutation_id), group_by: v.mutation_id)

    events =
      from(v in duplicates,
        where: not is_nil(v.legacy_event_claim_digest),
        group_by: v.legacy_event_claim_digest
      )

    content =
      from(v in duplicates,
        where: is_nil(v.mutation_id) and is_nil(v.legacy_event_claim_digest),
        group_by: [v.document_id, v.payload_hash]
      )

    groups = mutations |> union_all(^events) |> union_all(^content)
    Repo.one!(from(group in subquery(groups), select: count()))
  end

  @spec reversals_preserve_provenance(String.t()) :: map()
  def reversals_preserve_provenance(tenant_id) do
    header_mismatches =
      Repo.all(
        from(reversal in JournalEntry,
          join: original in JournalEntry,
          on: original.id == reversal.reverses_entry_id,
          where: reversal.tenant_id == ^tenant_id,
          where:
            reversal.functional_currency != original.functional_currency or
              reversal.primary_transaction_currency != original.primary_transaction_currency or
              reversal.rate_provenance != original.rate_provenance,
          select: reversal.id
        )
      )

    line_mismatches =
      Repo.all(
        from(reversal in JournalEntry,
          join: original in JournalEntry,
          on: original.id == reversal.reverses_entry_id,
          join: reversal_line in JournalEntryLine,
          on: reversal_line.journal_entry_id == reversal.id,
          left_join: original_line in JournalEntryLine,
          on:
            original_line.journal_entry_id == original.id and
              original_line.line_number == reversal_line.line_number,
          where: reversal.tenant_id == ^tenant_id,
          where:
            fragment(
              """
              ? IS NULL
              OR ? <> ?
              OR COALESCE(?, 0) <> COALESCE(?, 0)
              OR COALESCE(?, 0) <> COALESCE(?, 0)
              OR COALESCE(?, 0) <> COALESCE(?, 0)
              OR COALESCE(?, 0) <> COALESCE(?, 0)
              OR ? IS DISTINCT FROM ?
              OR ? IS DISTINCT FROM ?
              OR ? IS DISTINCT FROM ?
              OR ? IS DISTINCT FROM ?
              """,
              original_line.id,
              reversal_line.account_id,
              original_line.account_id,
              reversal_line.functional_debit_amount,
              original_line.functional_credit_amount,
              reversal_line.functional_credit_amount,
              original_line.functional_debit_amount,
              reversal_line.transaction_debit_amount,
              original_line.transaction_credit_amount,
              reversal_line.transaction_credit_amount,
              original_line.transaction_debit_amount,
              reversal_line.transaction_currency,
              original_line.transaction_currency,
              reversal_line.exchange_rate,
              original_line.exchange_rate,
              reversal_line.exchange_rate_date,
              original_line.exchange_rate_date,
              reversal_line.exchange_rate_source,
              original_line.exchange_rate_source
            ),
          distinct: true,
          select: reversal.id
        )
      )

    mismatches = Enum.uniq(header_mismatches ++ line_mismatches)

    Check.result("ledger.reversals_preserve_provenance", mismatches == [],
      expected: %{mismatched_reversals: 0},
      actual: %{mismatched_reversals: length(mismatches)},
      record_ids: mismatches,
      message:
        if(mismatches == [],
          do: "all reversals negate original amounts and preserve currency/rate provenance",
          else: "#{length(mismatches)} reversals changed amounts or currency/rate provenance"
        )
    )
  end

  defp pending_policy_version_ids(tenant_id) do
    Repo.all(
      from(job in Oban.Job,
        where:
          job.state in ["available", "scheduled", "executing", "retryable"] and
            fragment("?->>'tenant_id'", job.args) == ^tenant_id and
            not is_nil(fragment("?->>'version_id'", job.args)),
        select: fragment("?->>'version_id'", job.args)
      )
    )
    |> MapSet.new()
  end
end

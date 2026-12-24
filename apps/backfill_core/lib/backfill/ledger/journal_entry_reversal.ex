# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.JournalEntryReversal do
  @moduledoc """
  Builds reversal attributes for a journal entry.

  Returns a plain attrs map (entry + nested lines) suitable for passing to
  `Ledger.create_journal_entry/2`. Callers retain full control over domain
  calls, authorization, and error handling.

  The journal entry must have `:lines` loaded before calling `build_reversal_attrs/3`.
  """

  import Backfill.MapUtils, only: [maybe_put: 3]

  alias Backfill.Ledger.DeferredPosting
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Ledger.PostingPeriod

  @doc """
  Builds a reversal attrs map from a journal entry with `:lines` loaded.

  ## Options

    * `:status` — reversal status atom (default: `:posted`)
    * `:entry_date` — date for the reversal (default: the original entry's accounting date)
    * `:approval_set_id` — optional approval set id

  Nil-valued optional fields (`policy_id`, `canonical_document_version_id`,
  `canonical_document_id`, `approval_set_id`) are stripped from the map so
  they don't override domain defaults.
  """
  @spec build_reversal_attrs(Ash.Resource.record(), String.t(), keyword()) :: map()
  def build_reversal_attrs(original_je, tenant_id, opts \\ []) do
    status = Keyword.get(opts, :status, :posted)

    requested_entry_date =
      Keyword.get(opts, :entry_date, DeferredPosting.accounting_date(original_je))

    entry_date =
      if Keyword.get(opts, :steer_to_open_period?, true) do
        PeriodLock.first_open_date(tenant_id, requested_entry_date)
      else
        requested_entry_date
      end

    approval_set_id = Keyword.get(opts, :approval_set_id)

    occurrence_version_id =
      Keyword.get(
        opts,
        :canonical_document_version_id,
        original_je.canonical_document_version_id
      )

    entry_ref = original_je.entry_number || original_je.id

    reversal_lines =
      Enum.map(original_je.lines, fn line ->
        %{
          tenant_id: tenant_id,
          account_id: line.account_id,
          account_code: line.account_code,
          transaction_currency: line.transaction_currency,
          functional_currency: line.functional_currency,
          exchange_rate: line.exchange_rate,
          exchange_rate_date: line.exchange_rate_date,
          exchange_rate_source: line.exchange_rate_source,
          exchange_rate_metadata: line.exchange_rate_metadata,
          valuation_basis: line.valuation_basis,
          line_number: line.line_number,
          source_version_id: occurrence_version_id,
          source_line_id: line.source_line_id,
          dimensions: line.dimensions || %{},
          metadata: line.metadata || %{},
          memo: "Reversal: #{line.memo || ""}"
        }
        |> Map.merge(reversed_amounts(line))
      end)

    %{
      tenant_id: tenant_id,
      entry_date: entry_date,
      effective_date: entry_date,
      posting_period: PostingPeriod.for_date(entry_date),
      entry_number: "REV-#{entry_ref}",
      status: status,
      posted_at: if(status == :posted, do: DateTime.utc_now(), else: nil),
      memo: "Reversal of #{entry_ref}",
      reverses_entry_id: original_je.id,
      currency: original_je.currency,
      functional_currency: original_je.functional_currency,
      primary_transaction_currency: original_je.primary_transaction_currency,
      rate_date: original_je.rate_date,
      rate_provenance: original_je.rate_provenance,
      currency_schema_version: original_je.currency_schema_version,
      currency_conversion_status: original_je.currency_conversion_status,
      lines: reversal_lines
    }
    |> maybe_put(:policy_id, original_je.policy_id)
    |> maybe_put(:lineage_kind, original_je.lineage_kind)
    |> maybe_put(
      :lineage_key,
      reversal_lineage_key(original_je.lineage_key, occurrence_version_id)
    )
    |> maybe_put(:canonical_document_version_id, occurrence_version_id)
    |> maybe_put(:canonical_document_id, original_je.canonical_document_id)
    |> maybe_put(:approval_set_id, approval_set_id)
  end

  @doc "Reverses ledger, transaction and functional amounts using the original line values."
  def reversed_amounts(line) do
    %{
      debit_amount: line.credit_amount,
      credit_amount: line.debit_amount,
      transaction_debit_amount: line.transaction_credit_amount,
      transaction_credit_amount: line.transaction_debit_amount,
      functional_debit_amount: line.functional_credit_amount,
      functional_credit_amount: line.functional_debit_amount
    }
  end

  defp reversal_lineage_key(lineage_key, occurrence_version_id)
       when is_binary(lineage_key) and lineage_key != "" and is_binary(occurrence_version_id),
       do: lineage_key <> ":reversal:" <> occurrence_version_id

  defp reversal_lineage_key(lineage_key, _occurrence_version_id)
       when is_binary(lineage_key) and lineage_key != "",
       do: lineage_key <> ":reversal"

  defp reversal_lineage_key(_lineage_key, _occurrence_version_id), do: nil
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.JournalEntries do
  @moduledoc """
  Shared helper for loading journal entries in canonical document views.

  Provides a consistent way to load journal entries with all required
  associations for display (lines with account relations).
  """

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.JournalEntry
  require Ash.Query

  @doc """
  Loads journal entries for a list of canonical document versions.

  Returns entries with lines and account associations loaded, sorted by
  entry_date descending.

  ## Examples

      versions = Document.list_document_versions(doc_id, tenant: tenant_id)
      entries = JournalEntries.load_for_versions(versions, tenant_id)
  """
  def load_for_versions(versions, tenant_id, opts \\ []) when is_list(versions) do
    version_ids = Enum.map(versions, & &1.id)
    load_for_version_ids(version_ids, tenant_id, opts)
  end

  @doc """
  Loads journal entries for a list of version IDs.
  """
  def load_for_version_ids(version_ids, tenant_id, opts \\ [])
  def load_for_version_ids([], _tenant_id, _opts), do: []

  def load_for_version_ids(version_ids, tenant_id, opts) when is_list(version_ids) do
    query =
      JournalEntry
      |> Ash.Query.filter(canonical_document_version_id in ^version_ids)
      |> Ash.Query.sort(entry_date: :desc, inserted_at: :desc)
      |> Ash.Query.load(lines: [:account])

    case Ledger.list_journal_entries(Keyword.merge(opts, query: query, tenant: tenant_id)) do
      {:ok, entries} -> entries
      {:error, _} -> []
    end
  end
end

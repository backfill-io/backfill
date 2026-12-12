# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.JournalEntries do
  @moduledoc "Loads the ledger tab across all versions of the selected document."

  alias Backfill.Domains.Ledger

  def load_for_document(socket, document_id) do
    # Join through the version so older entries without a canonical_document_id
    # are included without fetching the version history into the LiveView.
    query = [
      filter: [canonical_document_version: [document_id: document_id]],
      sort: [entry_date: :desc, inserted_at: :desc],
      load: [lines: [:account]]
    ]

    entries =
      case Ledger.list_journal_entries(
             query: query,
             tenant: socket.assigns.tenant.id,
             actor: socket.assigns.actor,
             authorize?: true
           ) do
        {:ok, entries} -> entries
        {:error, _} -> []
      end

    Phoenix.Component.assign(socket, :journal_entries, entries)
  end
end

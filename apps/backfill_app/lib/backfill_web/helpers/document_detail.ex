# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.DocumentDetail do
  @moduledoc "Shared actor-scoped overview and on-demand tab state for canonical documents."

  import Phoenix.Component, only: [assign: 3]

  alias Backfill.Domains.Document
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.JournalEntries
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  def load(document_id, tenant_id, actor: actor) do
    Document.load_document_detail(document_id, tenant: tenant_id, actor: actor)
  end

  def assign_lines(socket, detail, lines_key, totals_key) do
    socket
    |> assign(lines_key, DocumentLineItems.for_detail(detail))
    |> assign(totals_key, DocumentTotalsSource.persisted_calculation(detail.payload))
  end

  def assign_detail(socket, detail, selected_key, record) do
    socket
    |> assign(selected_key, record)
    |> assign(:detail_record_key, selected_key)
    |> assign(:activity_timeline, [])
    |> assign(:versions, nil)
    |> assign(:journal_entries, [])
    |> assign(:related_documents, detail.related_documents)
    |> refresh_open_tab(record.id)
  end

  # Keyboard navigation can change the selected record with a tab still open.
  defp refresh_open_tab(%{assigns: %{active_tab: "ledger"}} = socket, id),
    do: JournalEntries.load_for_document(socket, id)

  defp refresh_open_tab(
         %{assigns: %{active_tab: "activity", activity_resource_type: type}} = socket,
         id
       ),
       do: ActivityHelpers.load_activity_timeline(socket, type, id)

  defp refresh_open_tab(socket, _id), do: socket
end

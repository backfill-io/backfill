# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.DocumentDetail do
  @moduledoc """
  Shared helper for loading document detail data in canonical LiveViews.

  Consolidates the repeated pattern of loading document versions, journal
  entries, related documents, and extracting the latest payload — which was
  duplicated across 9 detail-loading functions.

  ## Usage

      with {:ok, invoice} <- Finance.get_canonical_invoice(id, tenant: tenant.id),
           {:ok, detail} <- DocumentDetail.load(invoice.id, tenant.id) do
        socket
        |> DocumentDetail.assign_detail(detail, :selected_invoice, invoice)
        |> assign(:invoice_line_items, detail.payload["lines"] || [])
      else
        {:error, _} -> assign(socket, :selected_invoice, nil)
      end
  """

  import Phoenix.Component, only: [assign: 3]

  alias Backfill.Domains.Document
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.JournalEntries
  alias BackfillWeb.Helpers.RelatedDocuments
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  defstruct [:versions, :journal_entries, :related_documents, :latest_version, :payload]

  @doc """
  Loads document versions, journal entries, related documents, and extracts
  the latest version's payload for a given document.

  Returns `{:ok, %DocumentDetail{}}` or `{:error, reason}`.
  """
  def load(document_id, tenant_id, opts \\ []) do
    with {:ok, versions} <-
           Document.list_document_versions(document_id, Keyword.put(opts, :tenant, tenant_id)) do
      journal_entries = JournalEntries.load_for_versions(versions, tenant_id, opts)
      related = RelatedDocuments.load_related_documents(document_id, tenant_id, opts)

      latest_version = Enum.find(versions, & &1.latest) || List.first(versions)
      payload = if latest_version, do: latest_version.payload || %{}, else: %{}

      {:ok,
       %__MODULE__{
         versions: versions,
         journal_entries: journal_entries,
         related_documents: related,
         latest_version: latest_version,
         payload: payload
       }}
    end
  end

  def assign_lines(socket, detail, record, lines_key, totals_key) do
    lines =
      DocumentLineItems.load_for_detail(
        record.id,
        socket.assigns.tenant.id,
        detail.payload
      )

    socket
    |> assign(lines_key, lines)
    |> assign(
      totals_key,
      DocumentTotalsSource.persisted_calculation(detail.payload)
    )
  end

  @doc """
  Assigns the common detail fields to the socket.

  Sets `:versions`, `:journal_entries`, `:related_documents`, and the
  selected record under the given `selected_key`.
  """
  def assign_detail(socket, detail, selected_key, record) do
    socket
    |> assign(selected_key, record)
    |> assign(:activity_timeline, [])
    |> assign(:versions, detail.versions)
    |> assign(:journal_entries, detail.journal_entries)
    |> assign(:related_documents, detail.related_documents)
  end
end

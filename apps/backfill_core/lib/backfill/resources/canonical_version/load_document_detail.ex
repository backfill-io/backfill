# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Resources.CanonicalVersion.LoadDocumentDetail do
  @moduledoc """
  Loads the canonical overview in the initiating actor's tenant. Versions and
  journals for the history tabs are deliberately excluded.
  """

  use Ash.Resource.Actions.Implementation

  alias Ash.Error.Forbidden
  alias Backfill.Documents.RelatedDocuments
  alias Backfill.Domains.Document
  alias Backfill.Domains.Ledger
  alias Backfill.Permissions
  alias Backfill.Resources.DocumentLine

  require Ash.Query

  @impl true
  def run(input, _opts, %{actor: actor, tenant: tenant_id}) do
    # Document authorizes only when requested. Reject absent actors even when
    # invoked without options and never forward a caller's authorization override.
    if Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read") do
      load(input.arguments.document_id, input.arguments.include_related?,
        tenant: tenant_id,
        actor: actor,
        authorize?: true
      )
    else
      {:error, Forbidden.exception([])}
    end
  end

  defp load(document_id, include_related?, opts) do
    # The :lines relationship joins on version_id. If another writer supersedes
    # this version between reads, the payload and normalized rows still agree.
    line_query =
      DocumentLine
      |> Ash.Query.filter(document_id == ^document_id)
      |> Ash.Query.sort(line_number: :asc)

    # Corrections can be backdated. Use write order for legacy rows with no latest flag.
    query = [
      select:
        ~w(id document_id document_type parent_version_id payload effective_date latest recorded_at)a,
      sort: [
        latest: :desc_nils_last,
        version_sequence: :desc_nils_last,
        inserted_at: :desc,
        id: :desc
      ],
      limit: 1
    ]

    version_opts = [query: query, load: [lines: line_query]] ++ opts

    with {:ok, versions} <- Document.list_document_versions(document_id, version_opts),
         version = List.first(versions),
         lines = if(version, do: version.lines, else: []),
         {:ok, names, related} <- linked_data(include_related?, document_id, lines, opts) do
      {:ok,
       %{
         latest_version: version,
         payload: if(version, do: version.payload, else: %{}),
         lines: lines,
         expense_account_names: names,
         related_documents: related
       }}
    end
  end

  # Editors use the same version and lines without overview-only relationships.
  defp linked_data(false, _, _, _), do: {:ok, %{}, []}

  defp linked_data(true, document_id, lines, opts) do
    with {:ok, names} <- expense_account_names(lines, opts),
         {:ok, edges} <- Document.get_edges_for_document(document_id, opts) do
      {:ok, names, RelatedDocuments.load_summaries(edges, document_id, opts)}
    end
  end

  defp expense_account_names(lines, opts) do
    ids =
      for %{dimensions: dims} <- lines,
          is_map(dims),
          is_nil(dims["expense_account_code"]),
          {:ok, id} <- [Ecto.UUID.cast(dims["expense_account_id"])],
          uniq: true,
          do: id

    account_names(ids, opts)
  end

  defp account_names([], _opts), do: {:ok, %{}}

  defp account_names(ids, opts) do
    query = [filter: [id: [in: ids]], select: [:id, :name]]

    with {:ok, accounts} <- Ledger.list_canonical_accounts([query: query] ++ opts) do
      {:ok, Map.new(accounts, &{&1.id, &1.name})}
    end
  end
end

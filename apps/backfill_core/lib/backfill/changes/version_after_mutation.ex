# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Changes.VersionAfterMutation do
  @moduledoc """
  Records a canonical version and enqueues policies inside the action transaction.
  Registered GL writers own both steps when their provenance flag is set.
  """

  use Ash.Resource.Change

  alias Ash.Changeset
  alias Backfill.Documents.Versioning

  @impl true
  def change(changeset, opts, _context) do
    document_type = Keyword.fetch!(opts, :document_type)
    writer = Keyword.fetch!(opts, :provenance_writer)

    after_mutation(changeset, writer, fn record, opts ->
      Versioning.create_version_and_enqueue(record, document_type, record.tenant_id, opts)
    end)
  end

  @doc "Preserve the prior canonical payload and lines for a direct approval."
  def correction(changeset, document_type, writer) do
    after_mutation(changeset, writer, fn record, opts ->
      Versioning.create_correction_version_and_enqueue(
        record,
        document_type,
        record.tenant_id,
        Keyword.put(opts, :version_type, :correction)
      )
    end)
  end

  @doc "Copy order lines with the order's own payload and inferred version type."
  def order(changeset, document_type, payload) do
    after_mutation(changeset, nil, fn record, opts ->
      Versioning.create_correction_version_and_enqueue(
        record,
        document_type,
        record.tenant_id,
        Keyword.put(opts, :payload_map, payload.(record))
      )
    end)
  end

  defp after_mutation(changeset, writer, persist) do
    # Some adapters set their writer flag after building the changeset.
    Changeset.after_action(changeset, fn %{context: context}, record ->
      if writer && context[writer] do
        {:ok, record}
      else
        persist_version(context, record, persist)
      end
    end)
  end

  defp persist_version(context, record, persist) do
    opts =
      context
      |> Map.take([:policy_enqueue_fun])
      |> Keyword.new()
      |> Keyword.put(:actor, context[:private][:actor])

    with {:ok, _version} <- persist.(record, opts), do: {:ok, record}
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Audit.SettlementActivity do
  @moduledoc """
  Attach accepted settlement facts to the matching versions in one record's timeline.
  Keep audit events and legacy versions without attributable changes intact.
  """
  alias Ash.Query
  alias Backfill.Audit.{ApplicationChanges, BalanceChanges}
  alias Backfill.Resources.CanonicalMutation
  require Logger
  require Query

  def enrich(timeline, type, document_id, opts) do
    with {:ok, mutations} <- mutations(type, document_id, opts),
         {:ok, facts} <- changes(type, mutations, opts) do
      merge(timeline, mutations, facts)
    else
      {:error, _reason} ->
        Logger.warning("Could not load settlement activity for #{type}")
        timeline
    end
  end

  defp mutations(type, id, opts) do
    document_type = "finance." <> type

    CanonicalMutation
    |> Query.filter(
      document_id == ^id and document_type == ^document_type and
        outcome in [:version_created, :no_op]
    )
    |> Query.select([
      :result_version_id,
      :expected_base_version_id,
      :root_mutation_id,
      :document_id,
      :accepted_at,
      :command,
      :operation,
      :document_sequence
    ])
    |> Ash.read(opts)
  end

  defp changes(_type, [], _opts), do: {:ok, %{}}

  defp changes(type, mutations, opts) do
    # Use the exact base of each change. Timestamp order is unreliable for
    # backdated records, and a no-op has no result version of its own.
    parents =
      for m <- mutations,
          m.result_version_id,
          into: %{},
          do: {m.result_version_id, m.command["payload"]}

    if type in ["invoice", "vendor_bill"] do
      BalanceChanges.load(type, mutations, parents, opts)
    else
      ApplicationChanges.load(type, mutations, parents, opts)
    end
  end

  defp merge(timeline, _mutations, facts) when map_size(facts) == 0, do: timeline

  defp merge(timeline, mutations, facts) do
    by_version = Map.new(mutations, &{&1.result_version_id, &1})

    # Moving credit between documents can leave the total applied and
    # the version unchanged. Show the transfer without inventing a version.
    transfers =
      for m <- mutations, is_nil(m.result_version_id), fact = facts[m.id], fact.changes != [] do
        %{
          type: :event,
          id: m.id,
          timestamp: m.accepted_at,
          sequence: m.document_sequence,
          settlement: fact
        }
      end

    (transfers ++ Enum.map(timeline, &attach(&1, by_version, facts)))
    |> Enum.sort_by(&{DateTime.to_unix(&1.timestamp, :microsecond), &1[:sequence] || 0}, :desc)
  end

  defp attach(%{type: :version, data: version} = item, by_version, facts) do
    case by_version[version.id] do
      nil ->
        item

      m ->
        fact = facts[m.id]
        timestamp = if m.operation == :create, do: item.timestamp, else: m.accepted_at

        item =
          Map.put(
            %{item | timestamp: fact[:effective_at] || timestamp},
            :sequence,
            m.document_sequence
          )

        if fact, do: Map.put(item, :settlement, fact), else: item
    end
  end

  defp attach(item, _by_version, _facts), do: item
end

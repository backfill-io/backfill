# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbox.TaskResolution do
  @moduledoc """
  Keeps inbox task terminal transitions in sync with their source records.
  """

  alias Backfill.Actor
  alias Backfill.Domains.{Import, Inbox}
  alias Backfill.Quarantine
  alias Backfill.Repo
  alias Backfill.Resources.Inbox.Task

  @batch_size 50

  def resolve(%Task{} = task, params, opts), do: transition(:resolve, task, params, opts)
  def dismiss(%Task{} = task, params, opts), do: transition(:dismiss, task, params, opts)

  defp transition(action, task, params, opts) do
    scope = inbox_opts(Keyword.fetch!(opts, :tenant), Keyword.get(opts, :actor))

    with {:ok, current} <- Inbox.get_task(task.id, scope),
         {:ok, sources} <- sources([current], scope) do
      update(action, current, sources[quarantine_id(current)], params, scope)
    end
  end

  @doc """
  Reads selected tasks and their quarantine sources in bounded batches under
  the caller. Each task still runs its own authorized action and transaction.
  Returns the outcome for each distinct selection, including unavailable IDs.
  """
  def transition_selected(action, ids, params, opts) when action in [:resolve, :dismiss] do
    scope = [
      tenant: Keyword.fetch!(opts, :tenant),
      actor: Keyword.fetch!(opts, :actor),
      authorize?: true
    ]

    ids
    |> Stream.map(&{&1, uuid(&1)})
    |> Stream.uniq_by(fn {id, uuid} -> uuid || id end)
    |> Stream.chunk_every(@batch_size)
    |> Enum.flat_map(&transition_batch(&1, action, params, scope))
  end

  defp transition_batch(selection, action, params, scope) do
    ids = for {_, id} when not is_nil(id) <- selection, do: id
    opts = Keyword.put(scope, :query, filter: [id: [in: ids]])

    with {:ok, tasks} <- Inbox.list_tasks(opts),
         {:ok, sources} <- sources(tasks, scope) do
      by_id = Map.new(tasks, &{&1.id, &1})

      for {original, id} <- selection do
        {original, update_selected(by_id[id], sources, action, params, scope)}
      end
    else
      {:error, _} = error -> Enum.map(selection, fn {id, _} -> {id, error} end)
    end
  end

  defp update_selected(nil, _, _, _, _), do: {:error, :not_found}

  defp update_selected(task, sources, action, params, scope) do
    # A task may change while earlier items in the batch are being processed.
    # Reject a stale selection at write time without another point read.
    changeset = task |> Ash.Changeset.new() |> Ash.Changeset.filter(updated_at: task.updated_at)

    with {:ok, _} <- update(action, changeset, sources[quarantine_id(task)], params, scope) do
      :ok
    end
  end

  defp update(action, task, nil, params, scope), do: update_task(action, task, params, scope)

  defp update(action, task, source, params, scope) do
    Repo.transaction(fn ->
      Repo.put_tenant(scope[:tenant])

      with {:ok, updated} <- update_task(action, task, params, scope),
           {:ok, _} <- update_source(action, source, params, scope[:actor]) do
        {:ok, updated}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> Repo.unwrap_transaction()
  end

  defp update_task(:resolve, task, params, scope), do: Inbox.resolve_task(task, params, scope)
  defp update_task(:dismiss, task, params, scope), do: Inbox.dismiss_task(task, params, scope)

  defp update_source(:resolve, record, params, actor) do
    Quarantine.resolve!(
      record,
      %{resolved_by: "inbox", resolution: params[:resolution_notes] || "Resolved via inbox"},
      actor: actor,
      sync_inbox_task?: false
    )
  end

  defp update_source(:dismiss, record, params, actor) do
    Quarantine.mark_failed!(
      record,
      %{resolved_by: "inbox", resolution: params[:resolution_notes] || "Dismissed via inbox"},
      actor: actor,
      sync_inbox_task?: false
    )
  end

  defp sources(tasks, scope) do
    ids = for task <- tasks, id = quarantine_id(task), uniq: true, do: id

    if ids == [] do
      {:ok, %{}}
    else
      opts = Keyword.put(scope, :query, filter: [id: [in: ids]])

      with {:ok, records} <- Import.list_quarantine_records(opts) do
        {:ok, Map.new(records, &{&1.id, &1})}
      end
    end
  end

  defp quarantine_id(%{task_type: :import_error, source_type: "quarantine_record", source_id: id})
       when is_binary(id), do: id

  defp quarantine_id(%{task_type: :import_error, metadata: metadata}) when is_map(metadata) do
    uuid(
      metadata["quarantine_id"] || metadata[:quarantine_id] || metadata["quarantine_record_id"] ||
        metadata[:quarantine_record_id]
    )
  end

  defp quarantine_id(_), do: nil

  defp uuid(id) do
    case Ash.Type.cast_input(:uuid, id) do
      {:ok, uuid} -> uuid
      _ -> nil
    end
  end

  defp inbox_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  defp inbox_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  def params_for_actor(actor, extras \\ %{}) do
    case Actor.user_id(actor) do
      nil -> extras
      user_id -> Map.put(extras, :resolved_by_id, user_id)
    end
  end
end

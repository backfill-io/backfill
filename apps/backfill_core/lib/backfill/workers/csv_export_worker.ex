# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.CsvExportWorker do
  @moduledoc """
  Rebuilds a canonical list export with the requester's current membership.
  Jobs contain list parameters and identifiers only. The requesting LiveView
  signs the download after receiving completion on its private export topic.
  """

  use Oban.Worker, queue: :exports, max_attempts: 2

  alias Backfill.{Accounts, Actor, Permissions}
  alias Backfill.Csv.ListExport

  def topic(%{"tenant_id" => tenant, "user_id" => user, "export_id" => id}),
    do: "csv_export:#{tenant}:#{user}:#{id}"

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id, "export_id" => id} = args} = job) do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         {:ok, actor} <- current_actor(args),
         true <- Permissions.permitted_in_tenant?(actor, tenant_id, "finance:read"),
         {:ok, ^id, _name, _count} = result <- ListExport.run(args, actor) do
      :ok = notify(args, result)
      :ok
    else
      {:error, _} ->
        failure(job, :export_failed)

      _ ->
        notify(args, :error)
        {:cancel, :unauthorized}
    end
  rescue
    error -> failure(job, error.__struct__)
  end

  defp failure(job, reason) do
    if job.attempt >= job.max_attempts, do: notify(job.args, :error)
    {:error, reason}
  end

  defp current_actor(
         %{"tenant_id" => tenant_id, "user_id" => user_id, "membership_id" => membership_id} =
           args
       ) do
    with %{deactivated_at: nil} = user <- Accounts.get_user(user_id),
         {:ok, %{id: ^membership_id, invite_status: :accepted} = membership} <-
           Accounts.get_tenant_user_for_user_and_tenant(user_id, tenant_id),
         {:ok, impersonator} <- impersonator(args["impersonator_id"]) do
      {:ok, Actor.new(user, membership.tenant, membership, impersonator: impersonator)}
    else
      _ -> :error
    end
  end

  defp impersonator(nil), do: {:ok, nil}

  defp impersonator(id) do
    case Accounts.get_user(id) do
      %{deactivated_at: nil, is_system_admin: true} = admin -> {:ok, admin}
      _ -> :error
    end
  end

  defp notify(args, result) do
    topic = topic(args)
    Phoenix.PubSub.broadcast(Backfill.PubSub, topic, {:csv_export, topic, result})
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.ActivityHelpers do
  @moduledoc """
  Shared helper for loading the merged activity timeline in canonical LiveViews.

  Call `load_activity_timeline/3` when the "activity" tab is selected to lazy-load
  both audit events and canonical versions, then merge them into a single timeline.
  """

  require Logger

  alias Backfill.Audit.{ActivityTimeline, SettlementActivity}
  alias Backfill.Domains.{Document, Platform}
  alias BackfillWeb.Helpers.Activity.{Credits, Obligations, Payments}

  @presenters %{
    "invoice" => Obligations,
    "vendor_bill" => Obligations,
    "credit_memo" => Credits,
    "vendor_credit" => Credits,
    "payment" => Payments,
    "bill_payment" => Payments
  }

  # Expanding a version fetches its diff separately. The timeline only needs summaries.
  @version_fields ~w(id parent_version_id version_type latest recorded_at inserted_at changes
                     total_amount currency)a

  def open_activity(socket, resource_type, resource_id) do
    {:noreply,
     socket
     |> Phoenix.Component.assign(:activity_resource_type, resource_type)
     |> load_activity_timeline(resource_type, resource_id)
     |> Phoenix.Component.assign(:active_tab, "activity")}
  end

  @doc """
  Loads audit events and canonical versions for a record, merges them into
  a timeline, and assigns to `@activity_timeline` on the socket.
  """
  def load_activity_timeline(socket, resource_type, resource_id, opts \\ []) do
    ash_opts = [tenant: socket.assigns.tenant.id, actor: socket.assigns.actor, authorize?: true]

    audit_events =
      case Platform.list_audit_logs_for_resource(resource_type, resource_id, ash_opts) do
        {:ok, events} ->
          events

        {:error, reason} ->
          Logger.warning(
            "Failed to load audit events for #{resource_type}/#{resource_id}: #{inspect(reason)}"
          )

          []
      end

    versions =
      Keyword.get_lazy(opts, :versions, fn ->
        socket.assigns[:versions] || load_versions(resource_id, ash_opts)
      end)

    timeline =
      audit_events
      |> ActivityTimeline.build(versions)
      |> present(resource_type, resource_id, ash_opts)

    Phoenix.Component.assign(socket, :activity_timeline, timeline)
  end

  defp present(timeline, type, id, opts) when is_map_key(@presenters, type) do
    presenter = @presenters[type]

    timeline
    |> SettlementActivity.enrich(type, id, opts)
    |> Enum.map(fn
      %{settlement: fact} = item -> presenter.present(Map.delete(item, :settlement), fact)
      item -> item
    end)
  end

  defp present(timeline, _type, _id, _opts), do: timeline

  defp load_versions(resource_id, ash_opts) do
    opts = Keyword.put(ash_opts, :query, select: @version_fields)

    case Document.list_document_versions(resource_id, opts) do
      {:ok, versions} ->
        versions

      {:error, reason} ->
        Logger.warning("Failed to load canonical versions for #{resource_id}: #{inspect(reason)}")
        []
    end
  end
end

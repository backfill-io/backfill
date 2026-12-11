# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.TaskFiltering do
  @moduledoc "Loads one Finance Inbox page and prepares it for the LiveView."

  import Phoenix.Component, only: [assign: 2]

  alias Backfill.Inbox.Query
  alias Backfill.Quarantine
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.InboxLive.TaskActions

  def load_tasks(socket) do
    assigns = socket.assigns

    opts = [
      category: assigns.type_filter,
      status: assigns.status_filter,
      search: assigns[:search],
      sort: {assigns[:sort_field], assigns[:sort_dir]},
      page: assigns.page,
      per_page: assigns.per_page
    ]

    page =
      case Query.page(assigns.tenant.id, assigns[:actor], opts) do
        {:ok, page} -> page
        {:error, _} -> Query.empty_page()
      end

    socket
    |> assign(
      page: page.page,
      total_count: page.total_count,
      total_pages: page.total_pages,
      counts_by_type: page.counts_by_type,
      status_counts: page.status_counts,
      tasks: Enum.map(page.items, &display_item/1)
    )
    |> TaskActions.retain_readable_detail(page.items)
  end

  defp display_item(item) do
    retired? = item.task_type == :import_error and Quarantine.gl_replay_retired?(item.workflow)

    item
    |> Map.drop([:transaction_type, :workflow, :document_type])
    |> Map.put(:gl_replay_retired?, retired?)
  end

  def format_amount(nil), do: "—"

  def format_amount(amount),
    do: Formatting.format_currency(amount, Query.display_currency())
end

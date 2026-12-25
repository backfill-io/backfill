# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerLive.Data do
  @moduledoc """
  Data loading, filtering, entry operations, and simple event handlers
  for LedgerExplorerLive.

  All public handle_* functions accept `(params, socket)` and return
  `{:noreply, socket}` — intended to be called from
  `LedgerExplorerLive.handle_event/3`.
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2]
  import Phoenix.Component, only: [assign: 3]
  import Backfill.MapUtils, only: [maybe_put: 3]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Actor
  alias Backfill.Connectors.Csv.Exports
  alias Backfill.Documents.RecordDisplay
  alias Backfill.Domains.{Ledger, Platform}
  alias Backfill.Inbound.Finance.JournalEntryWorkflow
  alias Backfill.Ledger.Explorer
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Provenance.Digest
  alias Backfill.Resources.Tenant
  alias BackfillWeb.CsvExportDownloadController, as: ExportDownloads
  alias BackfillWeb.LedgerExplorerLive.PolicyReview
  alias BackfillWeb.LedgerExplorerLive.SourceDocuments
  alias BackfillWeb.Live.UserAuthHooks

  @per_page 25
  @entry_params [
    date_from: :from,
    date_to: :to,
    account_filter: :account,
    status_filter: :status,
    import_job_id: :import_job_id,
    search: :search,
    functional_currency: :functional_currency,
    transaction_currency: :transaction_currency,
    currency_status: :currency_status
  ]

  # ============================================================================
  # Event Handlers
  # ============================================================================

  def handle_filter_change(params, socket) do
    filter_params =
      socket.assigns
      |> Map.merge(%{
        date_from: Map.get(params, "date_from", socket.assigns.date_from),
        date_to: Map.get(params, "date_to", socket.assigns.date_to),
        account_filter: Map.get(params, "account", socket.assigns.account_filter),
        status_filter: Map.get(params, "status", socket.assigns.status_filter)
      })
      |> entry_params()

    {:noreply,
     push_patch(socket,
       to: ~p"/ledger?#{filter_params}"
     )}
  end

  def handle_view_change(%{"view" => view}, socket) do
    path = if view == "trial_balance", do: ~p"/ledger/trial-balance", else: ~p"/ledger"
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_clear_filters(_, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/ledger"
     )}
  end

  def handle_select_entry(%{"id" => id}, socket) do
    {:noreply, push_patch(socket, to: ~p"/ledger/entries/#{id}?#{socket.assigns.entry_params}")}
  end

  def handle_close_detail(_, socket) do
    {:noreply, push_patch(socket, to: ~p"/ledger?#{socket.assigns.entry_params}")}
  end

  def handle_toggle_detail_expand(_params, socket) do
    {:noreply, assign(socket, :detail_expanded, !socket.assigns.detail_expanded)}
  end

  defp manual_entry(socket, entry_id) do
    case Ledger.read_one_journal_entry(entry_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, %{lineage_kind: :policy_run}} -> {:error, :policy_entry}
      other -> other
    end
  end

  def handle_post_entry(%{"id" => entry_id}, socket) do
    tenant = socket.assigns.tenant

    case manual_entry(socket, entry_id) do
      {:ok, entry} ->
        case JournalEntryWorkflow.post(entry,
               tenant: tenant.id,
               actor: socket.assigns[:actor],
               actor_provenance: actor_provenance(:post, entry.id)
             ) do
          {:ok, _posted} ->
            {:noreply,
             socket
             |> put_flash(:success, "Journal entry posted successfully.")
             |> load_entries()
             |> reload_selected_entry(entry_id)}

          {:error, error} ->
            {:noreply,
             assign_period_closed_or_flash(
               socket,
               entry_id,
               error,
               "Failed to post: #{inspect(error)}"
             )}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Journal entry not found.")}
    end
  end

  def handle_reverse_entry(%{"id" => entry_id}, socket) do
    tenant = socket.assigns.tenant

    case manual_entry(socket, entry_id) do
      {:ok, %{status: :posted} = entry} ->
        case JournalEntryWorkflow.reverse(entry,
               tenant: tenant.id,
               actor: socket.assigns[:actor],
               actor_provenance: actor_provenance(:reverse, entry.id)
             ) do
          {:ok, _original} ->
            {:noreply,
             socket
             |> put_flash(:success, "Journal entry reversed successfully.")
             |> load_entries()
             |> reload_selected_entry(entry_id)}

          {:error, error} ->
            {:noreply, put_flash(socket, :error, "Failed to reverse: #{inspect(error)}")}
        end

      {:ok, entry} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Only posted journal entries can be reversed. This entry is #{entry.status}."
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Journal entry not found.")}
    end
  end

  def handle_update_memo(%{"entry_id" => entry_id, "memo" => memo}, socket) do
    tenant = socket.assigns.tenant

    case manual_entry(socket, entry_id) do
      {:ok, entry} ->
        command_key =
          "ledger-memo:#{entry.id}:" <> Digest.component("manual-journal-memo", memo)

        case JournalEntryWorkflow.update_memo(entry, memo,
               tenant: tenant.id,
               actor: socket.assigns[:actor],
               actor_provenance: actor_provenance(:update_memo, entry.id, command_key)
             ) do
          {:ok, _updated} ->
            {:noreply,
             socket
             |> assign(:editing_memo, false)
             |> load_entries()
             |> reload_selected_entry(entry_id)}

          {:error, error} ->
            {:noreply, put_flash(socket, :error, "Failed to update memo: #{inspect(error)}")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Journal entry not found.")}
    end
  end

  def handle_delete_entry(%{"id" => entry_id}, socket) do
    tenant = socket.assigns.tenant

    case manual_entry(socket, entry_id) do
      {:ok, entry} ->
        case JournalEntryWorkflow.delete_draft(entry,
               tenant: tenant.id,
               actor: socket.assigns[:actor],
               actor_provenance: actor_provenance(:delete_draft, entry.id)
             ) do
          :ok ->
            {:noreply,
             socket
             |> put_flash(:success, "Journal entry deleted.")
             |> push_patch(to: ~p"/ledger?#{socket.assigns.entry_params}")}

          {:error, error} ->
            {:noreply, put_flash(socket, :error, "Failed to delete: #{inspect(error)}")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Journal entry not found.")}
    end
  end

  def handle_export_csv(_, socket) do
    UserAuthHooks.with_fresh_actor(socket, &export_entries/1)
  end

  defp export_entries(socket) do
    %{tenant: tenant, actor: actor} = socket.assigns

    result =
      Explorer.with_entry_stream(tenant.id, actor, entry_query_options(socket), fn entries ->
        Exports.export_journal_entries!(tenant, entries, include_empty_entries?: true)
      end)

    case result do
      {:ok, {export_id, _path, count}} ->
        download_url = ExportDownloads.download_url(tenant.id, export_id)

        {:noreply,
         socket
         |> assign(:last_csv_export, %{export_id: export_id, download_url: download_url})
         |> put_flash(:success, "Exported #{count} entries")}

      {:error, _reason} ->
        export_failed(socket)
    end
  rescue
    _ -> export_failed(socket)
  end

  defp export_failed(socket) do
    {:noreply,
     socket
     |> assign(:last_csv_export, nil)
     |> put_flash(:error, "Could not export journal entries")}
  end

  defp actor_provenance(action, target_id, command_key \\ nil) do
    [
      surface: :ui,
      action: action,
      idempotency_key: command_key || "ledger-#{action}:#{target_id}",
      target_document_id: target_id
    ]
  end

  def handle_next_page(_, socket) do
    {:noreply, socket |> assign(:page, socket.assigns.page + 1) |> load_entries()}
  end

  def handle_prev_page(_, socket) do
    new_page = max(1, socket.assigns.page - 1)
    {:noreply, socket |> assign(:page, new_page) |> load_entries()}
  end

  def handle_sort_entries(%{"field" => field}, socket) do
    field_atom = String.to_existing_atom(field)

    {sort_by, sort_order} =
      if socket.assigns.sort_by == field_atom do
        {field_atom, if(socket.assigns.sort_order == :asc, do: :desc, else: :asc)}
      else
        {field_atom, :desc}
      end

    {:noreply,
     socket
     |> assign(:sort_by, sort_by)
     |> assign(:sort_order, sort_order)
     |> assign(:last_csv_export, nil)
     |> assign(:page, 1)
     |> load_entries()}
  end

  # ============================================================================
  # Data Loading (called from mount / handle_params / handle_info)
  # ============================================================================

  def load_entries(socket) do
    tenant_id = socket.assigns.tenant.id

    filters = Map.put(entry_query_options(socket), :page, socket.assigns.page)

    {entries, total_count} =
      Explorer.entries(tenant_id, socket.assigns[:actor], filters, @per_page)

    socket
    |> assign(:entries, entries)
    |> assign(:total_count, total_count)
    |> assign(:total_pages, ceil(total_count / @per_page))
  end

  @doc "The current list filters and sort order, without a page."
  def entry_query_options(socket) do
    Map.take(socket.assigns, [:sort_by, :sort_order | Keyword.keys(@entry_params)])
  end

  def entry_filters(assigns), do: Map.take(assigns, Keyword.keys(@entry_params))

  def entry_params(filters) do
    Enum.reduce(@entry_params, %{}, fn {key, param}, params ->
      maybe_put(params, param, filters[key])
    end)
  end

  def load_accounts(socket) do
    tenant = socket.assigns.tenant

    case Ledger.list_canonical_accounts(tenant: tenant.id, actor: socket.assigns[:actor]) do
      {:ok, accounts} ->
        sorted =
          accounts
          |> Enum.filter(& &1.active)
          |> Enum.sort_by(&account_identifier/1)

        assign(socket, :accounts, sorted)

      {:error, _} ->
        assign(socket, :accounts, [])
    end
  end

  def parse_view(action) when action in [:trial_balance, :trial_balance_account],
    do: :trial_balance

  def parse_view(_), do: :entries

  def reload_selected_entry(socket, entry_id) do
    if socket.assigns.selected_entry && socket.assigns.selected_entry.id == entry_id do
      maybe_select_entry(socket, entry_id)
    else
      socket
    end
  end

  def maybe_select_entry(socket, nil),
    do:
      socket
      |> assign(:selected_entry, nil)
      |> assign(:selected_entry_source, nil)
      |> assign(:policy_review, nil)
      |> assign(:editing_memo, false)
      |> assign(:page_title, "Ledger")

  def maybe_select_entry(socket, entry_id) do
    case Explorer.entry(socket.assigns.tenant.id, socket.assigns[:actor], entry_id, [
           :canonical_document_version,
           :policy,
           lines: [:account]
         ]) do
      nil ->
        maybe_select_entry(socket, nil)

      entry ->
        source =
          SourceDocuments.for_entry(entry,
            tenant: socket.assigns.tenant.id,
            actor: socket.assigns[:actor]
          )

        socket
        |> assign(:selected_entry, entry)
        |> assign(:selected_entry_source, source)
        |> assign(:policy_review, PolicyReview.load(socket, entry))
        |> assign(:editing_memo, false)
        |> assign(
          :page_title,
          "Journal Entry • #{RecordDisplay.label(entry)}"
        )
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp account_identifier(account) do
    account.code || account.name || account.id
  end

  defp assign_period_closed_or_flash(socket, entry_id, error, fallback_message) do
    if PeriodLock.period_closed?(error) do
      assign_period_closed_modal(socket, %{action: :post_entry, entry_id: entry_id}, error)
    else
      put_flash(socket, :error, fallback_message)
    end
  end

  def assign_period_closed_modal(socket, attrs, error) do
    tenant_id = socket.assigns.tenant.id
    actor = socket.assigns.actor
    reason = PeriodLock.period_closed_reason(error) || "The accounting period is closed."

    {socket, enforcement} =
      case Platform.get_tenant(tenant_id,
             tenant: tenant_id,
             actor: actor,
             authorize?: true,
             query: Ash.Query.select(Tenant, [:books_closed_through, :closing_date_enforcement])
           ) do
        {:ok, settings} ->
          {assign(socket, :books_closed_through, settings.books_closed_through),
           settings.books_closed_through && settings.closing_date_enforcement}

        {:error, _error} ->
          {socket, nil}
      end

    modal =
      Map.merge(attrs, %{
        reason: reason,
        enforcement: enforcement,
        can_override: enforcement == :password and Actor.admin?(actor)
      })

    socket
    |> put_flash(:error, reason)
    |> assign(:period_unlock_modal, modal)
  end
end

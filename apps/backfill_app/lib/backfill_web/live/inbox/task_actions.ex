# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive.TaskActions do
  @moduledoc """
  Event handlers for task actions, navigation, and keyboard shortcuts in the inbox.

  Public handler functions accept `(params, socket)` or `(socket)` and return
  `{:noreply, socket}` — intended to be called from `InboxLive.handle_event/3`.

  Record navigation patches the URL. InboxLive.handle_params/3 applies the selection.
  """
  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2, connected?: 1]
  import Phoenix.Component, only: [assign: 2, assign: 3, to_form: 2]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router,
    statics: BackfillWeb.static_paths()

  alias Backfill.Domains.Banking
  alias Backfill.Domains.Import
  alias Backfill.Domains.Inbox
  alias Backfill.FinancialProposals
  alias Backfill.Inbox.PolicyFailureRetry
  alias Backfill.Inbox.TaskResolution
  alias Backfill.Quarantine
  alias Backfill.Quarantine.ErrorFormatter
  alias Backfill.Resources.Finance.BankTransaction
  alias Backfill.TaxIdPrivacy
  alias BackfillWeb.InboxKeyboard
  alias BackfillWeb.InboxLive.CategorizationHandlers
  alias BackfillWeb.InboxLive.DocumentReviewHandlers
  alias BackfillWeb.InboxLive.TaskFiltering
  alias BackfillWeb.InboxLive.Views

  # ============================================================================
  # Navigation handlers
  # ============================================================================

  def handle_close_detail(_params, socket), do: {:noreply, patch_detail(socket, nil)}

  def handle_set_type_filter(%{"type" => type}, socket) do
    path = build_path(socket, %{type: type, id: open_id(socket)})
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_status_filter_change(%{"status_filter" => status}, socket) do
    path = build_path(socket, %{status: status, id: open_id(socket)})
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_next_page(socket) do
    if socket.assigns.page < socket.assigns.total_pages do
      {:noreply,
       socket
       |> assign(:page, socket.assigns.page + 1)
       |> TaskFiltering.load_tasks()}
    else
      {:noreply, socket}
    end
  end

  def handle_prev_page(socket) do
    if socket.assigns.page > 1 do
      {:noreply,
       socket
       |> assign(:page, socket.assigns.page - 1)
       |> TaskFiltering.load_tasks()}
    else
      {:noreply, socket}
    end
  end

  def handle_select_record(%{"id" => id}, socket), do: {:noreply, patch_detail(socket, id)}

  def handle_toggle_detail_expand(socket) do
    {:noreply, assign(socket, :detail_expanded, !socket.assigns.detail_expanded)}
  end

  def handle_toggle_select(%{"id" => id}, socket) do
    selected_ids = socket.assigns.selected_ids
    selected_retry_blocked_ids = socket.assigns.selected_retry_blocked_ids

    {selected_ids, selected_retry_blocked_ids} =
      if MapSet.member?(selected_ids, id) do
        {MapSet.delete(selected_ids, id), MapSet.delete(selected_retry_blocked_ids, id)}
      else
        blocked_ids =
          if selected_retry_blocked_on_page?(socket.assigns.tasks, id) do
            MapSet.put(selected_retry_blocked_ids, id)
          else
            selected_retry_blocked_ids
          end

        {MapSet.put(selected_ids, id), blocked_ids}
      end

    {:noreply, select_rows(socket, selected_ids, selected_retry_blocked_ids)}
  end

  def handle_select_all(socket) do
    all_ids = Enum.map(socket.assigns.tasks, & &1.id) |> MapSet.new()
    current = socket.assigns.selected_ids

    selected_ids =
      if MapSet.subset?(all_ids, current) do
        MapSet.new()
      else
        all_ids
      end

    selected_retry_blocked_ids =
      socket.assigns.tasks
      |> Enum.filter(&retry_blocked?/1)
      |> Enum.map(& &1.id)
      |> MapSet.new()
      |> MapSet.intersection(selected_ids)

    {:noreply, select_rows(socket, selected_ids, selected_retry_blocked_ids)}
  end

  # Preserve off-page selections. These IDs only control which actions are
  # visible. The review and approval each reauthorize the underlying proposals.
  defp select_rows(socket, selected_ids, selected_retry_blocked_ids) do
    proposal_ids =
      for %{origin: "api", task_type: type, status: status, id: id} <- socket.assigns.tasks,
          type in [:invoice_import_review, :payment_review],
          status in [:open, :in_progress],
          into: socket.assigns[:selected_proposal_ids] || MapSet.new(),
          do: id

    socket =
      if MapSet.size(selected_ids) > 1 and socket.assigns.selected_id do
        patch_detail(socket, nil)
      else
        socket
      end

    socket
    |> assign(:selected_ids, selected_ids)
    |> assign(:selected_retry_blocked_ids, selected_retry_blocked_ids)
    |> assign(:selected_proposal_ids, MapSet.intersection(selected_ids, proposal_ids))
    |> assign(:proposal_review, nil)
  end

  def handle_filter_change(%{"search" => search}, socket) do
    {:noreply,
     socket
     |> assign(:search, search)
     |> TaskFiltering.load_tasks()}
  end

  def handle_clear_selection(socket) do
    {:noreply, clear_selection(socket)}
  end

  def clear_selection(socket) do
    socket
    |> assign(:selected_ids, MapSet.new())
    |> assign(:selected_retry_blocked_ids, MapSet.new())
    |> assign(:selected_proposal_ids, MapSet.new())
    |> assign(:proposal_review, nil)
  end

  # ============================================================================
  # Task action handlers
  # ============================================================================

  def handle_resolve(%{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant.id
    user_id = socket.assigns.current_user.id
    actor = socket.assigns[:actor]

    case get_task(id, tenant_id, actor) do
      {:ok, task} ->
        case TaskResolution.resolve(task, %{resolved_by_id: user_id},
               tenant: tenant_id,
               actor: actor
             ) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:success, "Task resolved")
             |> patch_detail(nil)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to resolve task")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Task not found")}
    end
  end

  def handle_dismiss(%{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant.id
    user_id = socket.assigns.current_user.id
    actor = socket.assigns[:actor]

    case get_task(id, tenant_id, actor) do
      {:ok, task} ->
        case TaskResolution.dismiss(task, %{resolved_by_id: user_id},
               tenant: tenant_id,
               actor: actor
             ) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:success, "Task dismissed")
             |> patch_detail(nil)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to dismiss task")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Task not found")}
    end
  end

  def handle_reopen(%{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant.id
    actor = socket.assigns[:actor]

    case get_task(id, tenant_id, actor) do
      {:ok, task} ->
        case Inbox.reopen_task(task, tenant: tenant_id, actor: actor) do
          {:ok, reopened} ->
            {:noreply,
             socket
             |> put_flash(:success, "Task re-opened")
             |> clear_detail()
             |> patch_detail(reopened.id)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to re-open task")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Task not found")}
    end
  end

  def handle_bulk_dismiss(socket), do: bulk_transition(socket, :dismiss, "Dismissed", %{})

  def handle_bulk_resolve(socket) do
    bulk_transition(socket, :resolve, "Resolved", %{resolution_notes: "Bulk resolved"})
  end

  defp bulk_transition(socket, action, label, params) do
    results =
      TaskResolution.transition_selected(
        action,
        socket.assigns.selected_ids,
        Map.put(params, :resolved_by_id, socket.assigns.current_user.id),
        tenant: socket.assigns.tenant.id,
        actor: socket.assigns[:actor]
      )

    success_count = Enum.count(results, fn {_id, outcome} -> outcome == :ok end)
    task_label = if success_count == 1, do: "task", else: "tasks"
    message = "#{label} #{success_count} #{task_label}"

    socket =
      case length(results) - success_count do
        0 -> put_flash(socket, :success, message)
        failures -> put_flash(socket, :error, "#{message}, #{failures} failed")
      end

    {:noreply,
     socket
     |> clear_selection()
     |> TaskFiltering.load_tasks()}
  end

  def handle_bulk_retry(socket) do
    tenant_id = socket.assigns.tenant.id
    actor = socket.assigns[:actor]
    selected_ids = MapSet.to_list(socket.assigns.selected_ids)

    case authenticate_bulk_retry_selection(selected_ids, tenant_id, actor) do
      {:ok, selection} ->
        run_bulk_retry(socket, selection, actor)

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, bulk_retry_preflight_message(reason))}
    end
  end

  def handle_skip(socket) do
    {:noreply, select_next(socket)}
  end

  def handle_exclude(socket) do
    actor = socket.assigns[:actor]
    transaction = socket.assigns.detail

    case Banking.exclude_bank_transaction(transaction, %{reason: "excluded_via_inbox"},
           actor: actor
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:success, "Transaction excluded")
         |> TaskFiltering.load_tasks()
         |> select_next_or_clear()}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to exclude transaction")}
    end
  end

  def handle_retry_import(socket) do
    tenant_id = socket.assigns.tenant.id
    user_id = socket.assigns.current_user.id
    task = socket.assigns.detail
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case get_source_quarantine(task, tenant_id, actor) do
      {:ok, quarantine_record} ->
        case retry_quarantine_record(quarantine_record, tenant, actor) do
          {:ok, _} ->
            Inbox.resolve_task(
              task,
              %{resolved_by_id: user_id, resolution_notes: "Retry successful"},
              tenant: tenant_id,
              actor: actor
            )

            {:noreply,
             socket
             |> put_flash(:success, "Retry successful - item processed")
             |> TaskFiltering.load_tasks()
             |> select_next_or_clear()}

          {:error, {:not_retryable, message}} ->
            {:noreply, put_flash(socket, :error, message)}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, Quarantine.retry_error_message(reason))}
        end

      {:error, :no_source} ->
        {:noreply, put_flash(socket, :error, "No quarantine record found for this task")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not load quarantine record")}
    end
  end

  def handle_open_resubmit_editor(socket) do
    case socket.assigns[:detail_quarantine] do
      nil ->
        {:noreply, put_flash(socket, :error, "No quarantine record found for this task")}

      quarantine_record ->
        {:noreply,
         socket
         |> assign(:resubmit_editor_open, true)
         |> assign(:resubmit_parse_error, nil)
         |> assign(:resubmit_errors, [])
         |> assign(:resubmit_form, resubmit_form(quarantine_record.payload))}
    end
  end

  def handle_close_resubmit_editor(socket) do
    {:noreply, reset_resubmit_state(socket)}
  end

  def handle_resubmit_import_payload(%{"resubmit" => %{"payload" => json}}, socket)
      when is_binary(json) do
    with {:ok, record} <- selected_quarantine_record(socket),
         {:ok, edited} when is_map(edited) <- Jason.decode(json) do
      resubmit_edited_payload(socket, record, edited)
    else
      {:error, reason} when is_atom(reason) ->
        {:noreply, put_flash(socket, :error, "Could not load quarantine record")}

      _ ->
        resubmit_editor_error(socket, "Enter a valid JSON object")
    end
  end

  def handle_resubmit_import_payload(_params, socket) do
    resubmit_editor_error(socket, "Payload JSON is required")
  end

  defp resubmit_edited_payload(socket, record, edited) do
    {_visible, protected} = split_payload(record.payload)

    # Only the server can restore protected fields, and only for the original source.
    with true <- TaxIdPrivacy.without_identifiers(edited) == edited,
         true <- Map.take(edited, Map.keys(protected)) == %{},
         true <- protected == %{} or same_source?(record.payload, edited),
         {:ok, _result} <-
           Quarantine.resubmit!(record, Map.merge(edited, protected),
             actor: socket.assigns[:actor]
           ) do
      {:noreply,
       socket
       |> put_flash(:success, "Resubmitted edited payload")
       |> TaskFiltering.load_tasks()
       |> select_next_or_clear()}
    else
      false ->
        resubmit_editor_error(socket, "Protected fields and their source cannot be changed here")

      {:error, {:invalid_payload, errors}} ->
        messages = ErrorFormatter.validation_messages(%{"errors" => errors})

        {:noreply,
         socket
         |> refresh_detail_quarantine()
         |> assign(:resubmit_editor_open, true)
         |> assign(:resubmit_parse_error, nil)
         |> assign(:resubmit_errors, messages)
         |> assign(:resubmit_form, resubmit_form(edited))}

      {:error, reason} ->
        {:noreply,
         socket
         |> refresh_detail_quarantine()
         |> assign(:resubmit_editor_open, true)
         |> assign(:resubmit_parse_error, nil)
         |> assign(:resubmit_errors, [Quarantine.retry_error_message(reason)])
         |> assign(:resubmit_form, resubmit_form(edited))}
    end
  end

  defp resubmit_editor_error(socket, message) do
    {:noreply,
     socket
     |> assign(:resubmit_editor_open, true)
     |> assign(:resubmit_parse_error, message)
     |> assign(:resubmit_errors, [])}
  end

  def handle_answer_ai_question(_params, socket) do
    {:noreply, put_flash(socket, :info, "AI response handling coming soon")}
  end

  def handle_retry_policy_run(socket) do
    task = socket.assigns.detail

    case PolicyFailureRetry.enqueue(
           socket.assigns.tenant,
           task.id,
           socket.assigns.actor,
           %{
             request_id: socket.assigns[:inbox_request_id],
             session_digest: socket.assigns[:inbox_session_digest]
           }
         ) do
      {:ok, _job} ->
        {:noreply, put_flash(socket, :info, "Policy retry scheduled")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Policy retry rejected: #{inspect(reason)}")}
    end
  end

  # ============================================================================
  # Keyboard handlers
  # ============================================================================

  def handle_keydown(%{"key" => key} = params, socket)
      when key in ["ArrowDown", "ArrowUp", "j", "k", "Enter", "Escape"] do
    InboxKeyboard.handle_inbox_keydown(socket, params, keyboard_options(socket))
  end

  def handle_keydown(%{"key" => "n"}, socket) do
    {:noreply, select_next(socket)}
  end

  # A bank transaction can stay selected even after filtering it off the page.
  def handle_keydown(%{"key" => key}, %{assigns: %{detail_source: :bank_transaction}} = socket)
      when key in ["d", "r"], do: {:noreply, socket}

  def handle_keydown(%{"key" => "d"}, socket) do
    if socket.assigns.detail do
      task = socket.assigns.detail
      tenant_id = socket.assigns.tenant.id
      user_id = socket.assigns.current_user.id
      actor = socket.assigns[:actor]

      case TaskResolution.dismiss(task, %{resolved_by_id: user_id},
             tenant: tenant_id,
             actor: actor
           ) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(:success, "Task dismissed")
           |> TaskFiltering.load_tasks()
           |> select_next_or_clear()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Failed to dismiss task")}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_keydown(%{"key" => "r"}, socket) do
    case socket.assigns.detail do
      nil ->
        {:noreply, socket}

      %{task_type: :import_error} = task ->
        send(self(), {:trigger_retry, task.id})
        {:noreply, socket}

      task ->
        tenant_id = socket.assigns.tenant.id
        user_id = socket.assigns.current_user.id
        actor = socket.assigns[:actor]

        case Inbox.resolve_task(task, %{resolved_by_id: user_id}, tenant: tenant_id, actor: actor) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:success, "Task resolved")
             |> TaskFiltering.load_tasks()
             |> select_next_or_clear()}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to resolve task")}
        end
    end
  end

  def handle_keydown(%{"key" => "e"}, socket) do
    if socket.assigns.detail && socket.assigns.detail_source == :bank_transaction do
      send(self(), {:trigger_exclude, socket.assigns.detail.id})
      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_keydown(%{"key" => "?"}, socket) do
    {:noreply, assign(socket, :show_shortcuts, !socket.assigns.show_shortcuts)}
  end

  def handle_keydown(_params, socket) do
    {:noreply, socket}
  end

  def handle_list_keydown(%{"key" => "ArrowLeft"}, socket) do
    socket =
      if socket.assigns.page > 1 do
        socket
        |> assign(:page, socket.assigns.page - 1)
        |> TaskFiltering.load_tasks()
      else
        socket
      end

    {:noreply, select_next_or_clear(socket)}
  end

  def handle_list_keydown(%{"key" => "ArrowRight"}, socket) do
    socket =
      if socket.assigns.page < socket.assigns.total_pages do
        socket
        |> assign(:page, socket.assigns.page + 1)
        |> TaskFiltering.load_tasks()
      else
        socket
      end

    {:noreply, select_next_or_clear(socket)}
  end

  def handle_list_keydown(params, socket) do
    InboxKeyboard.handle_detail_keydown(socket, params, keyboard_options(socket))
  end

  defp keyboard_options(socket) do
    [
      items: socket.assigns.tasks,
      selected_id: socket.assigns.selected_id,
      on_select: &patch_detail/2,
      on_clear: &patch_detail(&1, nil)
    ]
  end

  def handle_toggle_shortcuts(socket) do
    {:noreply, assign(socket, :show_shortcuts, !socket.assigns.show_shortcuts)}
  end

  # ============================================================================
  # Public helpers (used by handle_params/handle_info in main module)
  # ============================================================================

  def select_task(socket, id) do
    tenant_id = socket.assigns.tenant.id
    actor = socket.assigns[:actor]
    old_id = socket.assigns.selected_id

    case read_detail(detail_source(socket.assigns, id), id, tenant_id, actor) do
      {:ok, %BankTransaction{} = transaction} ->
        socket
        |> unsubscribe_from_task(old_id)
        |> assign(:selected_id, id)
        |> assign(:open_proposal, nil)
        |> assign(:detail, transaction)
        |> assign(:detail_source, :bank_transaction)
        |> clear_quarantine_detail()
        |> assign(
          :page_title,
          "Inbox Transaction • #{Views.detail_title(transaction, :bank_transaction)}"
        )
        |> maybe_load_categorization_data_for_transaction(transaction)

      {:ok, task} ->
        socket
        |> unsubscribe_from_task(old_id)
        |> subscribe_to_task(id)
        |> assign(:selected_id, id)
        |> assign(:open_proposal, nil)
        |> assign(:detail, task)
        |> assign(:detail_source, :inbox_task)
        |> assign(:page_title, "Inbox Task • #{Views.detail_title(task, :inbox_task)}")
        |> maybe_load_categorization_data(task)
        |> maybe_load_detail_quarantine(task, tenant_id, actor)
        |> reset_resubmit_state()

      {:error, _} ->
        clear_detail(socket)
    end
  end

  # A reviewer can approve or dismiss the selected proposal from another screen.
  # Refresh the editor when the task changes status, preserving unfinished edits otherwise.
  def retain_readable_detail(
        %{assigns: %{selected_id: id, detail: %{id: id, task_type: type, status: status}}} =
          socket,
        items
      )
      when type in [:journal_entry_review, :invoice_import_review, :payment_review] do
    if Enum.any?(items, &(&1.source == :inbox_task and &1.id == id and &1.status == status)),
      do: socket,
      else: select_task(socket, id)
  end

  # A status change can move the selection off the list while it is still readable.
  def retain_readable_detail(
        %{assigns: %{selected_id: id, detail_source: source}} = socket,
        items
      )
      when is_binary(id) and source in [:inbox_task, :bank_transaction] do
    if Enum.any?(items, &(&1.source == source and &1.id == id)) or
         match?(
           {:ok, _},
           read_detail(source, id, socket.assigns.tenant.id, socket.assigns[:actor])
         ) do
      socket
    else
      clear_detail(socket)
    end
  end

  def retain_readable_detail(socket, _items), do: socket

  # Inbox links carry only an ID. A search result may be outside the current page.
  defp detail_source(assigns, id) do
    case Enum.find(assigns.tasks, &(&1.id == id)) do
      %{source: source} ->
        source

      nil when id == assigns.selected_id and not is_nil(assigns.detail_source) ->
        assigns.detail_source

      nil
      when assigns.status_filter in ["open", "all"] and
             assigns.type_filter in ["all", "transactions"] ->
        :off_page

      nil ->
        :inbox_task
    end
  end

  defp read_detail(source, id, tenant_id, actor) when source in [:bank_transaction, :off_page] do
    case Banking.list_bank_transactions_needing_attention(
           tenant: tenant_id,
           actor: actor,
           authorize?: true,
           query: [filter: [id: id], limit: 1]
         ) do
      {:ok, [transaction]} -> {:ok, transaction}
      {:ok, []} when source == :off_page -> get_task(id, tenant_id, actor)
      {:ok, []} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp read_detail(:inbox_task, id, tenant_id, actor), do: get_task(id, tenant_id, actor)

  defp get_task(id, tenant_id, actor) do
    Inbox.get_task(id, tenant: tenant_id, actor: actor, authorize?: true)
  end

  @doc "Opens a proposal beside the list, on its own row when the inbox has one."
  def select_proposal(%{assigns: %{open_proposal: %{id: id}}} = socket, id), do: socket

  def select_proposal(socket, id) do
    case FinancialProposals.get(socket.assigns[:actor], id) do
      {:ok, proposal} ->
        task_id = proposal.result["task_id"]
        socket = if task_id, do: select_task(socket, task_id), else: clear_detail(socket)

        if socket.assigns.detail,
          do: socket,
          else: assign(socket, open_proposal: proposal, page_title: "Review proposal")

      {:error, _} ->
        socket |> clear_detail() |> put_flash(:error, "Proposal unavailable.")
    end
  end

  defp open_id(%{assigns: %{open_proposal: %{id: id}}}), do: {:proposal, id}
  defp open_id(socket), do: socket.assigns.selected_id

  def clear_detail(socket) do
    socket
    |> unsubscribe_from_task(socket.assigns.selected_id)
    |> assign(:open_proposal, nil)
    |> assign(:selected_id, nil)
    |> assign(:detail, nil)
    |> assign(:detail_source, nil)
    |> assign(:page_title, "Finance Inbox")
    |> clear_categorization_data()
    |> clear_quarantine_detail()
  end

  def build_path(socket, params) do
    {id, changes} = Map.pop(params, :id)

    filters =
      %{type: socket.assigns.type_filter, status: socket.assigns.status_filter}
      |> Map.merge(changes)
      |> Map.reject(fn
        {:type, "all"} -> true
        {:status, "open"} -> true
        {_k, value} -> value in [nil, ""]
      end)
      |> Map.merge(socket.assigns[:inbox_filters] || %{})

    case id do
      {:proposal, id} -> ~p"/inbox/proposals/#{id}?#{filters}"
      id when id in [nil, ""] -> ~p"/inbox?#{filters}"
      id -> ~p"/inbox/#{id}?#{filters}"
    end
  end

  defp patch_detail(socket, id) do
    push_patch(socket, to: build_path(socket, %{id: id}))
  end

  def select_next_or_clear(socket) do
    case socket.assigns.tasks do
      [%{id: id} | _] when id == socket.assigns.selected_id -> select_task(socket, id)
      [first | _] -> patch_detail(socket, first.id)
      [] -> patch_detail(socket, nil)
    end
  end

  def unsubscribe_from_task(socket, nil), do: socket

  def unsubscribe_from_task(socket, task_id) do
    Phoenix.PubSub.unsubscribe(Backfill.PubSub, "inbox_task:#{task_id}")
    socket
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  defp maybe_load_categorization_data(socket, %{task_type: :document_review} = task) do
    socket
    |> DocumentReviewHandlers.init_document_state(task)
    |> assign(:detail_expanded, true)
  end

  defp maybe_load_categorization_data(socket, _task), do: clear_categorization_data(socket)

  defp clear_categorization_data(socket) do
    socket
    |> assign(:expense_accounts, [])
    |> assign(:revenue_accounts, [])
    |> assign(:transfer_accounts, [])
    |> assign(:categorize_form, %{})
    |> assign(:document_form, %{})
    |> assign(:doc_review_bank_accounts, [])
    |> assign(:selected_transaction_ids, MapSet.new())
    |> assign(:selected_bank_account_id, nil)
    |> assign(:line_items, [])
    |> assign(:customers, [])
    |> assign(:vendors, [])
    |> assign(:items, [])
    |> assign(:selected_customer, nil)
    |> assign(:document_preview_url, nil)
    |> assign(:document_preview_content_type, nil)
  end

  defp maybe_load_categorization_data_for_transaction(socket, transaction) do
    categorize_form = %{
      "transaction_type" => transaction.transaction_type || "expense",
      "expense_account_id" => transaction.expense_account_id,
      "revenue_account_id" => transaction.revenue_account_id,
      "transfer_account_id" => transaction.transfer_account_id,
      "customer_id" => transaction.customer_id,
      "vendor_id" => transaction.vendor_id,
      "category" => transaction.category || "",
      "save_as_rule" => false
    }

    socket
    |> CategorizationHandlers.load_transaction_choices()
    |> assign(:categorize_form, categorize_form)
    |> assign(:active_inbox_txn_tab, "overview")
    |> assign(:document_preview_url, nil)
    |> assign(:document_preview_content_type, nil)
  end

  defp subscribe_to_task(socket, nil), do: socket

  defp subscribe_to_task(socket, task_id) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Backfill.PubSub, "inbox_task:#{task_id}")
    end

    socket
  end

  defp select_next(socket) do
    InboxKeyboard.select_next(
      socket,
      socket.assigns.tasks,
      socket.assigns.selected_id,
      &patch_detail/2
    )
  end

  defp clear_quarantine_detail(socket) do
    socket
    |> assign(:detail_quarantine, nil)
    |> reset_resubmit_state()
  end

  defp reset_resubmit_state(socket) do
    socket
    |> assign(:resubmit_editor_open, false)
    |> assign(:resubmit_parse_error, nil)
    |> assign(:resubmit_errors, [])
    |> assign(:resubmit_form, resubmit_form(%{}))
  end

  # Keep the entire containing field server-side, including lists whose elements
  # could otherwise be moved or deleted while their identifiers are hidden.
  defp split_payload(payload) do
    Map.split_with(payload, fn {key, value} ->
      not TaxIdPrivacy.identifier_key?(key) and TaxIdPrivacy.without_identifiers(value) == value
    end)
  end

  defp same_source?(original, edited) do
    # The importer can derive a missing source_id from a party ID. Adding one
    # here would let hidden values be applied to an unrelated existing record.
    keys = ~w(source_system source_id connection_id id customer_id vendor_id)
    Map.take(original, keys) == Map.take(edited, keys)
  end

  defp resubmit_form(payload) do
    {visible, _protected} = split_payload(payload)
    to_form(%{"payload" => Jason.encode!(visible, pretty: true)}, as: :resubmit)
  end

  defp maybe_load_detail_quarantine(socket, task, tenant_id, actor) do
    case get_source_quarantine(task, tenant_id, actor) do
      {:ok, quarantine_record} -> assign(socket, :detail_quarantine, quarantine_record)
      _ -> assign(socket, :detail_quarantine, nil)
    end
  end

  defp refresh_detail_quarantine(socket) do
    tenant_id = socket.assigns.tenant.id
    actor = socket.assigns[:actor]

    maybe_load_detail_quarantine(socket, socket.assigns.detail, tenant_id, actor)
  end

  defp selected_quarantine_record(socket) do
    case socket.assigns[:detail_quarantine] do
      nil ->
        get_source_quarantine(
          socket.assigns.detail,
          socket.assigns.tenant.id,
          socket.assigns[:actor]
        )

      quarantine_record ->
        {:ok, quarantine_record}
    end
  end

  defp source_quarantine_id(%{source_type: "quarantine_record", source_id: id})
       when is_binary(id),
       do: id

  defp source_quarantine_id(%{metadata: %{"quarantine_id" => id}}) when is_binary(id) do
    case Ash.Type.cast_input(:uuid, id) do
      {:ok, uuid} -> uuid
      _ -> id
    end
  end

  defp source_quarantine_id(_task), do: nil

  defp get_source_quarantine(task, tenant_id, actor) do
    case source_quarantine_id(task) do
      nil -> {:error, :no_source}
      id -> {:ok, Quarantine.get!(id, tenant: tenant_id, actor: actor)}
    end
  rescue
    _error in [Ash.Error.Invalid, Ash.Error.Query.NotFound] -> {:error, :not_found}
  end

  defp retry_quarantine_record(quarantine_record, _tenant, actor) do
    if Quarantine.retryable?(quarantine_record) do
      Quarantine.retry!(quarantine_record, actor: actor, sync_inbox_task?: false)
    else
      {:error, {:not_retryable, non_retryable_message(quarantine_record)}}
    end
  end

  defp authenticate_bulk_retry_selection([], _tenant_id, _actor), do: {:ok, []}

  defp authenticate_bulk_retry_selection(ids, tenant_id, actor) do
    opts = [tenant: tenant_id, actor: actor, authorize?: true]

    with {:ok, tasks} <- Inbox.list_tasks(Keyword.put(opts, :query, filter: [id: [in: ids]])),
         true <- length(tasks) == length(ids),
         by_source = Enum.group_by(tasks, &source_quarantine_id/1),
         false <- Map.has_key?(by_source, nil),
         {:ok, records} <-
           Import.list_quarantine_records(
             Keyword.put(opts, :query, filter: [id: [in: Map.keys(by_source)]])
           ),
         true <- length(records) == map_size(by_source) do
      if Enum.any?(records, &Quarantine.gl_replay_retired?/1) do
        {:error, :gl_mutation_replay_retired}
      else
        {:ok, Enum.map(records, &{&1, Map.fetch!(by_source, &1.id)})}
      end
    else
      _ -> {:error, :bulk_retry_selection_unverified}
    end
  end

  defp run_bulk_retry(socket, selection, actor) do
    user_id = socket.assigns.current_user.id
    tenant = socket.assigns.tenant

    results =
      Enum.flat_map(selection, fn {record, tasks} ->
        result = retry_quarantine_record(record, tenant, actor)
        Enum.map(tasks, &resolve_retried_task(result, &1, tenant.id, user_id, actor))
      end)

    success_count = Enum.count(results, &(&1 == :ok))
    failed_messages = for {:failed, message} <- results, do: message
    skipped_messages = for {:skipped, message} <- results, do: message
    message = bulk_retry_message(success_count, failed_messages, skipped_messages)
    flash_type = if failed_messages == [] and skipped_messages == [], do: :info, else: :error

    {:noreply,
     socket
     |> put_flash(flash_type, message)
     |> clear_selection()
     |> TaskFiltering.load_tasks()}
  end

  defp resolve_retried_task({:ok, _result}, task, tenant_id, user_id, actor) do
    case Inbox.resolve_task(
           task,
           %{resolved_by_id: user_id, resolution_notes: "Bulk retry successful"},
           tenant: tenant_id,
           actor: actor
         ) do
      {:ok, _task} -> :ok
      {:error, _reason} -> {:failed, "Source retried but the inbox task could not be resolved"}
    end
  end

  defp resolve_retried_task(
         {:error, {:not_retryable, message}},
         _task,
         _tenant_id,
         _user_id,
         _actor
       ),
       do: {:skipped, message}

  defp resolve_retried_task({:error, reason}, _task, _tenant_id, _user_id, _actor),
    do: {:failed, Quarantine.retry_error_message(reason)}

  defp bulk_retry_preflight_message(:gl_mutation_replay_retired),
    do: Quarantine.retry_error_message(:gl_mutation_replay_retired)

  defp bulk_retry_preflight_message(:bulk_retry_selection_unverified),
    do: "Could not authenticate every selected retry item"

  defp selected_retry_blocked_on_page?(tasks, id) do
    Enum.any?(tasks, fn item -> item.id == id and retry_blocked?(item) end)
  end

  defp retry_blocked?(%{task_type: :bank_amount_change}), do: true
  defp retry_blocked?(item), do: Map.get(item, :gl_replay_retired?, false)

  defp non_retryable_message(%{workflow: "import." <> _workflow}) do
    Quarantine.retry_error_message(:legacy_import_retry_retired)
  end

  defp non_retryable_message(_quarantine_record) do
    Quarantine.retry_error_message(:unsupported_workflow)
  end

  defp bulk_retry_message(success_count, failed_messages, skipped_messages) do
    failed_count = length(failed_messages)
    skipped_count = length(skipped_messages)

    base =
      if success_count > 0 do
        "Retried #{success_count} #{item_label(success_count)}"
      else
        "No items retried"
      end

    failed_part =
      if failed_count > 0 do
        "#{failed_count} failed#{failure_reason_suffix(failed_messages)}"
      end

    skipped_part =
      if skipped_count > 0 do
        "#{skipped_count} can't be retried automatically"
      end

    [base, failed_part, skipped_part]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp failure_reason_suffix(messages) do
    messages
    |> Enum.uniq()
    |> Enum.take(2)
    |> case do
      [] -> ""
      reasons -> " (#{Enum.join(reasons, "; ")})"
    end
  end

  defp item_label(1), do: "item"
  defp item_label(_count), do: "items"
end

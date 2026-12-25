# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.InboxLive do
  alias BackfillWeb.Assistant.Context, as: AssistantContext

  @moduledoc """
  AI Finance Inbox - Unified task management interface.

  Features:
  - Standard table layout with detail pane (consistent with other list views)
  - Multiple task types: transactions, import errors, CSV review, AI questions
  - Priority ordering and bulk operations
  - Real-time updates via PubSub

  Delegates to:
  - `Views` — form components, badges, display helpers
  - `TaskActions` — event handlers, navigation, keyboard shortcuts
  - `TaskFiltering` — data loading, filtering, sorting
  - `CategorizationHandlers` — bank transaction categorization
  - `DocumentReview` / `DocumentReviewHandlers` — document review UI/logic
  """
  use BackfillWeb, :live_view

  alias Backfill.Resources.Finance.Customer
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Components.ListPage.BulkActionBar
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.InboxLive.CategorizationHandlers
  alias BackfillWeb.InboxLive.DocumentReviewHandlers
  alias BackfillWeb.InboxLive.ProposalReview
  alias BackfillWeb.InboxLive.TaskActions
  alias BackfillWeb.InboxLive.TaskFiltering
  alias BackfillWeb.InboxLive.Views
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers

  @per_page 50

  @impl true
  def mount(_params, _session, socket) do
    tenant = socket.assigns.selected_tenant
    tenant_id = tenant.id

    session_digest =
      case socket.assigns[:user_token] do
        token when is_binary(token) and token != "" ->
          :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

        _missing ->
          nil
      end

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Backfill.PubSub, "inbox:#{tenant_id}")
    end

    {:ok,
     socket
     |> assign(:tenant, tenant)
     |> assign(:inbox_request_id, Ecto.UUID.generate())
     |> assign(:inbox_session_digest, session_digest)
     |> assign(:current_page, :inbox)
     |> assign(:page_title, "Finance Inbox")
     # Filters
     |> assign(:type_filter, "all")
     |> assign(:status_filter, "open")
     |> assign(:search, "")
     # Selection
     |> assign(:selected_id, nil)
     |> TaskActions.clear_selection()
     |> stream(:proposal_previews, [])
     |> assign(:detail, nil)
     |> assign(:open_proposal, nil)
     |> assign(:detail_source, nil)
     |> assign(:detail_quarantine, nil)
     |> assign(:resubmit_editor_open, false)
     |> assign(:resubmit_parse_error, nil)
     |> assign(:resubmit_errors, [])
     |> assign(:resubmit_form, to_form(%{"payload" => ""}, as: :resubmit))
     # Pagination
     |> assign(:page, 1)
     |> assign(:per_page, @per_page)
     |> assign(:total_pages, 1)
     # Data
     |> assign(:tasks, [])
     |> assign(:total_count, 0)
     |> assign(:counts_by_type, %{})
     |> assign(:status_counts, %{open: 0, resolved: 0, dismissed: 0, all: 0})
     # Categorization form state
     |> assign(:categorize_form, %{})
     |> assign(:expense_accounts, [])
     |> assign(:revenue_accounts, [])
     |> assign(:transfer_accounts, [])
     # Sorting
     |> assign(:sort_field, "date")
     |> assign(:sort_dir, :desc)
     # UI state
     |> assign(:show_shortcuts, false)
     # Detail pane state
     |> assign(:detail_expanded, false)
     # Document review state
     |> assign(:document_form, %{})
     |> assign(:selected_transaction_ids, MapSet.new())
     |> assign(:doc_review_bank_accounts, [])
     |> assign(:selected_bank_account_id, nil)
     |> assign(:line_items, [])
     |> assign(:line_visible_columns, LineItemsColumns.default_visible(:invoice))
     |> assign(:line_column_picker_open, false)
     |> assign(:customers, [])
     |> assign(:vendors, [])
     |> assign(:items, [])
     |> assign(:selected_customer, nil)
     |> assign(:active_inbox_txn_tab, "overview")
     # Document preview state
     |> assign(:document_preview_url, nil)
     |> assign(:document_preview_content_type, nil)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    type_filter = Map.get(params, "type", "all")
    status_filter = Map.get(params, "status", "open")

    socket =
      socket
      |> assign(:current_page, :inbox)
      |> assign(:inbox_filters, Map.take(params, ["import_job_id"]))
      |> assign(:type_filter, type_filter)
      |> assign(:status_filter, status_filter)
      |> TaskFiltering.load_tasks()

    socket = assign(socket, :inbox_path, TaskActions.build_path(socket, %{}))

    socket =
      case socket.assigns.live_action do
        :index ->
          TaskActions.clear_detail(socket)

        :show ->
          # Preserve unfinished edits if the same record stays open across filter changes.
          if socket.assigns.selected_id == params["id"],
            do: socket,
            else: TaskActions.select_task(socket, params["id"])

        :proposal ->
          TaskActions.select_proposal(socket, params["id"])
      end

    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    columns = [
      %{id: "date", label: "Date", sortable: true, width: "w-32"},
      %{id: "type", label: "Type", sortable: true, width: "w-24"},
      %{id: "title", label: "Title", sortable: true},
      %{id: "status", label: "Status", sortable: true, width: "w-24"}
    ]

    assigns =
      assigns
      |> assign(:columns, columns)
      |> assign(:bulk_actions, bulk_actions(assigns))

    ~H"""
    <div id="assistant-page-context" phx-hook="AssistantContext" data-assistant-context data-type={if @detail_source == :bank_transaction, do: "bank_transaction", else: "inbox_task"} data-id={@detail && @detail.id || ""}></div>
    <ListPageLayout.list_page_layout
      title="Finance Inbox"
      total_count={@total_count}
      selected_count={MapSet.size(@selected_ids)}
      show_detail={@detail != nil or @open_proposal != nil}
      page={@page}
      total_pages={@total_pages}
      per_page={@per_page}
      record_name="tasks"
    >
      <:header_actions>
        <button
          type="button"
          phx-click={JS.dispatch("phx:trigger-upload")}
          class="btn btn-primary"
        >
          <.icon name="hero-document-magnifying-glass" class="size-4" />
          Scan Document
        </button>
      </:header_actions>

      <:title_tabs>
        <div class="inline-flex rounded-lg border border-neutral bg-base-200 p-1">
          <Views.type_tab
            type="all"
            label="All"
            count={Map.get(@counts_by_type, :all, 0)}
            active={@type_filter == "all"}
          />
          <Views.type_tab
            type="transactions"
            label="Transactions"
            count={Map.get(@counts_by_type, :transactions, 0)}
            active={@type_filter == "transactions"}
          />
          <Views.type_tab
            type="document_review"
            label="Documents"
            count={Map.get(@counts_by_type, :document_review, 0)}
            active={@type_filter == "document_review"}
          />
          <Views.type_tab type="drafts" label="Proposals" count={Map.get(@counts_by_type, :drafts, 0)} active={@type_filter == "drafts"} />
          <Views.type_tab
            type="errors"
            label="Errors"
            count={Map.get(@counts_by_type, :errors, 0)}
            active={@type_filter == "errors"}
          />
        </div>
      </:title_tabs>

      <:filters>
        <div class="px-6 py-3 bg-base-100 border-b border-neutral">
          <div class="flex flex-wrap items-center gap-4">
            <%!-- Status Filter Dropdown --%>
            <.form for={%{}} as={:status} phx-change="status_filter_change">
              <.styled_select
                name="status_filter"
                value={@status_filter}
                label="Status"
                options={[
                  {"Open (#{@status_counts[:open] || 0})", "open"},
                  {"Resolved (#{@status_counts[:resolved] || 0})", "resolved"},
                  {"Dismissed (#{@status_counts[:dismissed] || 0})", "dismissed"},
                  {"All Status (#{@status_counts[:all] || 0})", "all"}
                ]}
                wrapper_class="min-w-[160px]"
              />
            </.form>

            <div class="flex-1" />

            <%!-- Search --%>
            <.form for={%{}} as={:filter} phx-change="filter_change">
              <div class="relative">
                <input
                  type="text"
                  name="search"
                  value={@search}
                  placeholder="Search tasks or batch IDs..."
                  phx-debounce="300"
                  class="w-64 pl-9 pr-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary focus:border-primary"
                />
                <.icon
                  name="hero-magnifying-glass"
                  class="absolute left-3 top-2.5 size-4 text-base-content/50"
                />
              </div>
            </.form>
          </div>
        </div>
      </:filters>

      <:table>
        <DataTable.data_table
          id="inbox-table"
          records={@tasks}
          columns={@columns}
          selected_ids={@selected_ids}
          selected_id={@selected_id}
          sort_field={@sort_field}
          sort_dir={@sort_dir}
          sort_event="sort_change"
          show_detail={@detail != nil or @open_proposal != nil}
          row_click_event="select_record"
          toggle_select_event="toggle_select"
          select_all_event="select_all"
          empty_icon="hero-inbox"
          empty_title="Inbox zero!"
          empty_subtitle="No tasks need attention"
        >
          <:row :let={item}>
            <td class="px-4 py-3 text-sm text-base-content">
              {Views.format_date(item.date)}
            </td>
            <td class="px-4 py-3">
              <Views.task_type_badge type={item.task_type} />
            </td>
            <td class="px-4 py-3">
              <div class="flex flex-col">
                <span class="text-sm font-medium text-base-content truncate max-w-md">
                  {item.title}
                </span>
                <%= if item.description do %>
                  <span class="text-xs text-base-content/60 truncate max-w-md">
                    {item.description}
                  </span>
                <% end %>
                <span :if={item.origin == "api"} class="text-xs text-primary truncate max-w-md">
                  API submission<span :if={item.batch_id}> · Batch {item.batch_id}</span>
                </span>
              </div>
            </td>
            <td class="px-4 py-3">
              <Views.status_badge status={item.status} />
            </td>
          </:row>
        </DataTable.data_table>
      </:table>

      <:detail>
        <%= if @detail do %>
          <DetailPane.detail_pane
            id="inbox-detail-pane"
            title={Views.detail_title(@detail, @detail_source)}
            split={@detail_source == :inbox_task and Views.proposal?(@detail)}
            breadcrumbs={[{"Inbox", @inbox_path}]}
            expanded={@detail_expanded}
            on_toggle_expand="toggle_detail_expand"
            content_scrollable={
              !(@detail_source != :bank_transaction &&
                  @detail.task_type == :document_review && @document_preview_url)
            }
          >
            <:actions>
              <Views.detail_actions {assigns} />
            </:actions>
            <:footer :if={@detail_source != :bank_transaction and Views.footer?(@detail)}>
              <Views.detail_footer {assigns} />
            </:footer>
            <Views.detail_content {assigns} />
          </DetailPane.detail_pane>
        <% end %>
        <DetailPane.detail_pane
          :if={@open_proposal}
          id="inbox-detail-pane"
          title="Review proposal"
          split
          breadcrumbs={[{"Inbox", @inbox_path}]}
          expanded={@detail_expanded}
          on_toggle_expand="toggle_detail_expand"
        >
          <Views.proposal_review proposal_id={@open_proposal.id} actor={@actor} />
        </DetailPane.detail_pane>
      </:detail>

      <:bulk_actions>
        <BulkActionBar.bulk_action_bar
          selected_count={MapSet.size(@selected_ids)}
          actions={@bulk_actions}
        />
      </:bulk_actions>
    </ListPageLayout.list_page_layout>

    <ProposalReview.dialog :if={@proposal_review} review={@proposal_review} previews={@streams.proposal_previews} />

    <.live_component
      module={PartyCreatorPane}
      id={PartyCreatorPane.component_id()}
      tenant={@tenant}
      actor={@actor}
    />

    <%!-- Keyboard Shortcuts Modal --%>
    <%= if @show_shortcuts do %>
      <div
        class="fixed inset-0 z-50 flex items-center justify-center bg-base-300/50"
        phx-click="toggle_shortcuts"
      >
        <div
          class="bg-base-100 rounded-lg shadow-xl p-6 max-w-md w-full mx-4"
          phx-click-away="toggle_shortcuts"
        >
          <div class="flex items-center justify-between mb-4">
            <h3 class="text-lg font-semibold">Keyboard Shortcuts</h3>
            <button
              type="button"
              phx-click="toggle_shortcuts"
              class="text-base-content/60 hover:text-base-content"
            >
              <.icon name="hero-x-mark" class="size-5" />
            </button>
          </div>
          <div class="space-y-3 text-sm">
            <div class="font-medium text-base-content/60 uppercase text-xs">Navigation</div>
            <div class="grid grid-cols-2 gap-2">
              <div><kbd class="kbd kbd-sm">↑</kbd> / <kbd class="kbd kbd-sm">k</kbd></div>
              <div>Previous task</div>
              <div><kbd class="kbd kbd-sm">↓</kbd> / <kbd class="kbd kbd-sm">j</kbd></div>
              <div>Next task</div>
              <div><kbd class="kbd kbd-sm">Enter</kbd></div>
              <div>Select task</div>
              <div><kbd class="kbd kbd-sm">Esc</kbd></div>
              <div>Deselect</div>
            </div>
            <div class="font-medium text-base-content/60 uppercase text-xs mt-4">Actions</div>
            <div class="grid grid-cols-2 gap-2">
              <div><kbd class="kbd kbd-sm">r</kbd></div>
              <div>Resolve / Retry</div>
              <div><kbd class="kbd kbd-sm">d</kbd></div>
              <div>Dismiss</div>
              <div><kbd class="kbd kbd-sm">e</kbd></div>
              <div>Exclude (transactions)</div>
              <div><kbd class="kbd kbd-sm">n</kbd></div>
              <div>Next task</div>
              <div><kbd class="kbd kbd-sm">?</kbd></div>
              <div>Toggle this help</div>
            </div>
          </div>
        </div>
      </div>
    <% end %>
    """
  end

  defp bulk_actions(%{selected_ids: ids, selected_proposal_ids: ids}) do
    [
      %{
        id: :review,
        label: "Review selected",
        icon: "hero-document-magnifying-glass",
        event: "review_selected"
      },
      %{id: :dismiss, label: "Dismiss", icon: "hero-x-mark", event: "bulk_dismiss"}
    ]
  end

  defp bulk_actions(%{selected_retry_blocked_ids: selected_retry_blocked_ids}) do
    actions = [
      %{id: :resolve, label: "Resolve", icon: "hero-check", event: "bulk_resolve"},
      %{id: :dismiss, label: "Dismiss", icon: "hero-x-mark", event: "bulk_dismiss"}
    ]

    if MapSet.size(selected_retry_blocked_ids) == 0 do
      [%{id: :retry, label: "Retry", icon: "hero-arrow-path", event: "bulk_retry"} | actions]
    else
      actions
    end
  end

  # ============================================================================
  # Event handler dispatch
  # ============================================================================

  @impl true
  def handle_event("assistant_category", params, socket),
    do: AssistantContext.use_category(socket, socket.assigns.detail, params)

  def handle_event("close_detail", params, socket),
    do: TaskActions.handle_close_detail(params, socket)

  @impl true
  def handle_event("set_type_filter", params, socket),
    do: TaskActions.handle_set_type_filter(params, socket)

  @impl true
  def handle_event("status_filter_change", params, socket),
    do: TaskActions.handle_status_filter_change(params, socket)

  @impl true
  def handle_event("next_page", _, socket), do: TaskActions.handle_next_page(socket)

  @impl true
  def handle_event("prev_page", _, socket), do: TaskActions.handle_prev_page(socket)

  @impl true
  def handle_event("select_record", params, socket),
    do: TaskActions.handle_select_record(params, socket)

  @impl true
  def handle_event("toggle_detail_expand", _, socket),
    do: TaskActions.handle_toggle_detail_expand(socket)

  @impl true
  def handle_event("toggle_select", params, socket),
    do: TaskActions.handle_toggle_select(params, socket)

  @impl true
  def handle_event("select_all", _, socket), do: TaskActions.handle_select_all(socket)

  @impl true
  def handle_event("filter_change", params, socket),
    do: TaskActions.handle_filter_change(params, socket)

  @impl true
  def handle_event("sort_change", %{"field" => field}, socket) do
    {sort_field, sort_dir} =
      if socket.assigns.sort_field == field do
        {field, if(socket.assigns.sort_dir == :asc, do: :desc, else: :asc)}
      else
        {field, :asc}
      end

    {:noreply,
     socket
     |> assign(:sort_field, sort_field)
     |> assign(:sort_dir, sort_dir)
     |> TaskFiltering.load_tasks()}
  end

  @impl true
  def handle_event("clear_selection", _, socket), do: TaskActions.handle_clear_selection(socket)

  @impl true
  def handle_event("review_selected", _, socket), do: ProposalReview.open(socket)

  @impl true
  def handle_event("leave_open", params, socket), do: ProposalReview.leave_open(socket, params)

  @impl true
  def handle_event("approve_selected", params, socket), do: ProposalReview.approve(socket, params)

  @impl true
  def handle_event("close_proposal_review", _, socket),
    do: {:noreply, assign(socket, :proposal_review, nil)}

  @impl true
  def handle_event("resolve", params, socket), do: TaskActions.handle_resolve(params, socket)

  @impl true
  def handle_event("dismiss", params, socket), do: TaskActions.handle_dismiss(params, socket)

  @impl true
  def handle_event("reopen", params, socket), do: TaskActions.handle_reopen(params, socket)

  @impl true
  def handle_event("bulk_dismiss", _, socket), do: TaskActions.handle_bulk_dismiss(socket)

  @impl true
  def handle_event("bulk_resolve", _, socket), do: TaskActions.handle_bulk_resolve(socket)

  @impl true
  def handle_event("bulk_retry", _, socket), do: TaskActions.handle_bulk_retry(socket)

  @impl true
  def handle_event("skip", _, socket), do: TaskActions.handle_skip(socket)

  @impl true
  def handle_event("exclude", _, socket), do: TaskActions.handle_exclude(socket)

  @impl true
  def handle_event("retry_import", _, socket), do: TaskActions.handle_retry_import(socket)

  @impl true
  def handle_event("open_resubmit_editor", _, socket),
    do: TaskActions.handle_open_resubmit_editor(socket)

  @impl true
  def handle_event("close_resubmit_editor", _, socket),
    do: TaskActions.handle_close_resubmit_editor(socket)

  @impl true
  def handle_event("resubmit_import_payload", params, socket),
    do: TaskActions.handle_resubmit_import_payload(params, socket)

  @impl true
  def handle_event("answer_ai_question", params, socket),
    do: TaskActions.handle_answer_ai_question(params, socket)

  @impl true
  def handle_event("retry_policy_run", _, socket),
    do: TaskActions.handle_retry_policy_run(socket)

  @impl true
  def handle_event("keydown", params, socket), do: TaskActions.handle_keydown(params, socket)

  @impl true
  def handle_event("list_keydown", params, socket),
    do: TaskActions.handle_list_keydown(params, socket)

  @impl true
  def handle_event("toggle_shortcuts", _, socket),
    do: TaskActions.handle_toggle_shortcuts(socket)

  # Categorization handlers
  @impl true
  def handle_event("categorize_form_change", params, socket),
    do: CategorizationHandlers.handle_categorize_form_change(params, socket)

  @impl true
  def handle_event("apply_suggestion", params, socket),
    do: CategorizationHandlers.handle_apply_suggestion(params, socket)

  @impl true
  def handle_event("dismiss_suggestion", params, socket),
    do: CategorizationHandlers.handle_dismiss_suggestion(params, socket)

  @impl true
  def handle_event("categorize_transaction", params, socket),
    do: CategorizationHandlers.handle_categorize_transaction(params, socket)

  @impl true
  def handle_event("post_transaction", params, socket),
    do: CategorizationHandlers.handle_post_transaction(params, socket)

  @impl true
  def handle_event("change_inbox_txn_tab", %{"tab" => tab}, socket),
    do: {:noreply, assign(socket, :active_inbox_txn_tab, tab)}

  # Document review handlers
  @impl true
  def handle_event("document_form_change", params, socket),
    do: DocumentReviewHandlers.handle_form_change(params, socket)

  @impl true
  def handle_event("toggle_stmt_txn", params, socket),
    do: DocumentReviewHandlers.handle_toggle_stmt_txn(params, socket)

  @impl true
  def handle_event("select_all_stmt_txns", _, socket),
    do: DocumentReviewHandlers.handle_select_all_stmt_txns(socket)

  @impl true
  def handle_event("deselect_all_stmt_txns", _, socket),
    do: DocumentReviewHandlers.handle_deselect_all_stmt_txns(socket)

  @impl true
  def handle_event("add_line", _, socket), do: DocumentReviewHandlers.handle_add_line(socket)

  @impl true
  def handle_event("remove_line", params, socket),
    do: DocumentReviewHandlers.handle_remove_line(params, socket)

  @impl true
  def handle_event("toggle_line_column", params, socket),
    do: DocumentReviewHandlers.handle_toggle_line_column(params, socket)

  @impl true
  def handle_event("toggle_line_column_picker", _params, socket),
    do: DocumentReviewHandlers.handle_toggle_line_column_picker(socket)

  @impl true
  def handle_event("close_line_column_picker", _params, socket),
    do: DocumentReviewHandlers.handle_close_line_column_picker(socket)

  @impl true
  def handle_event("line_item_selected", params, socket),
    do: DocumentReviewHandlers.handle_line_item_selected(params, socket)

  @impl true
  def handle_event("reorder_lines", %{"from" => from, "to" => to}, socket) do
    line_items = socket.assigns.line_items
    {item, rest} = List.pop_at(line_items, from)
    updated = List.insert_at(rest, to, item)
    document_form = Map.put(socket.assigns.document_form, "line_items", updated)

    {:noreply,
     socket
     |> assign(:line_items, updated)
     |> assign(:document_form, document_form)}
  end

  @impl true
  def handle_event("retry_extraction", params, socket),
    do: DocumentReviewHandlers.handle_retry_extraction(params, socket)

  @impl true
  def handle_event("approve_document", params, socket),
    do: DocumentReviewHandlers.handle_approve(params, socket)

  # ============================================================================
  # handle_info callbacks
  # ============================================================================

  @impl true
  def handle_info({:trigger_retry, task_id}, socket) do
    handle_event("retry_import", %{"id" => task_id}, socket)
  end

  @impl true
  def handle_info({:trigger_exclude, task_id}, socket) do
    handle_event("exclude", %{"id" => task_id}, socket)
  end

  @impl true
  def handle_info({"customer_selected", %{id: customer_id}}, socket) do
    customer =
      if customer_id && customer_id != "" do
        Enum.find(socket.assigns.customers, &(&1.id == customer_id))
      end

    document_form = Map.put(socket.assigns.document_form, "customer_id", customer_id)

    {:noreply,
     socket
     |> assign(:selected_customer, customer)
     |> assign(:document_form, document_form)}
  end

  @impl true
  def handle_info({"open_party_creator", payload}, socket),
    do: DocumentFormHelpers.open_party_creator(payload, socket)

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({:party_created, %{party: customer, party_type: :customer}}, socket) do
    customers = load_document_review_customers(socket)
    document_form = Map.put(socket.assigns.document_form, "customer_id", customer.id)

    {:noreply,
     socket
     |> assign(:customers, customers)
     |> assign(:selected_customer, customer)
     |> assign(:document_form, document_form)}
  end

  @impl true
  def handle_info({"item_selected", %{id: item_id, transaction_id: index_str}}, socket) do
    index = String.to_integer(index_str)

    socket =
      if item_id && item_id != "" do
        item = Enum.find(socket.assigns.items, &(&1.id == item_id))

        if item do
          line_items =
            List.update_at(socket.assigns.line_items, index, &set_line_item(&1, item))
            |> LineItemsEditor.ensure_trailing_empty_line()

          assign(socket, :line_items, line_items)
        else
          socket
        end
      else
        line_items =
          List.update_at(socket.assigns.line_items, index, fn line ->
            line
            |> Map.put("item_id", nil)
            |> Map.put("account_id", nil)
          end)

        assign(socket, :line_items, line_items)
      end

    {:noreply, socket}
  end

  # SearchableSelect callbacks for inbox bank transaction categorization
  @impl true
  def handle_info({"select_account", payload}, socket),
    do: CategorizationHandlers.handle_select_account_info(payload, socket)

  @impl true
  def handle_info({"select_party", payload}, socket),
    do: CategorizationHandlers.handle_select_party_info(payload, socket)

  @impl true
  def handle_info(:reload_and_advance, socket) do
    {:noreply,
     socket
     |> TaskFiltering.load_tasks()
     |> TaskActions.select_next_or_clear()}
  end

  @impl true
  def handle_info(:reload_and_clear, socket) do
    TaskActions.handle_close_detail(%{}, socket)
  end

  @impl true
  def handle_info({:financial_proposal_updated, proposal}, socket) do
    socket = TaskFiltering.load_tasks(socket)

    socket =
      if (socket.assigns.detail_source == :inbox_task and socket.assigns.detail) &&
           socket.assigns.detail.id == proposal.result["task_id"] do
        TaskActions.select_task(socket, proposal.result["task_id"])
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:inbox_task_updated, task_id, fields}, socket),
    do: DocumentReviewHandlers.handle_task_updated(task_id, fields, socket)

  @impl true
  def handle_info({:inbox_updated, :bank_amount_change}, socket) do
    socket = TaskFiltering.load_tasks(socket)

    case socket.assigns.detail do
      %{task_type: :bank_amount_change, id: id} -> {:noreply, TaskActions.select_task(socket, id)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:inbox_updated, _task}, socket) do
    {:noreply, TaskFiltering.load_tasks(socket)}
  end

  @impl true
  def handle_info({:task_created, _task}, socket) do
    {:noreply, TaskFiltering.load_tasks(socket)}
  end

  defp set_line_item(line, item) do
    line = line |> Map.put("item_id", item.id) |> Map.put("account_id", item.revenue_account_id)

    if (line["description"] || "") == "",
      do: Map.put(line, "description", item.description || item.name),
      else: line
  end

  defp load_document_review_customers(socket) do
    tenant = socket.assigns.tenant

    Customer
    |> Ash.Query.for_read(:read, %{}, actor: socket.assigns[:actor], tenant: tenant.id)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read!()
  end
end

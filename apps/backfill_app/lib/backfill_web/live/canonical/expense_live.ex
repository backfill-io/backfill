# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ExpenseLive do
  @moduledoc """
  LiveView for expense management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane
  - Bulk selection and actions (approve, reject, export)
  - Collapsible grouping by category, status, or month
  - Column visibility controls
  - Keyboard navigation (j/k, arrows, Enter, Escape)
  - Receipt preview, OCR results, and ledger entries
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Canonical.ExpenseLive.Data
  alias BackfillWeb.Canonical.ExpenseLive.Form
  alias BackfillWeb.Canonical.ExpenseLive.Views
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.ExpenseListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [is_dimension_selection: 1, load_dimensions: 1]

  @filter_spec [
    search: "search",
    status: "status",
    category: "category",
    source: "source",
    date_from: {"from", :date},
    date_to: {"to", :date}
  ]

  use BackfillWeb.ListPage,
    id_filters: [vendor_id: :vendor_filter, import_job_id: :import_job_id],
    config_module: ExpenseListConfig,
    resource_name: :expenses,
    load_fn: :load_expenses,
    push_url_fn: :push_url_params,
    select_fn: :select_expense,
    clear_fn: :clear_selection,
    load_detail_fn: {BackfillWeb.Canonical.ExpenseLive.Data, :load_expense_detail},
    contract: Backfill.Contracts.Surface.Expense,
    saved_views: %{
      scope: :expenses,
      base_path: "/expenses",
      url_keys: %{"vendor_filter" => "vendor_id"},
      filter_keys: %{
        "vendor_id" => {:assign, :vendor_filter},
        "search" => :search,
        "status" => :status,
        "category" => :category,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> Mount.init_list_assigns(config_module: ExpenseListConfig, resource_name: :expenses)
     # Expense-specific assigns
     |> assign(:bulk_action_account_id, nil)
     |> assign(:expense_action_command_key, Ecto.UUID.generate())
     |> assign(:expense_bulk_command_key, Ecto.UUID.generate())
     |> assign(:journal_entries, [])
     |> assign(:activity_timeline, [])
     |> assign(:related_documents, [])
     |> assign(:payment_account_id, nil)
     |> assign(:line_items, [])
     |> assign(:detail_line_items, [])
     |> assign(:line_visible_columns, LineItemsColumns.default_visible(:expense))
     |> assign(:line_column_picker_open, false)
     |> assign(:removed_line, nil)
     # Saved views
     |> assign(:saved_views, [])
     |> assign(:selected_view_id, nil)
     |> assign(:show_save_modal, false)
     |> assign(:selected_vendor_id, nil)
     |> allow_upload(:receipt,
       accept: ~w(.jpg .jpeg .png .gif .webp .pdf),
       max_entries: 1,
       max_file_size: 10_000_000
     )
     |> assign(:expense_account_options, [])
     |> assign(:payment_account_options, [])
     |> assign(:vendor_filter, nil)
     |> assign(:classes, [])
     |> assign(:locations, [])
     |> assign(:dimension_class, nil)
     |> assign(:dimension_location, nil)
     |> assign(:dimensions_per_line, false)
     |> DocumentFormTotals.assign_defaults()
     |> then(fn socket ->
       if connected?(socket) do
         socket
         |> Data.load_expense_accounts()
         |> Data.load_payment_account_options()
         |> load_dimensions()
         |> load_saved_views()
       else
         socket
       end
     end), layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = __lp_ensure_list_loaded__(socket, params)

    socket =
      case socket.assigns.live_action do
        :show ->
          expense_id = params["id"]

          socket
          |> assign(:selected_id, expense_id)
          |> Data.load_expense_detail(expense_id)

        :new ->
          payment_account_id = params["payment_account_id"]

          socket
          |> assign(:form_mode, :new)
          |> assign(:expense_command_key, Ecto.UUID.generate())
          |> assign(
            :form,
            to_form(
              Form.default_expense_form_data(socket.assigns.selected_tenant.functional_currency)
            )
          )
          |> assign(:selected_expense, nil)
          |> assign(:selected_id, nil)
          |> assign(:selected_vendor_id, nil)
          |> assign(:payment_account_id, payment_account_id)
          |> assign(:line_items, [LineItemsEditor.initial_expense_line_item()])
          |> DocumentFormTotals.reset()

        :edit ->
          socket
          |> Form.load_expense_for_edit(params["id"])
          |> assign(:expense_command_key, Ecto.UUID.generate())

        :index ->
          socket =
            socket
            |> assign(:form_mode, nil)
            |> assign(:form, nil)
            |> assign(:expense_command_key, nil)

          case params["id"] do
            id when id not in [nil, ""] ->
              socket
              |> assign(:selected_id, id)
              |> Data.load_expense_detail(id)

            _ ->
              socket
              |> assign(:selected_id, nil)
              |> assign(:selected_expense, nil)
          end
      end

    {:noreply, socket}
  end

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(socket, params, @filter_spec, &push_url_params/1,
        replace: true,
        reset: [selected_id: nil, selected_expense: nil],
        oldest_first: "pending"
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, [], &push_url_params/1, vendor_filter: nil)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "expense", socket.assigns.selected_expense.id)

  @impl true
  def handle_event("bulk_action:" <> action_id, _params, socket) do
    bulk_actions = ExpenseListConfig.bulk_actions()
    action_def = Enum.find(bulk_actions, &(&1.id == action_id))

    if action_def && (action_def[:dangerous?] || action_def[:requires_input?]) do
      {:noreply,
       open_bulk_modal(socket, action_id,
         records_key: :expenses,
         actions: bulk_actions,
         extra_assigns: %{bulk_action_account_id: nil}
       )}
    else
      selected_records =
        socket.assigns.expenses
        |> Enum.filter(&MapSet.member?(socket.assigns.selected_ids, &1.id))

      {:noreply, Data.execute_bulk_action(socket, action_id, selected_records)}
    end
  end

  @impl true
  def handle_event("confirm_bulk_action", _params, socket) do
    {:noreply,
     confirm_bulk_action(socket, &Data.execute_bulk_action/3,
       extra_reset: %{bulk_action_account_id: nil}
     )}
  end

  @impl true
  def handle_event("cancel_bulk_action", _params, socket) do
    {:noreply, cancel_bulk_action(socket, extra_reset: %{bulk_action_account_id: nil})}
  end

  @impl true
  def handle_event("cancel_form", _params, socket) do
    socket =
      socket
      |> assign(:form_mode, nil)
      |> assign(:form, nil)
      |> assign(:expense_command_key, nil)
      |> assign(:selected_id, nil)
      |> assign(:selected_expense, nil)

    {:noreply, push_url_params(socket)}
  end

  # Form events — delegated to Form module
  @impl true
  def handle_event("validate", %{"expense" => _} = params, socket),
    do: Form.handle_validate(params, socket)

  @impl true
  def handle_event("save", %{"expense" => _} = params, socket) do
    case Form.handle_save(params, socket) do
      {:ok, socket} -> {:noreply, push_url_params(socket)}
      {:noreply, _} = error_reply -> error_reply
    end
  end

  # Status transition events — delegated to Form module
  @impl true
  def handle_event("submit_expense", params, socket),
    do: Form.handle_submit_expense(params, socket)

  @impl true
  def handle_event("approve_expense", params, socket),
    do: Form.handle_approve_expense(params, socket)

  @impl true
  def handle_event("reject_expense", params, socket),
    do: Form.handle_reject_expense(params, socket)

  @impl true
  def handle_event("void_expense", params, socket),
    do: Form.handle_void_expense(params, socket)

  # Receipt events — delegated to Form module
  @impl true
  def handle_event("upload_receipt", params, socket),
    do: Form.handle_upload_receipt(params, socket)

  @impl true
  def handle_event("download_receipt", params, socket),
    do: Form.handle_download_receipt(params, socket)

  @impl true
  def handle_event("validate_receipt_upload", params, socket),
    do: Form.handle_validate_receipt_upload(params, socket)

  @impl true
  def handle_event("cancel_receipt_upload", params, socket),
    do: Form.handle_cancel_receipt_upload(params, socket)

  @impl true
  def handle_event("apply_ocr_data", _params, socket) do
    expense = socket.assigns.selected_expense

    if is_nil(expense),
      do: {:noreply, put_flash(socket, :error, "Please select an expense first")},
      else: {:noreply, put_flash(socket, :info, "No OCR data to apply")}
  end

  # Line item events — delegated to Form module
  @impl true
  def handle_event("add_line", params, socket),
    do: Form.handle_add_line(params, socket)

  @impl true
  def handle_event("undo_remove_line", _params, socket),
    do: Form.handle_undo_remove_line(socket)

  @impl true
  def handle_event("remove_line", params, socket),
    do: Form.handle_remove_line(params, socket)

  @impl true
  def handle_event("reorder_lines", params, socket),
    do: Form.handle_reorder_lines(params, socket)

  @impl true
  def handle_event("toggle_line_column", %{"key" => key}, socket) do
    visible =
      LineItemsColumns.toggle_visible(socket.assigns.line_visible_columns, key, :expense)

    {:noreply, assign(socket, :line_visible_columns, visible)}
  end

  @impl true
  def handle_event("toggle_line_column_picker", _params, socket) do
    {:noreply, assign(socket, :line_column_picker_open, !socket.assigns.line_column_picker_open)}
  end

  @impl true
  def handle_event("close_line_column_picker", _params, socket) do
    {:noreply, assign(socket, :line_column_picker_open, false)}
  end

  # Transaction calculator events
  @impl true
  def handle_event("recalculate", _params, socket),
    do: DocumentFormTotals.handle_recalculate(socket, "Expense", &Form.build_calculation_draft/1)

  defp build_export_query(socket), do: Data.export_query(socket)

  # Delegates for ListPage macro
  defp load_expenses(socket), do: Data.load_expenses(socket)

  defp execute_bulk_action(socket, action, records),
    do: Data.execute_bulk_action(socket, action, records)

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"line_account_selected", %{id: account_id, transaction_id: idx_str}}, socket) do
    idx = String.to_integer(idx_str)
    line_items = socket.assigns.line_items

    account_code = Data.find_account_name(socket.assigns.expense_account_options, account_id)

    line_items =
      List.update_at(line_items, idx, fn line ->
        line
        |> Map.put("expense_account_id", account_id)
        |> Map.put("expense_account_code", account_code)
      end)
      |> LineItemsEditor.ensure_trailing_empty_expense_line()

    {:noreply, assign(socket, :line_items, line_items)}
  end

  @impl true
  def handle_info({"payment_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :payment_account_id, id)}
  end

  @impl true
  def handle_info({"bulk_account_selected", %{id: id}}, socket) do
    account_id = if id == "", do: nil, else: id
    {:noreply, assign(socket, :bulk_action_account_id, account_id)}
  end

  @impl true
  def handle_info({"filter_vendor_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :vendor_filter, id, &push_url_params/1)

  @impl true
  def handle_info({"vendor_selected", %{id: vendor_id}}, socket) do
    {:noreply,
     socket
     |> assign(:selected_vendor_id, if(vendor_id == "", do: nil, else: vendor_id))
     |> DocumentFormTotals.mark_stale()}
  end

  @impl true
  def handle_info({"open_party_creator", payload}, socket) do
    DocumentFormHelpers.open_party_creator(payload, socket)
  end

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({:party_created, %{party: vendor, party_type: :vendor}}, socket) do
    {:noreply,
     socket
     |> assign(:selected_vendor_id, vendor.id)}
  end

  def handle_info({event, payload}, socket) when is_dimension_selection(event),
    do: DocumentFormHelpers.select_dimension(event, payload, socket)
end

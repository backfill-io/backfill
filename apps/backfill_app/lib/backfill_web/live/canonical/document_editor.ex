# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Live.Canonical.DocumentEditor do
  @moduledoc "Shared state and line editing for canonical document forms."

  import Phoenix.Component, only: [assign: 2, assign: 3, to_form: 1]
  import Phoenix.LiveView, only: [push_navigate: 2, put_flash: 3]

  alias Backfill.ApprovalSettings
  alias Backfill.Permissions
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.DocumentLineItems
  alias BackfillWeb.Live.Canonical.TransactionCalculation

  def show(socket, id, load_detail) do
    socket |> assign(:selected_id, id) |> load_detail.(id) |> assign(form_mode: nil, form: nil)
  end

  def new_form(socket, selected, defaults) do
    form = to_form(defaults.(socket.assigns.selected_tenant.functional_currency))
    socket |> assign(selected, nil) |> assign(selected_id: nil, form_mode: :new, form: form)
  end

  @doc """
  Prefill a new form from an authorized source without entering edit mode.
  Only the per-document callback selects which header fields to carry over.
  """
  def duplicate(socket, %{"duplicate_from" => id}, get, index_path, prefill) do
    %{tenant: tenant, actor: actor} = socket.assigns
    opts = [tenant: tenant.id, actor: actor]

    with true <- Permissions.permitted_in_tenant?(actor, tenant.id, "finance:write"),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %{id: ^id} = source} <- get.(id, opts),
         {:ok, lines, dimensions} <- DocumentLineItems.load_for_duplicate(id, opts) do
      socket
      |> assign(
        new_record_action: "Duplicate",
        dimension_class: dimensions["class"],
        dimension_location: dimensions["location"]
      )
      |> prefill_source(source, lines, prefill)
    else
      _ ->
        socket
        |> put_flash(:error, "This record is unavailable to duplicate.")
        |> push_navigate(to: index_path)
    end
  end

  def duplicate(socket, _params, _get, _index_path, _prefill) do
    assign(socket, new_record_action: "New", dimension_class: nil, dimension_location: nil)
  end

  defp prefill_source(socket, source, [], prefill) do
    socket
    |> put_flash(
      :info,
      "The original has no line items. Review the amount and tax before saving."
    )
    |> prefill.(source, [DocumentLineItems.header_line(source)])
  end

  defp prefill_source(socket, source, lines, prefill), do: prefill.(socket, source, lines)

  def prefill(socket, fields, lines) do
    assign(socket,
      form: to_form(Map.merge(socket.assigns.form.params, fields)),
      line_items: lines
    )
  end

  def edit_form(socket, selected, record, fields) do
    socket
    |> assign(selected, record)
    |> assign(selected_id: record.id, form_mode: :edit, form: to_form(fields))
  end

  def edit_document_lines(socket, selected, record, fields, options \\ []) do
    {identify, options} = Keyword.pop(options, :identify, &Function.identity/1)

    opts =
      [actor: socket.assigns[:actor], empty_line_fun: &LineItemsEditor.initial_line_item/0] ++
        options

    lines = DocumentLineItems.load_for_edit(record.id, socket.assigns.tenant.id, opts)
    socket |> edit_form(selected, record, fields) |> assign(:line_items, identify.(lines))
  end

  def close_form(socket, selected) do
    socket |> assign(selected, nil) |> assign(form_mode: nil, form: nil, selected_id: nil)
  end

  def selected_for_action(socket, key, client_id, get) do
    case socket.assigns[key] do
      %{id: ^client_id} ->
        get.(client_id, tenant: socket.assigns.tenant.id, actor: socket.assigns[:actor])

      _ ->
        {:error, :action_target_mismatch}
    end
  end

  def submit_or_post(socket, kind, label, submit) do
    action = ApprovalSettings.submit_action(socket.assigns.tenant, "finance.#{kind}")

    status = if action == :submit, do: "submitted for approval", else: "posted"
    submit.(action, "#{label} #{status}")
  end

  def require_party(socket, params, all_params, party, save) do
    if params["#{party}_id"] in [nil, ""] do
      {:noreply,
       socket
       |> assign(:submitting, false)
       |> put_flash(:error, "#{String.capitalize(to_string(party))} is required")}
    else
      save.(params, all_params, socket)
    end
  end

  def init(socket, kind) do
    socket
    |> assign(
      items: [],
      classes: [],
      locations: [],
      dimension_class: nil,
      dimension_location: nil,
      dimensions_per_line: false,
      line_visible_columns: LineItemsColumns.default_visible(kind),
      line_column_picker_open: false
    )
    |> DocumentFormTotals.assign_defaults()
  end

  def validate_lines(socket, params, identify \\ &Function.identity/1) do
    update_lines(socket, identify.(editing_lines(params)))
  end

  def editing_lines(params) do
    target = params["_target"]

    params["lines"]
    |> LineItemsEditor.parse_lines()
    |> LineItemsEditor.auto_calculate_amounts(target)
    |> DocumentFormTotals.normalize_line_taxes(target)
    |> LineItemsEditor.ensure_trailing_empty_line()
  end

  def add_line(socket, identify \\ &Function.identity/1) do
    lines = socket.assigns.line_items ++ [LineItemsEditor.initial_line_item()]
    update_lines(socket, identify.(lines))
  end

  def remove_line(socket, index, identify \\ &Function.identity/1) do
    lines = List.delete_at(socket.assigns.line_items, String.to_integer(index))
    lines = if lines == [], do: [LineItemsEditor.initial_line_item()], else: lines
    update_lines(socket, identify.(lines))
  end

  def undo_remove_line(socket) do
    case socket.assigns[:removed_line] do
      %{index: index, line: line} ->
        lines = List.insert_at(socket.assigns.line_items, index, line)
        update_lines(assign(socket, :removed_line, nil), lines)

      _ ->
        {:noreply, socket}
    end
  end

  def submitted_lines(params) do
    params["lines"]
    |> LineItemsEditor.parse_lines()
    |> LineItemsEditor.auto_calculate_amounts()
    |> LineItemsEditor.strip_empty_lines()
    |> DocumentFormTotals.normalize_line_taxes(nil)
  end

  def finish_save(
        socket,
        result,
        action,
        label,
        list_path,
        format_error \\ &TransactionCalculation.error_message/1
      )

  def finish_save(socket, {:ok, record}, action, label, list_path, _format_error) do
    verb = if socket.assigns.form_mode == :new, do: "created", else: "updated"
    path = if action == "save", do: "#{list_path}/#{record.id}", else: list_path

    {:noreply,
     socket
     |> assign(submitting: false, form_mode: nil, form: nil)
     |> put_flash(:info, "#{label} #{verb}")
     |> push_navigate(to: path)}
  end

  def finish_save(socket, {:error, reason}, _action, label, _list_path, format_error) do
    {:noreply,
     socket
     |> assign(:submitting, false)
     |> put_flash(
       :error,
       "Failed to save #{String.downcase(label)}: #{format_error.(reason)}"
     )}
  end

  defguard is_line_editor_event(event)
           when event in ~w(refresh_editor_options reorder_lines toggle_line_column toggle_line_column_picker close_line_column_picker line_item_selected)

  def handle("refresh_editor_options", _params, socket, kind) do
    socket =
      DocumentFormHelpers.load_editor_options(socket, fn socket ->
        socket = DocumentFormHelpers.load_active_items(socket)

        if kind == :vendor_bill,
          do: socket,
          else: DocumentFormHelpers.refresh_dimension_options(socket)
      end)

    {:noreply, socket}
  end

  def handle("reorder_lines", %{"from" => from, "to" => to}, socket, _kind) do
    lines = LineItemsEditor.reorder(socket.assigns.line_items, from, to)
    update_lines(socket, lines)
  end

  def handle("toggle_line_column", %{"key" => key}, socket, kind) do
    visible =
      LineItemsColumns.toggle_visible(socket.assigns.line_visible_columns, key, kind)

    {:noreply, assign(socket, :line_visible_columns, visible)}
  end

  def handle("toggle_line_column_picker", _params, socket, _kind) do
    {:noreply, assign(socket, :line_column_picker_open, !socket.assigns.line_column_picker_open)}
  end

  def handle("close_line_column_picker", _params, socket, _kind) do
    {:noreply, assign(socket, :line_column_picker_open, false)}
  end

  def handle("line_item_selected", %{"index" => index, "item_id" => item_id}, socket, _kind) do
    select_item(socket, %{id: item_id || "", transaction_id: index})
  end

  def select_item(socket, payload) do
    {:noreply, socket} = DocumentFormHelpers.handle_item_selected(payload, socket)

    {:noreply, DocumentFormTotals.mark_stale(socket)}
  end

  defp update_lines(socket, lines) do
    {:noreply, socket |> assign(:line_items, lines) |> DocumentFormTotals.mark_stale()}
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceFormLive do
  @moduledoc """
  LiveView for creating and editing canonical invoices.

  Implements a fullscreen editor with live preview:
  - Left pane: Form fields for invoice data
  - Right pane: Live preview that updates as you type

  Implements the edit-as-new-version pattern:
  - Create: Creates new Invoice resource + initial CanonicalVersion
  - Edit: Loads latest version's payload, on save creates new version with parent_version_id
  - Invoices without a current version open read-only because updates require a parent.

  Features:
  - Customer dropdown with inline "Add Customer" side pane
  - Bill to address display from selected customer
  - Terms dropdown with automatic due date calculation
  - Product/service dropdown in line items
  - Drag-to-reorder line items
  - Trash icon for line deletion
  - ESC key to close editor
  """
  use BackfillWeb, :live_view

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.Account
  alias BackfillWeb.Canonical.InvoiceFormLive.Data
  alias BackfillWeb.Canonical.InvoiceFormLive.Form
  alias BackfillWeb.Components.DocumentDimensions
  alias BackfillWeb.Components.FullscreenEditor
  alias BackfillWeb.Components.InvoicePreview
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsGrid
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Components.SlideOutPanel
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.TransactionCalculation

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [is_dimension_selection: 1, load_dimensions: 1]

  import BackfillWeb.CoreComponents, only: [styled_select: 1]

  @impl true
  def mount(params, _session, socket) do
    tenant = socket.assigns.selected_tenant
    command_key = Ecto.UUID.generate()

    {:ok,
     socket
     |> assign(:tenant, tenant)
     |> assign(:current_page, :invoices)
     |> assign(:invoice, nil)
     |> assign(:latest_version, nil)
     |> assign(:invoice_command_key, command_key)
     |> assign(
       :invoice_command_token,
       DocumentFormHelpers.sign_form_command(
         socket.assigns,
         tenant.id,
         params["id"],
         command_key,
         :invoice_form_command
       )
     )
     |> assign(:return_to, nil)
     |> assign(:form_data, Form.initial_form_data(tenant.functional_currency))
     |> assign(:line_items, [Form.initial_line_item(0)])
     |> assign(:errors, %{})
     |> assign(:items, [])
     |> assign(:selected_customer, nil)
     |> assign(:show_item_panel, false)
     |> assign(:item_panel_prefill_name, nil)
     |> assign(:pending_item_line_index, nil)
     |> assign(:removed_line, nil)
     |> assign(:show_account_panel, false)
     |> assign(:account_panel_field, nil)
     |> assign(:account_form, %{
       "name" => "",
       "code" => "",
       "sub_type" => "",
       "parent_account_id" => ""
     })
     |> assign(:account_submitting, false)
     |> assign(:account_error, nil)
     |> assign(:account_sub_type_options, [])
     |> assign(:account_parent_options, [])
     |> assign(:existing_attachment, nil)
     |> assign(:selected_id, nil)
     |> assign(:form_dirty, false)
     |> TransactionCalculation.assign_defaults()
     |> allow_upload(:attachment,
       accept: ~w(.jpg .jpeg .png .gif .webp .pdf .doc .docx .xls .xlsx),
       max_entries: 1,
       max_file_size: 10_000_000
     )
     # Dimension defaults for disconnected render
     |> assign(:classes, [])
     |> assign(:locations, [])
     |> assign(:dimension_class, nil)
     |> assign(:dimension_location, nil)
     |> assign(:dimensions_per_line, false)
     |> assign(:visible_columns, LineItemsColumns.default_visible(:invoice))
     |> assign(:picker_open, false)
     |> then(fn socket ->
       if connected?(socket) do
         socket
         |> Data.load_items()
         |> load_dimensions()
       else
         socket
       end
     end), layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :return_to, safe_return_to(params["return_to"]))

    socket =
      case socket.assigns.live_action do
        :new ->
          cond do
            params["duplicate_from"] ->
              socket
              |> assign(:page_title, "Duplicate Invoice")
              |> Data.load_invoice_for_duplicate(params["duplicate_from"])

            params["from_quote"] ->
              socket
              |> assign(:page_title, "New Invoice from Quote")
              |> Data.load_invoice_from_quote(params["from_quote"])

            params["draft"] ->
              socket
              |> assign(:page_title, "Draft Invoice")
              |> Data.load_invoice_draft(params["draft"])

            true ->
              socket
              |> assign(:page_title, "New Invoice")
              |> assign(:invoice, nil)
              |> assign(:latest_version, nil)
              |> assign(
                :form_data,
                Form.initial_form_data(socket.assigns.tenant.functional_currency)
              )
              |> assign(:line_items, [Form.initial_line_item(0)])
              |> Data.update_selected_customer(params["customer_id"])
              |> assign(:selected_id, nil)
              |> TransactionCalculation.reset()
          end

        :edit ->
          invoice_id = params["id"]

          socket
          |> assign(:selected_id, invoice_id)
          |> Data.load_invoice_for_edit(invoice_id)
      end

    read_only? = socket.assigns.live_action == :edit and is_nil(socket.assigns.latest_version)
    {:noreply, assign(socket, :read_only?, read_only?)}
  end

  attr(:invoice, :any, default: nil)
  attr(:save_blocked?, :boolean, default: false)

  def action_buttons(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="close"
      class="hidden sm:inline-flex px-4 py-2 text-sm font-medium text-base-content hover:bg-base-200 rounded-full transition"
    >
      Cancel
    </button>
    <div class="flex items-center gap-3">
      <p
        :if={@save_blocked?}
        id="invoice-save-blocked-reason"
        class="hidden text-sm text-error sm:block"
      >
        Resolve calculation conflicts before saving.
      </p>
      <button
        id="invoice-save-button"
        type="submit"
        form="invoice-form"
        disabled={@save_blocked?}
        aria-disabled={@save_blocked?}
        title={if(@save_blocked?, do: "Resolve calculation conflicts before saving.", else: nil)}
        class={[
          "inline-flex items-center gap-2 px-3 py-1.5 sm:px-4 sm:py-2 text-sm font-medium rounded-full transition",
          @save_blocked? && "cursor-not-allowed bg-base-300 text-base-content/60",
          !@save_blocked? && "bg-primary text-primary-content hover:bg-primary/90"
        ]}
      >
        <span class="hero-check size-4" />
        <span class="hidden sm:inline">
          {if(@invoice, do: "Save Changes", else: "Create Invoice")}
        </span>
        <span class="sm:hidden">{if(@invoice, do: "Save", else: "Create")}</span>
      </button>
    </div>
    """
  end

  # ============================================================================
  # Event Handlers — dispatch to Form module
  # ============================================================================

  @impl true
  def handle_event("close", _params, socket) do
    if socket.assigns.form_dirty do
      {:noreply, push_event(socket, "confirm_leave", %{})}
    else
      navigate_away(socket)
    end
  end

  @impl true
  def handle_event("force_close", _params, socket) do
    navigate_away(socket)
  end

  # The invoice writer requires a current version to update. Keep stale edit
  # links readable without accepting changes or creating a replacement version.
  @impl true
  def handle_event(_event, _params, %{assigns: %{read_only?: true}} = socket),
    do: {:noreply, socket}

  @impl true
  def handle_event("validate", params, socket),
    do: Form.handle_validate(params, socket)

  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :invoice_form_command,
        &Form.handle_validate/2
      )

  @impl true
  def handle_event("update_due_date", params, socket),
    do: Form.handle_update_due_date(params, socket)

  @impl true
  def handle_event("add_line", params, socket),
    do: Form.handle_add_line(params, socket)

  @impl true
  def handle_event("remove_line", params, socket),
    do: Form.handle_remove_line(params, socket)

  @impl true
  def handle_event("undo_remove_line", _params, socket),
    do: Form.handle_undo_remove_line(socket)

  @impl true
  def handle_event("reorder_lines", params, socket),
    do: Form.handle_reorder_lines(params, socket)

  @impl true
  def handle_event("toggle_column", %{"key" => key}, socket) do
    new_visible = LineItemsColumns.toggle_visible(socket.assigns.visible_columns, key, :invoice)

    {:noreply, assign(socket, :visible_columns, new_visible)}
  end

  @impl true
  def handle_event("toggle_column_picker", _params, socket),
    do: {:noreply, assign(socket, :picker_open, not socket.assigns.picker_open)}

  @impl true
  def handle_event("close_column_picker", _params, socket),
    do: {:noreply, assign(socket, :picker_open, false)}

  @impl true
  def handle_event("line_item_selected", params, socket) do
    index_str = params["index"] || params["value"]

    item_id =
      params["item_id"] ||
        case {params["lines"], index_str} do
          {%{} = lines, idx} when is_binary(idx) -> get_in(lines, [idx, "item_id"])
          _ -> nil
        end

    socket =
      if Map.has_key?(params, "lines") or Map.has_key?(params, "_target") do
        Form.handle_validate(params, socket) |> elem(1)
      else
        socket
      end

    if is_binary(index_str) do
      payload = %{id: item_id || "", transaction_id: index_str}

      {:noreply, socket} =
        DocumentFormHelpers.handle_item_selected(payload, socket,
          overwrite_description: false,
          account_field: :revenue_account_id
        )

      {:noreply,
       socket
       |> assign(:line_items, Form.ensure_server_line_ids(socket.assigns.line_items))
       |> TransactionCalculation.mark_stale()
       |> maybe_mark_dirty()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :attachment, ref)}

  @impl true
  def handle_event("remove_existing_attachment", _params, socket),
    do: {:noreply, assign(socket, :existing_attachment, nil)}

  @impl true
  def handle_event("show_item_panel", params, socket),
    do: Form.handle_show_item_panel(params, socket)

  @impl true
  def handle_event("close_item_panel", params, socket),
    do: Form.handle_close_item_panel(params, socket)

  @impl true
  def handle_event("close_account_panel", _params, socket) do
    {:noreply, assign(socket, show_account_panel: false, account_error: nil)}
  end

  @impl true
  def handle_event("update_account_form", %{"field" => field, "value" => value}, socket) do
    account_form = Map.put(socket.assigns.account_form, field, value)
    {:noreply, assign(socket, :account_form, account_form)}
  end

  @impl true
  def handle_event("update_account_sub_type", %{"account_sub_type" => value}, socket) do
    account_form = Map.put(socket.assigns.account_form, "sub_type", value)
    {:noreply, assign(socket, :account_form, account_form)}
  end

  @impl true
  def handle_event("save_account", _params, socket) do
    socket = assign(socket, :account_submitting, true)
    account_form = socket.assigns.account_form
    tenant = socket.assigns.tenant
    field = socket.assigns.account_panel_field

    if account_form["name"] == "" do
      {:noreply,
       socket
       |> assign(:account_submitting, false)
       |> assign(:account_error, "Account name is required")}
    else
      account_type = account_type_for_field(field)
      sub_type = if account_form["sub_type"] != "", do: account_form["sub_type"], else: nil
      code = if account_form["code"] != "", do: account_form["code"], else: nil

      parent_id =
        if account_form["parent_account_id"] != "",
          do: account_form["parent_account_id"],
          else: nil

      # Build hierarchical name if parent is selected
      name =
        if parent_id do
          case Ledger.get_canonical_account(parent_id, tenant: tenant.id) do
            {:ok, parent} -> "#{parent.name}:#{account_form["name"]}"
            _ -> account_form["name"]
          end
        else
          account_form["name"]
        end

      attrs = %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "manual_#{System.unique_integer([:positive])}",
        name: name,
        code: code,
        type: account_type,
        sub_type: sub_type,
        parent_account_id: parent_id,
        active: true
      }

      case Ledger.create_canonical_account(attrs,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ) do
        {:ok, account} ->
          # Send the new account to the ItemFormPanel
          send_update(BackfillWeb.Components.ItemFormPanel,
            id: "invoice-item-form",
            account_selected: %{id: account.id, transaction_id: field}
          )

          # Reload accounts in ItemFormPanel
          send_update(BackfillWeb.Components.ItemFormPanel,
            id: "invoice-item-form",
            tenant: tenant,
            actor: socket.assigns[:actor],
            accounts_loaded: false
          )

          {:noreply,
           socket
           |> assign(:account_submitting, false)
           |> assign(:show_account_panel, false)
           |> assign(:account_error, nil)
           |> put_flash(:success, "Account created")}

        {:error, error} ->
          {:noreply,
           socket
           |> assign(:account_submitting, false)
           |> assign(:account_error, "Failed to create account: #{format_account_error(error)}")}
      end
    end
  end

  @impl true
  def handle_event("save", params, socket),
    do: Form.handle_save(params, socket)

  @impl true
  def handle_event("recalculate", params, socket),
    do: Form.handle_recalculate(params, socket)

  @impl true
  def handle_event("select_customer", %{"invoice" => %{"customer_id" => customer_id}}, socket),
    do:
      {:noreply,
       socket
       |> Data.update_selected_customer(customer_id)
       |> TransactionCalculation.mark_stale()}

  # ============================================================================
  # Handle Info — dispatch to Data/Form modules
  # ============================================================================

  @impl true
  def handle_info({"customer_selected", %{id: customer_id}}, socket) do
    socket =
      socket
      |> Data.update_selected_customer(customer_id)
      |> TransactionCalculation.mark_stale()
      |> maybe_mark_dirty()

    {:noreply, socket}
  end

  @impl true
  def handle_info({"open_party_creator", payload}, socket) do
    DocumentFormHelpers.open_party_creator(payload, socket)
  end

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({:party_created, %{party: customer, party_type: :customer}}, socket) do
    socket =
      socket
      |> Data.update_selected_customer(customer.id)
      |> TransactionCalculation.mark_stale()
      |> maybe_mark_dirty()

    {:noreply, socket}
  end

  @impl true
  def handle_info({"show_add_item_panel", %{transaction_id: line_index}}, socket) do
    index = if is_binary(line_index), do: String.to_integer(line_index), else: line_index

    {:noreply,
     socket
     |> assign(:show_item_panel, true)
     |> assign(:item_panel_prefill_name, nil)
     |> assign(:pending_item_line_index, index)}
  end

  def handle_info({"show_add_item_panel", _}, socket) do
    {:noreply,
     socket
     |> assign(:show_item_panel, true)
     |> assign(:item_panel_prefill_name, nil)}
  end

  @impl true
  def handle_info({"item_selected", payload}, socket) do
    {:noreply, socket} =
      DocumentFormHelpers.handle_item_selected(payload, socket, overwrite_description: false)

    {:noreply,
     socket
     |> TransactionCalculation.mark_stale()
     |> maybe_mark_dirty()}
  end

  @impl true
  def handle_info({"show_account_panel", %{transaction_id: field}}, socket) do
    account_type = account_type_for_field(field)

    # Build sub-type options for the relevant account type
    sub_type_options =
      Account.valid_sub_types_for_type(account_type)
      |> Enum.map(fn st -> {format_sub_type(st), st} end)

    sub_type_options = [{"Select sub-type...", ""} | sub_type_options]

    # Build parent account options filtered to same type
    parent_options = load_parent_account_options(socket, account_type)

    {:noreply,
     socket
     |> assign(:show_account_panel, true)
     |> assign(:account_panel_field, field)
     |> assign(:account_form, %{
       "name" => "",
       "code" => "",
       "sub_type" => "",
       "parent_account_id" => ""
     })
     |> assign(:account_error, nil)
     |> assign(:account_sub_type_options, sub_type_options)
     |> assign(:account_parent_options, parent_options)}
  end

  def handle_info({"show_account_panel", _}, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_info({"account_parent_selected", %{id: id}}, socket) do
    account_form = Map.put(socket.assigns.account_form, "parent_account_id", id)
    {:noreply, assign(socket, :account_form, account_form)}
  end

  @impl true
  def handle_info({"account_selected", %{transaction_id: field} = payload}, socket)
      when field in ~w[revenue_account_id expense_account_id asset_account_id cogs_account_id] do
    if socket.assigns.show_item_panel do
      send_update(BackfillWeb.Components.ItemFormPanel,
        id: "invoice-item-form",
        account_selected: payload
      )
    end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:item_created, item}, socket),
    do: {:noreply, Form.handle_item_created(item, socket)}

  def handle_info({event, payload}, socket) when is_dimension_selection(event),
    do: DocumentFormHelpers.select_dimension(event, payload, socket)

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp maybe_mark_dirty(socket) do
    if socket.assigns[:invoice] && !socket.assigns[:form_dirty] do
      socket
      |> assign(:form_dirty, true)
      |> push_event("set_dirty", %{dirty: true})
    else
      socket
    end
  end

  defp navigate_away(socket) do
    path =
      cond do
        is_binary(socket.assigns[:return_to]) ->
          socket.assigns.return_to

        socket.assigns.invoice ->
          ~p"/invoices/#{socket.assigns.invoice.id}"

        true ->
          ~p"/invoices"
      end

    {:noreply, push_navigate(socket, to: path)}
  end

  defp safe_return_to(path) when is_binary(path) and byte_size(path) > 0 do
    uri = URI.parse(path)

    if is_nil(uri.scheme) and is_nil(uri.host) and is_binary(uri.path) and
         String.starts_with?(uri.path, "/") and not String.starts_with?(path, "//") do
      path
    end
  end

  defp safe_return_to(_), do: nil

  # Recheck submitted rows as they are corrected, removed, or reordered.
  defp line_errors(%{line_inputs: _}, lines), do: Form.line_input_errors(lines)
  defp line_errors(_errors, _lines), do: %{}

  defp error_messages(errors, lines) do
    fields = Map.values(Map.delete(errors, :line_inputs))

    inputs =
      errors
      |> line_errors(lines)
      |> Enum.sort()
      |> Enum.flat_map(fn {_, row} -> Map.values(row) end)

    if fields != [] or inputs != [], do: fields ++ inputs
  end

  defp error_message(assigns) do
    field_atom = String.to_existing_atom(assigns.field)
    assigns = assign(assigns, :error, assigns.errors[field_atom])

    ~H"""
    <%= if @error do %>
      <p class="mt-1 text-xs text-error">{@error}</p>
    <% end %>
    """
  end

  defp upload_error_to_string(:too_large), do: "File is too large (max 10MB)"
  defp upload_error_to_string(:too_many_files), do: "Only one file allowed"
  defp upload_error_to_string(:not_accepted), do: "Invalid file type"
  defp upload_error_to_string(err), do: "Upload error: #{inspect(err)}"

  # ============================================================================
  # Account Panel Helpers
  # ============================================================================

  defp account_type_for_field(field) when field in ~w[revenue_account_id], do: "revenue"

  defp account_type_for_field(field) when field in ~w[expense_account_id cogs_account_id],
    do: "expense"

  defp account_type_for_field(field) when field in ~w[asset_account_id], do: "asset"
  defp account_type_for_field(_), do: "expense"

  defp account_type_label(field) when field in ~w[revenue_account_id], do: "income"
  defp account_type_label(field) when field in ~w[expense_account_id], do: "expense"
  defp account_type_label(field) when field in ~w[cogs_account_id], do: "cost of goods sold"
  defp account_type_label(field) when field in ~w[asset_account_id], do: "asset"
  defp account_type_label(_), do: "account"

  defp format_sub_type(sub_type) when is_binary(sub_type) do
    sub_type
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp format_sub_type(_), do: ""

  defp load_parent_account_options(socket, account_type) do
    tenant = socket.assigns.tenant

    case Ledger.list_canonical_accounts(tenant: tenant.id) do
      {:ok, accounts} ->
        AccountOptions.flat_account_options(accounts, filter_types: [account_type])

      _ ->
        []
    end
  end

  defp format_account_error(%Ash.Error.Invalid{} = error) do
    Enum.map_join(error.errors, ", ", fn e -> e.message end)
  end

  defp format_account_error(error), do: inspect(error)
end

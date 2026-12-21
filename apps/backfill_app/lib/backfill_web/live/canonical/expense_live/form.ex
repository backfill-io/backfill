# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ExpenseLive.Form do
  @moduledoc """
  Form event handlers, CRUD operations, vendor selection, receipt upload,
  and parsing helpers for ExpenseLive.

  Public functions accept `(params, socket)` and return `{:noreply, socket}`.
  """
  import Phoenix.LiveView,
    only: [
      put_flash: 3,
      push_navigate: 2,
      consume_uploaded_entries: 3,
      cancel_upload: 3,
      redirect: 2
    ]

  import Phoenix.Component, only: [assign: 3, to_form: 1]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Domains.Document
  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.ExpenseWorkflow
  alias Backfill.Resources.CanonicalUtils
  alias Backfill.Uploads
  alias BackfillWeb.Canonical.ExpenseLive.Data
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.ListPage.Parsing
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals
  alias BackfillWeb.Live.Canonical.DocumentLineItems
  alias BackfillWeb.Live.Canonical.Form1099Field

  import BackfillWeb.Helpers.ListPage.Parsing, only: [presence: 1]

  # ============================================================================
  # Form Event Handlers
  # ============================================================================

  def handle_validate(%{"expense" => params} = all_params, socket) do
    form = to_form(params)

    line_items =
      parse_line_items(all_params["lines"])
      |> DocumentFormTotals.normalize_line_taxes(all_params["_target"])
      |> LineItemsEditor.ensure_trailing_empty_expense_line()

    {:noreply,
     socket
     |> assign(:form, form)
     |> assign(:line_items, line_items)
     |> DocumentFormTotals.mark_stale()}
  end

  def handle_save(%{"expense" => params} = all_params, socket) do
    params = Map.put(params, "__provenance_command_key__", socket.assigns.expense_command_key)
    socket = assign(socket, :submitting, true)
    payment_account_id = socket.assigns.payment_account_id

    line_items =
      all_params["lines"]
      |> parse_line_items()
      |> LineItemsEditor.strip_empty_expense_lines()
      |> DocumentFormTotals.normalize_line_taxes(nil)

    selected_vendor_id = socket.assigns.selected_vendor_id

    vendor = selected_vendor(socket)
    vendor_name = vendor && vendor.name

    account_options = socket.assigns.expense_account_options

    dimensions = DocumentFormHelpers.header_dimensions(socket.assigns)

    result =
      case socket.assigns.form_mode do
        :new ->
          create_expense(
            socket.assigns.tenant,
            socket.assigns[:actor],
            params,
            line_items,
            payment_account_id,
            selected_vendor_id,
            vendor_name,
            account_options,
            dimensions
          )

        :edit ->
          update_expense_form(
            socket.assigns.tenant,
            socket.assigns[:actor],
            socket.assigns.selected_expense,
            params,
            line_items,
            payment_account_id,
            selected_vendor_id,
            vendor_name,
            account_options,
            socket.assigns.expense_transaction_type
          )
      end

    case result do
      {:ok, expense} ->
        selected_id =
          case all_params["save_action"] do
            "save" -> expense.id
            _ -> nil
          end

        socket =
          socket
          |> assign(:submitting, false)
          |> assign(:form_mode, nil)
          |> assign(:form, nil)
          |> assign(:expense_command_key, nil)
          |> assign(:selected_id, selected_id)
          |> assign(:selected_expense, nil)
          |> Data.load_expenses()
          |> put_flash(
            :info,
            if(socket.assigns.form_mode == :new, do: "Expense created", else: "Expense updated")
          )

        {:ok, socket}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Failed to save expense: #{inspect(reason)}")}
    end
  end

  # ============================================================================
  # Status Transition Handlers
  # ============================================================================

  def handle_submit_expense(_params, socket) do
    expense = socket.assigns.selected_expense
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    if Backfill.ApprovalSettings.requires_approval?(tenant, "finance.expense") do
      case ExpenseWorkflow.perform_action(tenant, expense, :submit, %{},
             actor: actor,
             actor_provenance: action_provenance(socket, :submit)
           ) do
        {:ok, updated} ->
          {:noreply,
           socket
           |> Data.load_expense_detail(updated.id)
           |> assign(:expense_action_command_key, Ecto.UUID.generate())
           |> put_flash(:success, "Expense submitted for approval")
           |> Data.load_expenses()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Failed to submit expense")}
      end
    else
      # Approval disabled — submit and auto-approve in one step
      case ExpenseWorkflow.post(tenant, expense,
             actor: actor,
             actor_provenance: action_provenance(socket, :post)
           ) do
        {:ok, approved} ->
          {:noreply,
           socket
           |> Data.load_expense_detail(approved.id)
           |> assign(:expense_action_command_key, Ecto.UUID.generate())
           |> put_flash(:success, "Expense posted")
           |> Data.load_expenses()}

        {:error, %Ash.Error.Invalid{} = error} ->
          msg = Exception.message(error)
          {:noreply, put_flash(socket, :error, msg)}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Failed to post expense")}
      end
    end
  end

  def handle_approve_expense(_params, socket) do
    expense = socket.assigns.selected_expense
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case ExpenseWorkflow.perform_action(tenant, expense, :approve, %{},
           actor: actor,
           actor_provenance: action_provenance(socket, :approve)
         ) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> Data.load_expense_detail(updated.id)
         |> assign(:expense_action_command_key, Ecto.UUID.generate())
         |> put_flash(:success, "Expense approved")
         |> Data.load_expenses()}

      {:error, %Ash.Error.Invalid{} = error} ->
        msg = Exception.message(error)
        {:noreply, put_flash(socket, :error, msg)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to approve expense")}
    end
  end

  def handle_reject_expense(_params, socket) do
    expense = socket.assigns.selected_expense
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case ExpenseWorkflow.perform_action(tenant, expense, :reject, %{},
           actor: actor,
           actor_provenance: action_provenance(socket, :reject)
         ) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> Data.load_expense_detail(updated.id)
         |> assign(:expense_action_command_key, Ecto.UUID.generate())
         |> put_flash(:success, "Expense rejected")
         |> Data.load_expenses()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to reject expense")}
    end
  end

  def handle_void_expense(_params, socket) do
    expense = socket.assigns.selected_expense
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case ExpenseWorkflow.perform_action(tenant, expense, :void, %{},
           actor: actor,
           actor_provenance: action_provenance(socket, :void)
         ) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> Data.load_expense_detail(updated.id)
         |> assign(:expense_action_command_key, Ecto.UUID.generate())
         |> put_flash(:success, "Expense voided")
         |> Data.load_expenses()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to void expense: #{inspect(reason)}")}
    end
  end

  # Receipt Handlers

  # The path is supplied by LiveView's consume_uploaded_entries/3 callback.
  # sobelow_skip ["Traversal.FileModule"]
  def handle_upload_receipt(_params, socket) do
    expense = socket.assigns.selected_expense

    if is_nil(expense) do
      {:noreply, put_flash(socket, :error, "Please select an expense first")}
    else
      tenant = socket.assigns.tenant

      uploaded_files =
        consume_uploaded_entries(socket, :receipt, fn %{path: path}, entry ->
          data = File.read!(path)

          case Backfill.Storage.put_attachment(tenant.id, expense.id, entry.client_name, data) do
            {:ok, %{key: key}} ->
              attrs = %{
                receipt_url: nil,
                receipt_filename: entry.client_name,
                receipt_content_type: entry.client_type,
                receipt_storage_path: key
              }

              # Legacy upload dispatch remains intentionally local to consume_uploaded_entries/3.
              # credo:disable-for-next-line Credo.Check.Refactor.Nesting
              case Finance.attach_expense_receipt(expense, attrs,
                     tenant: tenant.id,
                     actor: socket.assigns[:actor]
                   ) do
                {:ok, _} ->
                  track_receipt_upload(socket, entry, key, data, expense.id)
                  {:ok, key}

                {:error, reason} ->
                  {:error, reason}
              end

            {:error, reason} ->
              {:error, reason}
          end
        end)

      case uploaded_files do
        [_key] ->
          socket =
            socket
            |> Data.load_expense_detail(expense.id)
            |> put_flash(:success, "Receipt uploaded successfully")

          {:noreply, socket}

        [] ->
          {:noreply, put_flash(socket, :error, "No file selected")}
      end
    end
  end

  defp track_receipt_upload(socket, entry, storage_key, data, expense_id) do
    attrs = %{
      filename: entry.client_name,
      content_type: entry.client_type,
      meta: %{
        "upload_type" => "expense_receipt",
        "linked_type" => "expense",
        "linked_id" => expense_id
      }
    }

    Uploads.track_attachment(
      socket.assigns.tenant,
      socket.assigns[:actor],
      attrs,
      storage_key,
      byte_size(data)
    )
  end

  def handle_download_receipt(_params, socket) do
    expense = socket.assigns.selected_expense

    cond do
      is_nil(expense) ->
        {:noreply, put_flash(socket, :error, "Please select an expense first")}

      expense.receipt_storage_path ->
        case BackfillWeb.StorageDownloadController.attachment_download_url(
               expense.receipt_storage_path,
               socket.assigns.tenant.id,
               expense.receipt_filename,
               expense.receipt_content_type
             ) do
          url when is_binary(url) ->
            {:noreply, redirect(socket, to: url)}

          nil ->
            {:noreply,
             put_flash(
               socket,
               :error,
               "This receipt cannot be downloaded because its storage path is invalid"
             )}
        end

      true ->
        {:noreply, put_flash(socket, :error, "No receipt found")}
    end
  end

  def handle_validate_receipt_upload(_params, socket) do
    {:noreply, socket}
  end

  def handle_cancel_receipt_upload(%{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :receipt, ref)}
  end

  # ============================================================================
  # Line Item Handlers
  # ============================================================================

  def handle_add_line(_params, socket) do
    line_items = socket.assigns.line_items
    new_line = LineItemsEditor.initial_expense_line_item()

    {:noreply,
     socket |> assign(:line_items, line_items ++ [new_line]) |> DocumentFormTotals.mark_stale()}
  end

  def handle_remove_line(%{"index" => index}, socket) do
    index = String.to_integer(index)
    {removed, line_items} = List.pop_at(socket.assigns.line_items, index)

    line_items =
      if line_items == [], do: [LineItemsEditor.initial_expense_line_item()], else: line_items

    # Offer undo instead of a confirm dialog; blank rows aren't worth a banner.
    removed_line =
      if removed && not LineItemsEditor.line_blank?(removed),
        do: %{index: index, line: removed}

    {:noreply,
     socket
     |> assign(:line_items, line_items)
     |> assign(:removed_line, removed_line)
     |> DocumentFormTotals.mark_stale()}
  end

  defdelegate handle_undo_remove_line(socket), to: DocumentEditor, as: :undo_remove_line

  def handle_reorder_lines(params, socket),
    do: DocumentEditor.handle("reorder_lines", params, socket, :expense)

  # ============================================================================
  # Form Data Helpers
  # ============================================================================

  def default_expense_form_data(currency) do
    %{
      "expense_date" => Date.to_iso8601(Date.utc_today()),
      "currency" => currency,
      "tax_amount" => "",
      "category" => "",
      "form_1099_type" => "",
      "description" => "",
      "payment_method" => ""
    }
  end

  def build_calculation_draft(socket) do
    params = (socket.assigns[:form] && socket.assigns.form.params) || %{}
    vendor = selected_vendor(socket)

    DocumentFormTotals.vendor_draft(
      socket.assigns.line_items,
      vendor,
      socket.assigns[:selected_vendor_id],
      params["currency"] || socket.assigns[:currency],
      params["expense_date"]
    )
  end

  defp selected_vendor(socket) do
    if id = socket.assigns[:selected_vendor_id] do
      DocumentFormHelpers.load_vendor(id, socket.assigns.tenant.id, socket.assigns.actor)
    end
  end

  def prefill_duplicate(socket, expense, lines) do
    account_id =
      AccountOptions.available_id(
        socket.assigns.payment_account_options,
        expense.payment_account_id
      )

    socket
    |> DocumentEditor.prefill(expense_fields(expense), lines)
    |> assign(:selected_vendor_id, expense.vendor_id)
    |> assign(:payment_account_id, account_id)
  end

  defp expense_fields(expense) do
    %{
      "currency" => expense.currency,
      "tax_amount" => expense.tax_amount && Decimal.to_string(expense.tax_amount),
      "category" => expense.category,
      "form_1099_type" => Form1099Field.value(expense),
      "description" => expense.description
    }
  end

  def load_expense_for_edit(socket, expense_id) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case Finance.get_expense(expense_id, tenant: tenant.id, actor: actor) do
      {:ok, expense} ->
        form_data =
          Map.merge(expense_fields(expense), %{
            "expense_date" =>
              if(expense.expense_date || expense.document_date,
                do: Date.to_iso8601(expense.expense_date || expense.document_date),
                else: ""
              ),
            "payment_method" => expense.payment_method
          })

        detail =
          Document.load_document_detail!(expense.id, %{include_related?: false},
            tenant: tenant.id,
            actor: actor
          )

        socket
        |> DocumentEditor.edit_form(:selected_expense, expense, form_data)
        |> assign(:selected_vendor_id, expense.vendor_id)
        |> assign(:payment_account_id, expense.payment_account_id)
        |> assign(:expense_transaction_type, transaction_type(detail.payload))
        |> assign(:line_items, line_items_for_edit(expense, detail.lines))

      {:error, _} ->
        socket
        |> put_flash(:error, "Expense not found")
        |> push_navigate(to: ~p"/expenses")
    end
  end

  def upload_error_to_string(:too_large), do: "File is too large (max 10MB)"
  def upload_error_to_string(:too_many_files), do: "Only one file allowed"
  def upload_error_to_string(:not_accepted), do: "Invalid file type"
  def upload_error_to_string(err), do: "Upload error: #{inspect(err)}"

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Transaction direction belongs to the saved version, outside the editable fields.
  # Older credits use the same journal direction as a refund.
  defp transaction_type(%{"transaction_type" => "credit_card_credit"}), do: "refund"
  defp transaction_type(payload), do: payload["transaction_type"]

  # Existing line normalization handles persisted and legacy fallback shapes in one boundary.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp line_items_for_edit(expense, lines) do
    case lines do
      [_ | _] = doc_lines ->
        Enum.map(doc_lines, fn dl ->
          dims = dl.dimensions || %{}

          %{
            "id" => dl.id,
            "line_number" => dl.line_number,
            "amount" => dl.amount && Decimal.to_string(dl.amount),
            "description" => dl.description || "",
            "expense_account_id" => dims["expense_account_id"],
            "expense_account_code" => dims["expense_account_code"],
            "tax_code" => dims["tax_code"],
            "tax_amount" => to_string(dims["tax_amount"] || ""),
            "taxable_amount" => to_string(dims["taxable_amount"] || ""),
            "tax_rate" => to_string(dims["tax_rate"] || ""),
            "tax_status" => dims["tax_status"],
            "tax_exempt_reason" => dims["tax_exempt_reason"],
            "amount_includes_tax" => dims["amount_includes_tax"],
            "tax_details" => dims["tax_details"] || [],
            "dimensions" => Map.take(dims, ["class", "location"])
          }
        end)

      _ ->
        [DocumentLineItems.header_line(expense)]
    end
  end

  # credo:disable-for-next-line /CyclomaticComplexity|FunctionArity/
  defp create_expense(
         tenant,
         actor,
         params,
         line_items,
         payment_account_id,
         vendor_id,
         vendor_name,
         account_options,
         dimensions
       ) do
    tax_amount = CanonicalUtils.to_decimal(params["tax_amount"])
    expense_date = Parsing.parse_date(params["expense_date"])

    lines = build_expense_lines(line_items)
    amount = calculate_lines_total(line_items)

    first_line_account_id = get_in(lines, [Access.at(0), "expense_account_id"])

    first_line_account_code =
      Data.find_account_name(account_options, first_line_account_id)

    payload = %{
      # Source identity is derived from the trusted command key in ExpenseWorkflow.
      "source_system" => "manual",
      "document_date" => if(expense_date, do: Date.to_iso8601(expense_date)),
      "effective_date" => if(expense_date, do: Date.to_iso8601(expense_date)),
      "expense_date" => if(expense_date, do: Date.to_iso8601(expense_date)),
      "amount" => if(amount, do: Decimal.to_string(amount)),
      "currency" => params["currency"],
      "tax_amount" => if(tax_amount, do: Decimal.to_string(tax_amount)),
      "category" => presence(params["category"]),
      "vendor_id" => vendor_id,
      "vendor_name" => vendor_name,
      "description" => presence(params["description"]),
      "payment_method" => presence(params["payment_method"]),
      "expense_account_id" => first_line_account_id,
      "expense_account_code" => first_line_account_code,
      "payment_account_id" => presence(payment_account_id),
      "line_items" => lines,
      "dimensions" => dimensions,
      "status" => "draft"
    }

    payload = Map.merge(payload, Form1099Field.attributes(params))

    case process_expense(tenant, payload, actor, params, :create) do
      {:ok, %{document_id: id}} ->
        expense = Finance.get_expense!(id, tenant: tenant.id, actor: actor)
        {:ok, expense}

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, errors}

      {:error, {:processing_failed, %{reason: reason}}} ->
        {:error, reason}

      error ->
        error
    end
  end

  # credo:disable-for-next-line /CyclomaticComplexity|FunctionArity/
  defp update_expense_form(
         tenant,
         actor,
         expense,
         params,
         line_items,
         payment_account_id,
         vendor_id,
         vendor_name,
         account_options,
         transaction_type
       ) do
    tax_amount = CanonicalUtils.to_decimal(params["tax_amount"])
    expense_date = Parsing.parse_date(params["expense_date"])

    lines = build_expense_lines(line_items)
    amount = calculate_lines_total(line_items)

    first_line_account_id = get_in(lines, [Access.at(0), "expense_account_id"])

    first_line_account_code =
      Data.find_account_name(account_options, first_line_account_id)

    payload = %{
      "expense_id" => expense.source_id || to_string(expense.id),
      "source_system" => expense.source_system || "manual",
      "connection_id" => expense.connection_id,
      "transaction_type" => transaction_type,
      "document_date" => if(expense_date, do: Date.to_iso8601(expense_date)),
      "effective_date" => if(expense_date, do: Date.to_iso8601(expense_date)),
      "expense_date" => if(expense_date, do: Date.to_iso8601(expense_date)),
      "amount" => if(amount, do: Decimal.to_string(amount)),
      "currency" => params["currency"],
      "tax_amount" => if(tax_amount, do: Decimal.to_string(tax_amount)),
      "category" => presence(params["category"]),
      "vendor_id" => vendor_id,
      "vendor_name" => vendor_name,
      "description" => presence(params["description"]),
      "payment_method" => presence(params["payment_method"]),
      "expense_account_id" => first_line_account_id,
      "expense_account_code" => first_line_account_code,
      "payment_account_id" => presence(payment_account_id),
      "line_items" => lines,
      "metadata" => expense.metadata,
      "status" => to_string(expense.approval_status || :draft)
    }

    payload =
      payload
      |> preserve_payment_method(expense)
      |> Map.merge(Form1099Field.attributes(params, expense))

    case process_expense(tenant, payload, actor, params, :update, expense.id) do
      {:ok, %{document_id: id}} ->
        expense = Finance.get_expense!(id, tenant: tenant.id, actor: actor)
        {:ok, expense}

      error ->
        error
    end
  end

  defp preserve_payment_method(
         %{"payment_method" => method} = payload,
         %{payment_method: method} = expense
       ) do
    payload
    |> Map.put("payment_method_type", expense.payment_method_type)
    |> Map.put("payment_method_details", expense.payment_method_details)
  end

  defp preserve_payment_method(payload, _expense), do: payload

  defp build_expense_lines(line_items) do
    line_items
    |> Enum.with_index(1)
    |> Enum.map(fn {line, line_number} ->
      %{
        "id" => line["id"] || Ash.UUID.generate(),
        "line_number" => line_number,
        "amount" => line["amount"],
        "description" => line["description"],
        "expense_account_id" => line["expense_account_id"],
        "expense_account_code" => line["expense_account_code"],
        "tax_code" => line["tax_code"],
        "tax_amount" => line["tax_amount"],
        "taxable_amount" => line["taxable_amount"],
        "tax_rate" => line["tax_rate"],
        "tax_status" => line["tax_status"],
        "tax_exempt_reason" => line["tax_exempt_reason"],
        "amount_includes_tax" => DocumentFormHelpers.amount_includes_tax(line),
        "tax_details" => line["tax_details"] || [],
        "dimensions" => line["dimensions"] || %{}
      }
    end)
  end

  defp calculate_lines_total(line_items) do
    line_items
    |> Enum.reduce(Decimal.new(0), fn line, acc ->
      amount = CanonicalUtils.to_decimal(line["amount"]) || Decimal.new(0)
      Decimal.add(acc, amount)
    end)
  end

  defp parse_line_items(nil), do: [LineItemsEditor.initial_expense_line_item()]

  defp parse_line_items(lines_map) when is_map(lines_map) do
    lines_map
    |> Enum.sort_by(fn {k, _v} -> String.to_integer(k) end)
    |> Enum.map(fn {_k, line} ->
      dimensions =
        ["class", "location"]
        |> Map.new(&{&1, line["dimension_#{&1}"]})
        |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
        |> then(&Map.merge(line["dimensions"] || %{}, &1))

      line
      |> Map.put("dimensions", dimensions)
      |> Map.drop(["dimension_class", "dimension_location"])
    end)
    |> case do
      [] -> [LineItemsEditor.initial_expense_line_item()]
      lines -> lines
    end
  end

  defp process_expense(tenant, payload, actor, params, action, target_document_id \\ nil) do
    command_key = Map.fetch!(params, "__provenance_command_key__")

    provenance = [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.ExpenseLive.Form:#{action}"
    ]

    provenance =
      if target_document_id do
        Keyword.put(provenance, :target_document_id, target_document_id)
      else
        provenance
      end

    ExpenseWorkflow.process(tenant, payload,
      actor: actor,
      actor_provenance: provenance
    )
  end

  defp action_provenance(socket, action) do
    command_key = socket.assigns.expense_action_command_key

    [
      surface: :ui,
      action: action,
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.ExpenseLive.Form:#{action}"
    ]
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
# credo:disable-for-this-file Backfill.Credo.Check.Warning.WebLayerHelperProliferation

defmodule BackfillWeb.Canonical.DepositLive do
  @moduledoc """
  LiveView for canonical Deposit management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane with deposit lines from canonical version
  - Inline create/edit form in detail pane
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Helpers.ListPage.Events

  alias BackfillWeb.Live.Canonical.DocumentEditor

  alias BackfillWeb.Canonical.DepositLive.Views

  require Ash.Query
  alias Ash.Query
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Document
  alias Backfill.Inbound.Finance.DepositWorkflow
  alias BackfillWeb.Canonical.DepositLive.Data
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.DepositListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers

  import BackfillWeb.Helpers.ListPage.Parsing,
    only: [parse_date: 1, parse_decimal: 1, presence: 1]

  @filter_spec [
    search: "q",
    account: "account",
    status: "status",
    source: "source",
    date_from: "from",
    date_to: "to"
  ]

  use BackfillWeb.ListPage,
    config_module: DepositListConfig,
    resource_name: :deposits,
    load_fn: :load_deposits,
    push_url_fn: :push_url_params,
    select_fn: :select_deposit,
    clear_fn: :clear_selection,
    load_detail_fn: :load_deposit_detail,
    contract: Backfill.Contracts.Surface.Deposit,
    saved_views: %{
      scope: :deposits,
      base_path: "/deposits",
      filter_keys: %{
        "q" => :search,
        "account" => :account,
        "status" => :status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(params, _session, socket) do
    tenant = socket.assigns.selected_tenant
    form_command_key = Ecto.UUID.generate()

    socket =
      socket
      |> Mount.init_list_assigns(config_module: DepositListConfig, resource_name: :deposits)
      |> assign(:loading, false)
      |> assign(:grouped_deposits, nil)
      |> assign(:journal_entries, [])
      |> assign(:activity_timeline, [])
      |> assign(:deposit_lines, [])
      |> assign(:deposit_detail_calculation, nil)
      |> assign(:accounts, %{})
      |> assign(:deposit_to_account_id, nil)
      |> assign(:form_deposit_lines, [default_deposit_line()])
      |> assign(:available_payments, [])
      |> assign(:available_receipts, [])
      |> assign(:account_options, [])
      |> assign(:deposit_line_account_options, [])
      |> assign(:deposit_form_command_key, form_command_key)
      |> assign(
        :deposit_form_command_token,
        DocumentFormHelpers.sign_form_command(
          socket.assigns,
          tenant.id,
          params["id"],
          form_command_key,
          :deposit_form_command
        )
      )

    socket =
      if connected?(socket) do
        socket
        |> Data.load_account_options()
        |> Data.load_deposit_line_accounts()
        |> load_depositable_documents()
        |> load_saved_views()
      else
        socket
      end

    {:ok, socket, layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = __lp_ensure_list_loaded__(socket, params)

    socket =
      case socket.assigns.live_action do
        :show ->
          DocumentEditor.show(socket, params["id"], &load_deposit_detail/2)

        :new ->
          deposit_to_account_id = params["deposit_to_account_id"]

          socket
          |> DocumentEditor.new_form(:selected_deposit, &default_deposit_form_data/1)
          |> assign(:deposit_to_account_id, deposit_to_account_id)
          |> assign(:form_deposit_lines, [default_deposit_line()])

        :edit ->
          load_deposit_for_edit(socket, params["id"])

        :index ->
          socket
          |> DocumentEditor.close_form(:selected_deposit)
          |> assign(:deposit_detail_calculation, nil)
      end

    {:noreply, assign_form_command_token(socket, params["id"])}
  end

  defp assign_form_command_token(socket, target_document_id),
    do: DocumentFormHelpers.assign_form_command(socket, target_document_id, :deposit_form_command)

  @impl true
  defdelegate render(assigns), to: Views

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("filter_change", params, socket),
    do: Events.apply_filters(socket, params, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "deposit", socket.assigns.selected_deposit.id)

  # Form events
  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :deposit_form_command,
        &handle_event("validate", &1, &2)
      )

  @impl true
  def handle_event("validate", %{"deposit" => params} = all_params, socket) do
    form = to_form(params)
    new_lines = parse_deposit_lines(all_params["deposit_lines"])
    lines = reset_lines_on_type_change(new_lines, socket.assigns.form_deposit_lines)
    {:noreply, socket |> assign(:form, form) |> assign(:form_deposit_lines, lines)}
  end

  @impl true
  def handle_event("validate", params, socket) do
    new_lines = parse_deposit_lines(params["deposit_lines"])
    lines = reset_lines_on_type_change(new_lines, socket.assigns.form_deposit_lines)
    {:noreply, assign(socket, :form_deposit_lines, lines)}
  end

  @impl true
  def handle_event("add_deposit_line", _params, socket) do
    lines = socket.assigns.form_deposit_lines ++ [default_deposit_line()]
    {:noreply, assign(socket, :form_deposit_lines, lines)}
  end

  @impl true
  def handle_event("remove_deposit_line", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    lines = List.delete_at(socket.assigns.form_deposit_lines, index)
    lines = if Enum.empty?(lines), do: [default_deposit_line()], else: lines
    {:noreply, assign(socket, :form_deposit_lines, lines)}
  end

  @impl true
  def handle_event("save", %{"deposit" => params} = all_params, socket) do
    lines = parse_deposit_lines(all_params["deposit_lines"]) |> strip_empty_deposit_lines()
    socket = socket |> assign(:submitting, true) |> assign(:form_deposit_lines, lines)
    deposit_to_account_id = socket.assigns.deposit_to_account_id

    cond do
      is_nil(deposit_to_account_id) || deposit_to_account_id == "" ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Please select a bank account")}

      true ->
        actor = socket.assigns[:actor]
        command_key = socket.assigns.deposit_form_command_key

        result =
          case {socket.assigns.form_mode, params["status"]} do
            {:new, _} ->
              create_deposit(
                socket.assigns.tenant,
                params,
                deposit_to_account_id,
                lines,
                actor,
                command_key
              )

            {:edit, "void"} ->
              void_deposit(
                socket.assigns.tenant,
                socket.assigns.selected_deposit,
                actor,
                command_key
              )

            {:edit, _} ->
              update_deposit(
                socket.assigns.tenant,
                socket.assigns.selected_deposit,
                params,
                deposit_to_account_id,
                lines,
                actor,
                command_key
              )
          end

        DocumentEditor.finish_save(
          socket,
          result,
          all_params["save_action"],
          "Deposit",
          ~p"/deposits",
          &inspect/1
        )
    end
  end

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"deposit_to_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :deposit_to_account_id, id)}
  end

  @impl true
  def handle_info(
        {"deposit_line_account_selected", %{id: account_id, transaction_id: index_str}},
        socket
      ) do
    index = String.to_integer(index_str)
    lines = socket.assigns.form_deposit_lines
    line = Enum.at(lines, index)

    socket =
      if line do
        updated_line = Map.put(line, "account_id", account_id)
        assign(socket, :form_deposit_lines, List.replace_at(lines, index, updated_line))
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info({"deposit_line_doc_selected", %{id: doc_id, transaction_id: index_str}}, socket) do
    index = String.to_integer(index_str)
    lines = socket.assigns.form_deposit_lines
    line = Enum.at(lines, index)

    socket =
      if doc_id && doc_id != "" && line do
        doc_type = line["source_document_type"]

        {description, amount, doc_number, customer_id} =
          find_document_details(doc_type, doc_id, socket)

        updated_line =
          line
          |> Map.put("source_document_id", doc_id)
          |> Map.put("source_document_number", doc_number)
          |> Map.put("description", description)
          |> Map.put("amount", amount)
          |> Map.put("customer_id", customer_id)

        assign(socket, :form_deposit_lines, List.replace_at(lines, index, updated_line))
      else
        # Cleared selection
        if line do
          updated_line =
            line
            |> Map.put("source_document_id", nil)
            |> Map.put("source_document_number", nil)
            |> Map.put("description", "")
            |> Map.put("amount", "")
            |> Map.put("customer_id", nil)

          assign(socket, :form_deposit_lines, List.replace_at(lines, index, updated_line))
        else
          socket
        end
      end

    {:noreply, socket}
  end

  # ============================================================================
  # Bulk Action Helpers (none for deposits, but required by ListPage macro)
  # ============================================================================

  defp load_depositable_documents(socket) do
    tenant = socket.assigns.tenant

    # Load payments that could be included in a deposit.
    # Payment.status is an atom enum of [:pending, :completed, :failed, :refunded, :void];
    # there is no :succeeded value, so the previous "succeeded" filter silently excluded
    # every completed payment from the deposit picker.
    payments =
      case Backfill.Resources.Finance.Payment
           |> Query.for_read(:read, %{}, actor: socket.assigns[:actor], tenant: tenant.id)
           |> Query.filter(status in [:completed, :pending])
           |> Query.sort(occurred_at: :desc, id: :asc)
           |> Query.limit(200)
           |> Ash.read() do
        {:ok, records} ->
          Enum.map(records, fn p ->
            label =
              [
                Formatting.format_date(p.occurred_at),
                p.source_id && Formatting.truncate_id(p.source_id),
                p.payment_method,
                Formatting.format_currency(p.amount, p.currency)
              ]
              |> Enum.reject(&is_nil/1)
              |> Enum.join(" - ")

            %{id: p.id, name: label, record: p}
          end)

        _ ->
          []
      end

    # Load sales receipts that could be included
    receipts =
      case Backfill.Resources.Finance.SalesReceipt
           |> Query.for_read(:read, %{}, actor: socket.assigns.actor, tenant: tenant.id)
           |> Query.filter(approval_status != :void)
           |> Query.sort(receipt_date: :desc_nils_last, id: :asc)
           |> Query.limit(200)
           |> Ash.read() do
        {:ok, records} ->
          Enum.map(records, fn r ->
            label =
              [
                Formatting.format_date(r.receipt_date),
                r.receipt_number || r.document_number,
                r.customer_name,
                Formatting.format_currency(r.amount || r.total_amount, r.currency)
              ]
              |> Enum.reject(&is_nil/1)
              |> Enum.join(" - ")

            %{id: r.id, name: label, record: r}
          end)

        _ ->
          []
      end

    socket
    |> assign(:available_payments, payments)
    |> assign(:available_receipts, receipts)
  end

  defp find_document_details("payment", doc_id, socket) do
    case Enum.find(socket.assigns.available_payments, &(&1.id == doc_id)) do
      %{record: p} ->
        description =
          [p.payment_method, p.source_id && Formatting.truncate_id(p.source_id)]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" - ")

        amount = if p.amount, do: Decimal.to_string(p.amount), else: ""
        {description, amount, p.source_id, p.customer_id}

      nil ->
        {"", "", nil, nil}
    end
  end

  defp find_document_details("sales_receipt", doc_id, socket) do
    case Enum.find(socket.assigns.available_receipts, &(&1.id == doc_id)) do
      %{record: r} ->
        description =
          [r.receipt_number || r.document_number, r.customer_name]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" - ")

        amount_val = r.amount || r.total_amount
        amount = if amount_val, do: Decimal.to_string(amount_val), else: ""
        {description, amount, r.receipt_number || r.source_id, r.customer_id}

      nil ->
        {"", "", nil, nil}
    end
  end

  defp find_document_details(_, _, _), do: {"", "", nil, nil}

  defp load_deposit_for_edit(socket, deposit_id) do
    tenant = socket.assigns.tenant

    case Banking.get_canonical_deposit(deposit_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, deposit} ->
        form_data = %{
          "deposit_date" =>
            if(deposit.deposit_date, do: Date.to_iso8601(deposit.deposit_date), else: ""),
          "document_number" => deposit.document_number,
          "status" => deposit.status || "pending",
          "currency" => deposit.currency,
          "memo" => deposit.memo
        }

        form_lines = deposit_form_lines(deposit.id, tenant.id, socket.assigns[:actor])

        socket
        |> DocumentEditor.edit_form(:selected_deposit, deposit, form_data)
        |> assign(:deposit_to_account_id, deposit.deposit_to_account_id)
        |> assign(:form_deposit_lines, form_lines)

      {:error, _} ->
        socket
        |> put_flash(:error, "Deposit not found")
        |> push_navigate(to: ~p"/deposits")
    end
  end

  # ============================================================================
  # Form Helpers
  # ============================================================================

  # When a line's type changes, reset document reference fields so the new
  # SearchableSelect starts fresh (payments vs sales receipts).
  defp deposit_form_lines(deposit_id, tenant_id, actor) do
    with {:ok, versions} <-
           Document.list_document_versions(deposit_id, tenant: tenant_id, actor: actor),
         version when not is_nil(version) <-
           Enum.find(versions, & &1.latest) || List.first(versions),
         payload = version.payload || %{},
         [_ | _] = lines <- payload["lines"] || payload["line_items"] || [] do
      Enum.map(lines, &deposit_form_line/1)
    else
      _ -> [default_deposit_line()]
    end
  end

  defp deposit_form_line(line) do
    %{
      "line_key" => line["line_key"],
      "line_ref" => line["line_ref"],
      "source_document_type" => line["source_document_type"] || "other",
      "source_document_id" => line["source_document_id"],
      "source_document_number" => line["source_document_number"],
      "customer_id" => line["customer_id"],
      "description" => line["description"] || "",
      "amount" => to_string(line["amount"] || ""),
      "account_id" => line["account_id"]
    }
  end

  defp reset_lines_on_type_change(new_lines, old_lines) do
    Enum.with_index(new_lines)
    |> Enum.map(fn {new_line, idx} ->
      old_line = Enum.at(old_lines, idx)

      if old_line && new_line["source_document_type"] != old_line["source_document_type"] do
        %{
          "line_key" => old_line["line_key"] || Ecto.UUID.generate(),
          "line_ref" => old_line["line_ref"],
          "source_document_type" => new_line["source_document_type"],
          "source_document_id" => nil,
          "source_document_number" => nil,
          "description" => "",
          "amount" =>
            if(new_line["source_document_type"] == "other", do: new_line["amount"], else: ""),
          "customer_id" => nil,
          "account_id" => nil
        }
      else
        new_line
      end
    end)
  end

  defp default_deposit_form_data(currency) do
    %{
      "deposit_date" => Date.to_iso8601(Date.utc_today()),
      "document_number" => "",
      "currency" => currency,
      "status" => "deposited",
      "memo" => ""
    }
  end

  defp default_deposit_line do
    %{
      "line_key" => Ecto.UUID.generate(),
      "line_ref" => nil,
      "source_document_type" => "payment",
      "source_document_id" => nil,
      "source_document_number" => nil,
      "description" => "",
      "amount" => "",
      "customer_id" => nil,
      "account_id" => nil
    }
  end

  defp parse_deposit_lines(nil), do: [default_deposit_line()]

  defp parse_deposit_lines(lines_map) when is_map(lines_map) do
    lines_map
    |> Enum.sort_by(fn {key, _} -> String.to_integer(key) end)
    |> Enum.map(fn {_key, line} ->
      %{
        "line_key" => presence_val(line["line_key"]) || Ecto.UUID.generate(),
        "line_ref" => presence_val(line["line_ref"]),
        "source_document_type" => line["source_document_type"] || "payment",
        "source_document_id" => presence_val(line["source_document_id"]),
        "source_document_number" => presence_val(line["source_document_number"]),
        "description" => line["description"] || "",
        "amount" => line["amount"] || "",
        "customer_id" => presence_val(line["customer_id"]),
        "account_id" => presence_val(line["account_id"])
      }
    end)
  end

  defp parse_deposit_lines(_), do: [default_deposit_line()]

  defp presence_val(nil), do: nil
  defp presence_val(""), do: nil
  defp presence_val(val), do: val

  defp strip_empty_deposit_lines(lines) do
    non_empty =
      Enum.filter(lines, fn line ->
        (line["source_document_id"] || "") != "" ||
          (line["description"] || "") != "" ||
          (line["amount"] || "") != ""
      end)

    if Enum.empty?(non_empty), do: [], else: non_empty
  end

  defp calculate_deposit_total(lines) do
    Enum.reduce(lines, Decimal.new(0), fn line, acc ->
      amount = parse_decimal(line["amount"])
      if amount, do: Decimal.add(acc, amount), else: acc
    end)
  end

  defp create_deposit(tenant, params, deposit_to_account_id, lines, actor, command_key) do
    total = calculate_deposit_total(lines)
    deposit_date = parse_date(params["deposit_date"])

    payload = %{
      "deposit_id" => "manual-#{System.system_time(:millisecond)}",
      "source_system" => "manual",
      "document_number" => presence(params["document_number"]),
      "status" => params["status"] || "deposited",
      "currency" => params["currency"],
      "total_amount" => Decimal.to_string(total),
      "deposit_date" => if(deposit_date, do: Date.to_iso8601(deposit_date)),
      "memo" => presence(params["memo"]),
      "deposit_to_account_id" => deposit_to_account_id,
      "line_items" => build_deposit_line_items(lines, params)
    }

    provenance = [
      surface: :ui,
      action: :create,
      idempotency_scope: "deposit:ui:form",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.DepositLive:create"
    ]

    case DepositWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        Banking.get_canonical_deposit(id, tenant: tenant.id, actor: actor)

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, "Validation failed: #{inspect(errors)}"}

      {:error, {:processing_failed, %{reason: r}}} ->
        {:error, "Processing failed: #{inspect(r)}"}

      {:error, other} ->
        {:error, other}
    end
  end

  defp build_deposit_line_items(lines, params) do
    lines
    |> Enum.with_index(1)
    |> Enum.map(fn {line, idx} ->
      amount = parse_decimal(line["amount"])

      %{
        "line_number" => idx,
        "line_key" => line["line_key"],
        "line_ref" => line["line_ref"],
        "source_document_type" => line["source_document_type"] || "other",
        "source_document_id" => line["source_document_id"],
        "source_document_number" => line["source_document_number"],
        "customer_id" => line["customer_id"],
        "description" => line["description"],
        "amount" => if(amount, do: Decimal.to_string(amount), else: "0"),
        "currency" => params["currency"],
        "account_id" => line["account_id"]
      }
    end)
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp update_deposit(
         tenant,
         deposit,
         params,
         deposit_to_account_id,
         lines,
         actor,
         command_key
       ) do
    total = calculate_deposit_total(lines)
    deposit_date = parse_date(params["deposit_date"])

    payload = %{
      "deposit_id" => deposit.source_id || deposit.id,
      "source_id" => deposit.source_id || deposit.id,
      "source_system" => deposit.source_system || "manual",
      "connection_id" => deposit.connection_id,
      "document_number" => presence(params["document_number"]),
      "status" => params["status"] || to_string(deposit.status || :deposited),
      "currency" => params["currency"],
      "total_amount" => Decimal.to_string(total),
      "deposit_date" => if(deposit_date, do: Date.to_iso8601(deposit_date)),
      "memo" => presence(params["memo"]),
      "deposit_to_account_id" => deposit_to_account_id,
      "line_items" => build_deposit_line_items(lines, params)
    }

    provenance = [
      surface: :ui,
      action: :update,
      idempotency_scope: "deposit:ui:form",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.DepositLive:update",
      target_document_id: deposit.id
    ]

    case DepositWorkflow.process(tenant, payload,
           actor: actor,
           actor_provenance: provenance,
           quarantine?: false
         ) do
      {:ok, %{document_id: id}} ->
        Banking.get_canonical_deposit(id, tenant: tenant.id, actor: actor)

      {:error, {:invalid_payload, errors, _meta}} ->
        {:error, "Validation failed: #{inspect(errors)}"}

      {:error, {:processing_failed, %{reason: r}}} ->
        {:error, "Processing failed: #{inspect(r)}"}

      {:error, other} ->
        {:error, other}
    end
  end

  defp void_deposit(tenant, deposit, actor, command_key) do
    provenance = [
      surface: :ui,
      action: :void,
      idempotency_scope: "deposit:ui:form",
      idempotency_key: command_key,
      correlation_id: command_key,
      executor_id: "BackfillWeb.Canonical.DepositLive:void",
      target_document_id: deposit.id
    ]

    DepositWorkflow.perform_action(tenant, deposit, :void,
      actor: actor,
      actor_provenance: provenance,
      quarantine?: false
    )
  end

  defp load_deposits(socket), do: Data.load_deposits(socket)

  defp load_deposit_detail(socket, id), do: Data.load_deposit_detail(socket, id)

  defp build_export_query(socket), do: Data.build_export_query(socket)
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive do
  @moduledoc """
  LiveView for canonical Payment management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane (50% width)
  - Bulk selection and actions
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state for filters, sort, and selection
  """
  use BackfillWeb, :live_view

  require Ash.Query

  alias Ash.Query
  alias Backfill.Contracts.Surface.PaymentProjectionMetadata
  alias Backfill.Csv.ResourceExporter
  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias BackfillWeb.Canonical.PaymentLive.Data
  alias BackfillWeb.Canonical.PaymentLive.Form
  alias BackfillWeb.Canonical.PaymentLive.Views
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.PaymentListConfig
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers

  @filter_spec [search: "q", status: "status", source: "source", date_from: "from", date_to: "to"]

  use BackfillWeb.ListPage,
    id_filters: [customer_id: :customer_filter, import_job_id: :import_job_id],
    config_module: PaymentListConfig,
    resource_name: :payments,
    load_fn: :load_payments,
    push_url_fn: :push_url_params,
    select_fn: :select_payment,
    clear_fn: :clear_selection,
    selected_record_key: :selected_payment,
    load_detail_fn: {BackfillWeb.Canonical.PaymentLive.Data, :load_payment_detail},
    contract: Backfill.Contracts.Surface.Payment,
    saved_views: %{
      scope: :payments,
      base_path: "/payments",
      url_keys: %{
        "search" => "q",
        "status_filter" => "status",
        "source_filter" => "source",
        "date_from" => "from",
        "date_to" => "to"
      },
      filter_keys: %{
        "search" => :search,
        "status_filter" => :status,
        "source_filter" => :source,
        "date_from" => :date_from,
        "date_to" => :date_to
      }
    }

  @impl true
  def mount(params, _session, socket) do
    tenant = socket.assigns.selected_tenant
    form_command_key = Ecto.UUID.generate()

    {:ok,
     socket
     |> Mount.init_list_assigns(
       config_module: PaymentListConfig,
       resource_name: :payments,
       selected_record_key: :selected_payment
     )
     # Payment-specific data
     |> assign(:loading, false)
     |> assign(:grouped_payments, nil)
     |> assign(:journal_entries, [])
     |> assign(:activity_timeline, [])
     |> assign(:related_documents, [])
     |> assign(:payment_allocations, [])
     |> assign(:payment_form_command_key, form_command_key)
     |> assign(
       :payment_form_command_token,
       DocumentFormHelpers.sign_form_command(
         socket.assigns,
         tenant.id,
         params["id"],
         form_command_key,
         :payment_form_command
       )
     )
     |> assign(:payment_action_command_key, Ecto.UUID.generate())
     |> assign(:payment_bulk_command_key, Ecto.UUID.generate())
     |> assign(:return_to, nil)
     |> assign(:customers, [])
     |> assign(:selected_customer_id, "")
     # Invoice allocation state
     |> assign(:all_invoices, [])
     |> assign(:customer_invoices, [])
     |> assign(:selected_invoices, MapSet.new())
     |> assign(:allocations, %{})
     |> assign(:original_allocations, %{})
     |> assign(:allocation_ids, %{})
     |> assign(:unresolved_allocations?, false)
     # Deposit account state
     |> assign(:deposit_account_id, nil)
     |> assign(:deposit_account_options, [])
     # Bulk deposit account assignment
     |> assign(:bulk_assigning_deposit_account, false)
     |> assign(:bulk_deposit_account_id, nil)
     |> assign(:customer_filter, nil)
     |> assign(:filter_customers, [])
     |> assign(:payment_rows, %{})
     |> assign(:saved_views, [])
     |> then(fn socket ->
       if connected?(socket) do
         socket
         |> Data.load_deposit_account_options()
         |> Data.load_filter_customers()
         |> load_saved_views()
       else
         socket
       end
     end), layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = __lp_ensure_list_loaded__(socket, params, &parse_url_params/2)

    socket =
      case socket.assigns.live_action do
        :show ->
          payment_id = params["id"]

          socket
          |> assign(:selected_id, payment_id)
          |> Data.load_payment_detail(payment_id)

        :new ->
          customer_id = params["customer_id"] || ""
          invoice_id = params["invoice_id"]
          return_to = params["return_to"]

          socket
          |> Data.load_form_customers()
          |> Data.load_all_invoices()
          |> assign(:form_mode, :new)
          |> assign(
            :form,
            to_form(
              Form.default_payment_form_data(socket.assigns.selected_tenant.functional_currency)
            )
          )
          |> assign(:selected_payment, nil)
          |> assign(:selected_id, nil)
          |> assign(:selected_customer_id, customer_id)
          |> assign(:selected_invoices, MapSet.new())
          |> assign(:allocations, %{})
          |> assign(:original_allocations, %{})
          |> assign(:allocation_ids, %{})
          |> assign(:unresolved_allocations?, false)
          |> assign(:return_to, return_to)
          |> Data.load_customer_invoices(customer_id)
          |> Data.prefill_from_invoice(invoice_id)

        :edit ->
          payment_id = params["id"]

          socket
          |> Data.load_form_customers()
          |> Data.load_all_invoices()
          |> Data.load_payment_for_edit(payment_id)

        :index ->
          socket
          |> DocumentEditor.close_form(:selected_payment)
      end

    {:noreply, socket}
  end

  defp parse_url_params(socket, params) do
    socket = __lp_parse_url_params__(socket, params)

    assign(
      socket,
      :visible_columns,
      case socket.assigns.visible_columns do
        column_ids when is_list(column_ids) ->
          column_ids
          |> Enum.map(fn
            "reference" -> "reference_number"
            id -> id
          end)
          |> Enum.uniq()

        _ ->
          PaymentListConfig.default_visible_columns()
      end
    )
  end

  @impl true
  def render(assigns), do: Views.payment_page(assigns)

  # ============================================================================
  # Macro-Required Private Functions
  # ============================================================================

  defp load_payments(socket), do: Data.load_payments(socket)
  defp build_export_query(socket), do: Data.export_query(socket)

  # ============================================================================
  # Event Handlers — Macro-Dependent (stay in main)
  # ============================================================================

  @impl true
  def handle_event("export_csv", _params, socket) do
    actor = socket.assigns[:actor]

    Events.export_csv(socket, fn tenant_id ->
      payments =
        socket
        |> Data.export_query()
        |> Query.load([:customer])
        |> Ash.read!(actor: actor, tenant: tenant_id)

      payloads = Data.latest_payment_payloads(payments, tenant_id, actor)

      rows =
        Enum.map(payments, fn payment ->
          Map.get(socket.assigns.payment_rows, payment.id) ||
            Data.project_payment_row(payment, tenant_id, actor, payloads)
        end)

      ResourceExporter.export_rows(
        "payments",
        PaymentProjectionMetadata.csv_headers(),
        rows,
        tenant_id
      )
    end)
  end

  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(socket, params, @filter_spec, &push_url_params/1,
        oldest_first: "pending"
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1, customer_filter: nil)

  @impl true
  def handle_event("void_payment", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :void)
  end

  @impl true
  def handle_event("delete_payment", %{"id" => id}, socket) do
    perform_lifecycle_action(socket, id, :delete)
  end

  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :payment_form_command,
        &Form.handle_validate/2
      )

  @impl true
  def handle_event("bulk_action:" <> action_id, _params, socket) do
    case action_id do
      "assign_deposit_account" ->
        {:noreply,
         socket
         |> assign(:bulk_assigning_deposit_account, true)
         |> assign(:bulk_deposit_account_id, nil)}

      _ ->
        {:noreply, open_bulk_modal(socket, action_id, records_key: :payments)}
    end
  end

  # ============================================================================
  # Event Handlers — Delegated to Data
  # ============================================================================

  @impl true
  def handle_event("close_bulk_deposit_assignment", _params, socket),
    do: Data.handle_close_bulk_deposit_assignment(socket)

  @impl true
  def handle_event("save_bulk_deposit_assignment", _params, socket),
    do: Data.handle_save_bulk_deposit_assignment(socket)

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "payment", socket.assigns.selected_payment.id)

  # ============================================================================
  # Event Handlers — Delegated to Form
  # ============================================================================

  @impl true
  def handle_event("validate", %{"payment" => _} = params, socket),
    do: Form.handle_validate(params, socket)

  @impl true
  def handle_event("save", %{"payment" => _} = params, socket),
    do: Form.handle_save(params, socket)

  @impl true
  def handle_event("toggle_invoice", params, socket),
    do: Form.handle_toggle_invoice(params, socket)

  @impl true
  def handle_event("update_allocation", params, socket),
    do: Form.handle_update_allocation(params, socket)

  @impl true
  def handle_event("auto_apply", params, socket),
    do: Form.handle_auto_apply(params, socket)

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"filter_customer_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :customer_filter, id, &push_url_params/1)

  @impl true
  def handle_info({"customer_selected", %{id: customer_id}}, socket) do
    current = socket.assigns.form.source
    form_data = Map.put(current, "customer_id", customer_id)

    {:noreply,
     socket
     |> assign(:form, to_form(form_data))
     |> assign(:selected_customer_id, customer_id)
     |> Data.load_customer_invoices(customer_id)
     |> assign(:selected_invoices, MapSet.new())
     |> assign(:allocations, %{})}
  end

  @impl true
  def handle_info({"open_party_creator", payload}, socket) do
    DocumentFormHelpers.open_party_creator(payload, socket)
  end

  @impl true
  def handle_info({:put_flash, kind, msg}, socket), do: {:noreply, put_flash(socket, kind, msg)}

  @impl true
  def handle_info({:party_created, %{party: customer, party_type: :customer}}, socket) do
    current = socket.assigns.form.source
    form_data = Map.put(current, "customer_id", customer.id)

    {:noreply,
     socket
     |> Data.load_form_customers()
     |> assign(:form, to_form(form_data))
     |> assign(:selected_customer_id, customer.id)
     |> Data.load_customer_invoices(customer.id)
     |> assign(:selected_invoices, MapSet.new())
     |> assign(:allocations, %{})}
  end

  @impl true
  def handle_info({"deposit_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :deposit_account_id, id)}
  end

  @impl true
  def handle_info({"bulk_deposit_account_selected", %{id: id}}, socket) do
    {:noreply, assign(socket, :bulk_deposit_account_id, id)}
  end

  defp perform_lifecycle_action(socket, id, action) do
    tenant = socket.assigns.tenant
    actor = socket.assigns[:actor]

    case Finance.get_canonical_payment(id, tenant: tenant.id, actor: actor) do
      {:ok, payment} ->
        command_key =
          "#{socket.assigns.payment_action_command_key}:#{action}:#{payment.id}"

        provenance = [
          surface: :ui,
          action: action,
          target_document_id: payment.id,
          idempotency_key: command_key,
          idempotency_scope: "payment:ui:lifecycle",
          correlation_id: command_key,
          executor_id: "BackfillWeb.Canonical.PaymentLive:#{action}"
        ]

        case PaymentWorkflow.perform_action(tenant, payment, action,
               actor: actor,
               actor_provenance: provenance
             ) do
          {:ok, _updated} ->
            {:noreply,
             socket
             |> assign(:payment_action_command_key, Ecto.UUID.generate())
             |> Data.load_payments()
             |> clear_selection()
             |> put_flash(:success, "Payment voided")}

          {:error, _error} ->
            {:noreply, put_flash(socket, :error, "Failed to #{action} payment")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Payment not found")}
    end
  end
end

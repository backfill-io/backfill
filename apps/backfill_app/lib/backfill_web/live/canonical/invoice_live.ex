# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceLive do
  @moduledoc """
  LiveView for canonical Invoice management.

  Features:
  - Full-width data table with sortable columns
  - Slide-in detail pane (50% width)
  - Bulk selection and actions
  - Collapsible grouping
  - Column visibility controls
  - URL-persisted state for filters, sort, and selection
  """
  use BackfillWeb, :live_view

  alias Backfill.Documents.ListPage
  alias Backfill.Finance.DirectoryList
  alias Backfill.Resources.Finance.Customer

  require Ash.Query
  alias Ash.Query
  alias Backfill.Contracts.Surface.InvoiceProjectionData
  alias Backfill.Contracts.Surface.InvoiceProjectionMetadata
  alias Backfill.Csv.ResourceExporter
  alias Backfill.Domains.Finance
  alias Backfill.Extensions.PaymentLinks
  alias Backfill.Extensions.PaymentLinks.Service, as: PaymentLinkService
  alias Backfill.Finance.SalesList
  alias Backfill.PDF.Filename
  alias Backfill.PDF.InvoicePDF
  alias Backfill.Permissions
  alias Backfill.Resources.CanonicalUtils
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Workers.InvoiceEmailWorker
  alias BackfillWeb.Canonical.InvoiceLive.Actions
  alias BackfillWeb.Canonical.InvoiceLive.Views
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.ListConfigs.InvoiceListConfig
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [load_customer: 3, get_customer_name: 2]

  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  @filter_spec [search: "q", status: "status", source: "source", date_from: "from", date_to: "to"]

  use BackfillWeb.ListPage,
    id_filters: [customer_id: :customer_filter, import_job_id: :import_job_id],
    config_module: InvoiceListConfig,
    resource_name: :invoices,
    load_fn: :load_invoices,
    push_url_fn: :push_url_params,
    select_fn: :select_invoice,
    clear_fn: :clear_selection,
    load_detail_fn: :load_invoice_detail,
    saved_views: %{
      scope: :invoices,
      base_path: "/invoices",
      filter_keys: %{
        "q" => :search,
        "status" => :status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> Mount.init_list_assigns(config_module: InvoiceListConfig, resource_name: :invoices)

      # Invoice-specific assigns
      |> assign(:loading, false)
      |> assign(:invoice_action_command_key, Ecto.UUID.generate())
      |> assign(:invoice_bulk_command_key, Ecto.UUID.generate())
      |> assign(:grouped_invoices, nil)
      |> assign(:invoice_rows, %{})
      |> assign(:customers, [])
      |> assign(:journal_entries, [])
      |> assign(:activity_timeline, [])
      |> assign(:related_documents, [])
      |> assign(:invoice_customer, nil)
      |> assign(:invoice_due_date, nil)
      |> assign(:invoice_terms, nil)
      |> assign(:invoice_line_items, [])
      |> assign(:invoice_items_map, %{})
      |> assign(:invoice_dimensions, %{})
      |> assign(:invoice_detail_calculation, nil)
      |> assign(:customer_filter, nil)
      |> assign(:filter_customers, [])

    socket =
      if connected?(socket) do
        load_saved_views(socket)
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
          invoice_id = params["id"]

          socket
          |> assign(:selected_id, invoice_id)
          |> load_invoice_detail(invoice_id)

        :index ->
          socket
          |> assign(:page_title, "Invoices")
          |> assign(:selected_id, nil)
          |> assign(:selected_invoice, nil)
          |> assign(:invoice_due_date, nil)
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
        oldest_first: "draft"
      )

  def handle_event("export_csv", _params, socket) do
    actor = socket.assigns[:actor]

    Events.export_csv(socket, fn tenant_id ->
      rows =
        socket
        |> build_export_query()
        |> Query.load([:customer])
        |> Ash.read!(actor: actor, tenant: tenant_id)
        |> project_invoice_rows(tenant_id, actor)

      ResourceExporter.export_rows(
        "invoices",
        InvoiceProjectionMetadata.csv_headers(),
        rows,
        tenant_id
      )
    end)
  end

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1, customer_filter: nil)

  @impl true
  def handle_event("select_record", %{"id" => id}, socket) do
    socket =
      if socket.assigns.selected_id == id do
        socket
      else
        assign(socket, :invoice_action_command_key, Ecto.UUID.generate())
      end

    {:noreply, select_invoice(socket, id)}
  end

  @impl true
  def handle_event("close_detail", _params, socket) do
    {:noreply,
     socket
     |> assign(:invoice_action_command_key, Ecto.UUID.generate())
     |> clear_selection()}
  end

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "invoice", socket.assigns.selected_invoice.id)

  @impl true
  def handle_event("submit_invoice", _params, socket) do
    tenant = socket.assigns.tenant

    with {:ok, invoice} <- Actions.selected_invoice(socket) do
      if Backfill.ApprovalSettings.requires_approval?(tenant, "finance.invoice") do
        Actions.perform(
          socket,
          invoice,
          :submit,
          "Invoice submitted for approval",
          "Failed to submit invoice",
          &load_invoices/1
        )
      else
        Actions.post(socket, invoice, &load_invoices/1)
      end
    else
      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Invoice not found")}
    end
  end

  @impl true
  def handle_event("approve_invoice", _params, socket) do
    case Actions.selected_invoice(socket) do
      {:ok, invoice} ->
        Actions.perform(
          socket,
          invoice,
          :approve,
          "Invoice approved",
          "Failed to approve invoice",
          &load_invoices/1,
          show_invalid?: true
        )

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Invoice not found")}
    end
  end

  @impl true
  def handle_event("reject_invoice", _params, socket) do
    case Actions.selected_invoice(socket) do
      {:ok, invoice} ->
        Actions.perform(
          socket,
          invoice,
          :reject,
          "Invoice rejected",
          "Failed to reject invoice",
          &load_invoices/1
        )

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Invoice not found")}
    end
  end

  @impl true
  def handle_event("void_invoice", _params, socket) do
    case Actions.selected_invoice(socket) do
      {:ok, invoice} ->
        Actions.perform(
          socket,
          invoice,
          :void,
          "Invoice voided",
          "Failed to void invoice",
          &load_invoices/1
        )

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Invoice not found")}
    end
  end

  @impl true
  def handle_event("delete_invoice", _params, socket) do
    case Actions.selected_invoice(socket) do
      {:ok, invoice} ->
        Actions.perform(
          socket,
          invoice,
          :delete,
          "Invoice voided",
          "Failed to void invoice",
          &load_invoices/1,
          clear_selection: &clear_selection/1
        )

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Invoice not found")}
    end
  end

  @impl true
  def handle_event("download_pdf", _params, socket) do
    invoice = socket.assigns.selected_invoice

    if is_nil(invoice) do
      {:noreply, put_flash(socket, :error, "Please select an invoice first")}
    else
      customer = socket.assigns.invoice_customer
      line_items = socket.assigns.invoice_line_items

      case InvoicePDF.generate(invoice, customer, line_items) do
        {:ok, pdf_binary} ->
          filename = Filename.invoice(invoice, socket.assigns.tenant.name)

          {:noreply,
           socket
           |> push_event("download_file", %{
             data: Base.encode64(pdf_binary),
             filename: filename,
             content_type: "application/pdf"
           })}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Could not generate PDF")}
      end
    end
  end

  @impl true
  def handle_event("download_attachment", _params, socket) do
    invoice = socket.assigns.selected_invoice

    url =
      invoice && invoice.attachment_storage_path &&
        BackfillWeb.StorageDownloadController.attachment_download_url(
          invoice.attachment_storage_path,
          socket.assigns.tenant.id,
          invoice.attachment_filename,
          invoice.attachment_content_type
        )

    if url do
      {:noreply, redirect(socket, to: url)}
    else
      {:noreply, put_flash(socket, :error, "This invoice has no downloadable attachment")}
    end
  end

  @impl true
  def handle_event("payment_link_generate", _params, socket) do
    invoice = socket.assigns.selected_invoice
    tenant = socket.assigns.tenant

    case PaymentLinkService.generate_payment_link(invoice, tenant, actor: socket.assigns[:actor]) do
      {:ok, payment_link} ->
        {:noreply,
         socket
         |> put_flash(:success, "Invoice link generated")
         |> assign(:active_tab, "ext:payment_links:payment_link")
         |> assign(:selected_invoice, Map.put(invoice, :_version, System.unique_integer()))
         |> push_event("payment_link_generated", %{url: payment_link.url})}

      {:error, :stripe_not_configured} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Stripe payment collection is not configured."
         )}

      {:error, :payment_collection_not_enabled} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Stripe payment collection is not enabled."
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Failed to generate invoice link: #{inspect(reason)}")}
    end
  end

  def handle_event("payment_link_copy", _params, socket) do
    invoice = socket.assigns.selected_invoice
    tenant = socket.assigns.tenant

    case PaymentLinks.get_payment_link(tenant.id, invoice.id, actor: socket.assigns[:actor]) do
      {:ok, payment_link} ->
        {:noreply,
         socket
         |> push_event("copy_to_clipboard", %{text: payment_link.url})
         |> put_flash(:success, "Invoice link copied to clipboard")}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "No invoice link found")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to get invoice link: #{inspect(reason)}")}
    end
  end

  def handle_event("payment_link_send_email", _params, socket) do
    invoice = socket.assigns.selected_invoice
    customer = socket.assigns.invoice_customer

    cond do
      not Permissions.has_permission?(socket.assigns[:actor], "finance:write") ->
        {:noreply,
         put_flash(socket, :error, "You do not have permission to send invoice emails.")}

      customer && customer.email ->
        result =
          %{
            "tenant_id" => socket.assigns.tenant.id,
            "invoice_id" => invoice.id,
            "recipient_email" => customer.email
          }
          |> InvoiceEmailWorker.new()
          |> Oban.insert()

        case result do
          {:ok, _job} ->
            {:noreply, put_flash(socket, :info, "Invoice email queued for #{customer.email}")}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, "Unable to queue invoice email.")}
        end

      true ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "No customer email address available. Add an email to the customer first."
         )}
    end
  end

  def handle_event("payment_link_cancel", _params, socket) do
    invoice = socket.assigns.selected_invoice
    tenant = socket.assigns.tenant

    case PaymentLinkService.cancel_payment_link(invoice.id, tenant, actor: socket.assigns[:actor]) do
      {:ok, :cancelled} ->
        {:noreply,
         socket
         |> put_flash(:success, "Invoice link cancelled")
         |> assign(
           :selected_invoice,
           Map.put(socket.assigns.selected_invoice, :_version, System.unique_integer())
         )
         |> assign(:active_tab, "ext:payment_links:payment_link")}

      {:error, :cannot_cancel_paid_link} ->
        {:noreply, put_flash(socket, :error, "Cannot cancel — invoice has already been paid")}

      {:error, :cannot_cancel_stripe_hosted} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Stripe-hosted invoice links cannot be cancelled from Backfill."
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to cancel invoice link: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("cancel_bulk_action", _params, socket) do
    {:noreply,
     socket
     |> cancel_bulk_action()
     |> assign(:invoice_bulk_command_key, Ecto.UUID.generate())}
  end

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"filter_customer_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :customer_filter, id, &push_url_params/1)

  # ============================================================================
  # Bulk Action Helpers
  # ============================================================================

  defp execute_bulk_action(socket, "mark_paid", records) do
    Actions.execute_bulk(
      socket,
      records,
      :mark_paid,
      "Marked %{count} invoice(s) as paid",
      &load_invoices/1
    )
  end

  defp execute_bulk_action(socket, "void", records) do
    Actions.execute_bulk(
      socket,
      records,
      :void,
      "Voided %{count} invoice(s)",
      &load_invoices/1
    )
  end

  defp execute_bulk_action(socket, _action, _records), do: socket

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp build_export_query(socket) do
    Pagination.query(socket, &SalesList.invoices/4,
      customer_id: socket.assigns[:customer_filter],
      import_job_id: socket.assigns[:import_job_id]
    )
  end

  @doc """
  Builds list-row projection maps for invoice table rendering and regression tests.
  """
  def project_invoice_rows(invoices, tenant_id, actor) do
    payloads = latest_invoice_payloads(invoices, tenant_id, actor)

    Enum.map(invoices, fn invoice ->
      InvoiceProjectionData.list_row(invoice, payload: Map.get(payloads, invoice.id, %{}))
    end)
  end

  defp project_invoice_rows_map(invoices, tenant_id, actor) do
    payloads = latest_invoice_payloads(invoices, tenant_id, actor)

    Map.new(invoices, fn invoice ->
      {invoice.id,
       InvoiceProjectionData.list_row(invoice, payload: Map.get(payloads, invoice.id, %{}))}
    end)
  end

  @doc """
  Loads latest canonical invoice payloads keyed by document id.
  """
  def latest_invoice_payloads([], _tenant_id, _actor), do: %{}

  def latest_invoice_payloads(invoices, tenant_id, actor) do
    document_ids = Enum.map(invoices, & &1.id)

    CanonicalVersion
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(
      document_id in ^document_ids and latest == true and document_type == "finance.invoice"
    )
    |> Ash.read!()
    |> Map.new(fn version ->
      payload = version.payload || %{}

      payload =
        if Map.get(payload, "due_at") in [nil, ""] do
          Map.put(payload, "due_at", version.effective_date)
        else
          payload
        end

      {version.document_id, payload}
    end)
  end

  defp load_invoices(socket) do
    tenant = socket.assigns.tenant

    Pagination.load(
      socket,
      build_export_query(socket),
      [invoices: [], invoice_rows: %{}, grouped_invoices: nil, customers: []],
      fn socket, invoices ->
        {customers, options} =
          DirectoryList.page_parties(
            Customer,
            tenant.id,
            socket.assigns[:actor],
            Enum.map(invoices, & &1.customer_id),
            socket.assigns.filter_customers
          )

        invoice_rows = project_invoice_rows_map(invoices, tenant.id, socket.assigns[:actor])

        # Group if needed
        grouped =
          if socket.assigns.group_by,
            do: group_invoices(invoices, socket.assigns.group_by, customers)

        socket
        |> assign(:invoices, invoices)
        |> assign(:invoice_rows, invoice_rows)
        |> assign(:grouped_invoices, grouped)
        |> assign(:customers, customers)
        |> assign(:filter_customers, options)
      end
    )
  end

  defp group_invoices(invoices, "customer_id", customers) do
    Enum.group_by(invoices, fn inv -> get_customer_name(inv, customers) end)
  end

  defp group_invoices(invoices, "approval_status", _customers) do
    Enum.group_by(invoices, & &1.approval_status)
  end

  defp group_invoices(invoices, "month", _customers),
    do: ListPage.group_by_month(invoices, & &1.document_date)

  defp group_invoices(invoices, _, _customers), do: %{"All" => invoices}

  defp load_invoice_detail(socket, invoice_id) do
    tenant = socket.assigns.tenant

    with {:ok, invoice} <-
           Finance.get_canonical_invoice(invoice_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(invoice.id, tenant.id) do
      customer = load_customer(detail.payload["customer_id"], tenant.id, socket.assigns[:actor])

      metadata = detail.payload["metadata"] || %{}
      terms = metadata["terms"] || detail.payload["terms"]

      version_due_date =
        case detail.latest_version do
          %{effective_date: due_date} -> due_date
          _ -> nil
        end

      due_date =
        CanonicalUtils.to_date(detail.payload["due_at"]) || version_due_date ||
          invoice.effective_date

      line_items =
        invoice.id
        |> DocumentLineItems.load_for_detail(tenant.id, detail.payload)
        |> Views.detail_line_items()

      items_map = load_line_item_products(line_items, tenant.id, socket.assigns[:actor])

      dimensions = detail.payload["dimensions"] || %{}

      socket
      |> DocumentDetail.assign_detail(detail, :selected_invoice, invoice)
      |> assign(:page_title, "Invoice • #{invoice.document_number || truncate_id(invoice.id)}")
      |> assign(:invoice_customer, customer)
      |> assign(:invoice_due_date, due_date)
      |> assign(:invoice_terms, terms)
      |> assign(:invoice_line_items, line_items)
      |> assign(:invoice_items_map, items_map)
      |> assign(:invoice_dimensions, dimensions)
      |> assign(
        :invoice_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Invoices")
        |> assign(:selected_invoice, nil)
        |> assign(:invoice_due_date, nil)
    end
  end

  defp load_line_item_products(line_items, tenant_id, actor) do
    item_ids =
      line_items
      |> Enum.map(fn line ->
        line["product_id"] || get_in(line, ["metadata", "item_id"]) || line["item_id"]
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case item_ids do
      [] ->
        %{}

      ids ->
        Backfill.Resources.Finance.Item
        |> Ash.Query.filter(id in ^ids)
        |> Ash.read!(tenant: tenant_id, actor: actor)
        |> Map.new(fn item -> {item.id, item} end)
    end
  end
end

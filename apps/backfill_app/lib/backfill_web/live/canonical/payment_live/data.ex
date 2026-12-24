# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive.Data do
  @moduledoc """
  Data loading, filtering, sorting, and saved views for PaymentLive.

  All public functions accept a socket and return a socket (no tuple wrapping).
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  require Ash.Query

  alias Ash.Query
  alias Backfill.Contracts.Surface.PaymentProjectionData
  alias Backfill.Documents.ListPage
  alias Backfill.Domains.{Document, Finance, Ledger}
  alias Backfill.Finance.CashList
  alias Backfill.Finance.PaymentApplications
  alias Backfill.Inbound.Finance.PaymentWorkflow
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.ListPage.Pagination

  alias BackfillWeb.Canonical.PaymentLive.{Allocations, Invoices}

  # ============================================================================
  # Payment Loading
  # ============================================================================

  def export_query(socket) do
    Pagination.query(socket, :payments, &CashList.payments/4)
  end

  def load_payments(socket) do
    tenant = socket.assigns.tenant
    customer = Query.select(Backfill.Resources.Finance.Customer, [:id, :name, :source_id, :email])
    query = export_query(socket) |> Query.load(customer: customer)

    Pagination.load(
      socket,
      query,
      [payments: [], payment_rows: %{}, grouped_payments: nil],
      fn socket, payments ->
        grouped =
          if socket.assigns.group_by, do: group_payments(payments, socket.assigns.group_by)

        payment_rows = project_payment_rows(payments, tenant.id, socket.assigns[:actor])

        socket
        |> assign(:payments, payments)
        |> assign(:payment_rows, payment_rows)
        |> assign(:grouped_payments, grouped)
      end
    )
  end

  def load_payment_detail(socket, payment_id) do
    tenant = socket.assigns.tenant

    with {:ok, payment} <-
           Finance.get_canonical_payment(payment_id,
             load: [customer: Query.select(Backfill.Resources.Finance.Customer, [:name, :email])],
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <-
           DocumentDetail.load(payment.id, tenant.id, actor: socket.assigns[:actor]) do
      allocations =
        Allocations.load(payment, detail.payload, detail.related_documents,
          tenant: tenant.id,
          actor: socket.assigns[:actor]
        )

      opts = [reference_number: detail.payload["reference_number"]]

      socket
      |> DocumentDetail.assign_detail(detail, :selected_payment, payment)
      |> assign(:page_title, DocumentReference.title(payment, :payment, opts))
      |> assign(:payment_label, DocumentReference.label(payment, :payment, opts))
      |> assign(:payment_allocations, allocations)
      |> assign(
        :payment_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Payments")
        |> assign(:selected_payment, nil)
        |> assign(:payment_label, nil)
        |> assign(:payment_detail_calculation, nil)
    end
  end

  # ============================================================================
  # Filtering & Sorting
  # ============================================================================

  def group_payments(payments, "status") do
    Enum.group_by(payments, & &1.status)
  end

  def group_payments(payments, "payment_method") do
    Enum.group_by(payments, & &1.payment_method)
  end

  def group_payments(payments, "month"),
    do: ListPage.group_by_month(payments, &(&1.occurred_at || &1.inserted_at))

  def group_payments(payments, _), do: %{"All" => payments}

  defp project_payment_rows([], _tenant_id, _actor), do: %{}

  defp project_payment_rows(payments, tenant_id, actor) do
    payloads = latest_payment_payloads(payments, tenant_id, actor)
    ids = Enum.map(payments, & &1.id)

    settlements =
      Document.get_edges_by_type!(:settles,
        tenant: tenant_id,
        actor: actor,
        query: [filter: [source_document_id: [in: ids], target_document_type: "invoice"]]
      )
      |> Enum.group_by(& &1.source_document_id)

    Map.new(payments, fn payment ->
      row = project_payment_row(payment, tenant_id, actor, payloads)

      refs =
        PaymentApplications.references(
          payment,
          payloads[payment.id] || %{},
          settlements[payment.id] || []
        )

      {payment.id, Map.put(row, "unapplied_amount", PaymentApplications.unapplied(payment, refs))}
    end)
  end

  @doc false
  def project_payment_row(payment, _tenant_id, _actor, payloads) do
    PaymentProjectionData.list_row(payment, payload: Map.get(payloads, payment.id, %{}))
  end

  @doc "Load the same canonical payloads for payment pages and CSV batches."
  defdelegate latest_payment_payloads(payments, tenant_id, actor), to: CashList

  # ============================================================================
  # Form Data Loading
  # ============================================================================

  def load_deposit_account_options(socket) do
    options =
      AccountOptions.cash_account_options(socket.assigns.tenant.id, socket.assigns[:actor])

    assign(socket, :deposit_account_options, options)
  end

  def load_payment_dimensions(socket) do
    opts = [tenant: socket.assigns.tenant.id, actor: socket.assigns.actor]

    fields =
      Ledger.list_dimensions_required_for_scope!("payment", opts)
      |> Enum.sort_by(&{&1.sort_order, &1.label})
      |> Enum.map(fn definition ->
        {type, options} = dimension_input(definition, opts)
        %{key: definition.key, label: definition.label, type: type, options: options}
      end)

    assign(socket, :payment_dimensions, fields)
  end

  defp dimension_input(%{type: :enum, config: %{"use_value_set" => true}, id: id}, opts) do
    options =
      Ledger.list_active_dimension_values_for_definition!(id, opts)
      |> Enum.sort_by(&{&1.sort_order, &1.label})
      |> Enum.map(&{&1.label, &1.value})

    {"select", options}
  end

  defp dimension_input(%{type: :boolean}, _opts),
    do: {"select", [{"Yes", "true"}, {"No", "false"}]}

  defp dimension_input(%{type: :number}, _opts), do: {"number", []}
  defp dimension_input(_definition, _opts), do: {"text", []}

  def load_payment_for_edit(socket, payment_id) do
    case Finance.get_canonical_payment(payment_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, payment} ->
        latest_payload = latest_payment_payload(socket, payment)
        form_data = payment_form_data(payment, latest_payload)

        {allocations, allocation_ids, unresolved?} =
          edit_allocations(
            payment,
            latest_payload,
            socket.assigns.tenant.id,
            socket.assigns[:actor]
          )

        # Pending instructions have not reduced the invoice balance yet.
        applied = if payment.status == :completed, do: allocations, else: %{}
        customer_id = payment.customer_id || ""

        socket
        |> assign(:form, Phoenix.Component.to_form(form_data))
        |> assign(:selected_payment, payment)
        |> assign(:form_mode, :edit)
        |> assign(:selected_id, payment_id)
        |> assign(:selected_customer_id, customer_id)
        |> assign(:allocations, allocations)
        |> assign(:original_allocations, applied)
        |> assign(:allocation_ids, allocation_ids)
        |> assign(:unresolved_allocations?, unresolved?)
        |> assign(:explicit_invoice_id, nil)
        |> Invoices.load_page()
        |> assign(:deposit_account_id, payment.deposit_account_id)

      {:error, _} ->
        socket
        |> Phoenix.LiveView.put_flash(:error, "Payment not found")
        |> Phoenix.LiveView.push_navigate(to: "/payments")
    end
  end

  defp latest_payment_payload(socket, payment) do
    case Document.get_latest_document_version(payment.id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, version} -> version.payload || %{}
      {:error, _error} -> %{}
    end
  end

  defp payment_form_data(payment, latest_payload) do
    %{
      "amount" => payment.amount && Decimal.to_string(payment.amount),
      "currency" => payment.currency,
      "payment_method" => payment.payment_method,
      "occurred_at" =>
        payment.occurred_at && Date.to_iso8601(DateTime.to_date(payment.occurred_at)),
      "customer_id" => payment.customer_id,
      "dimensions" => latest_payload["dimensions"] || %{},
      "reference_number" =>
        latest_payload["reference_number"] ||
          get_in(payment.metadata || %{}, ["reference_number"])
    }
  end

  defp edit_allocations(payment, latest_payload, tenant_id, actor) do
    opts = [tenant: tenant_id, actor: actor]
    edges = Document.get_edges_from_document!(payment.id, %{edge_type: :settles}, opts)
    rows = Allocations.load(payment, latest_payload, edges, opts)

    resolved =
      for %{invoice: %{id: id}} = row <- rows,
          {:ok, amount} <- [Decimal.cast(row.amount)],
          Decimal.positive?(amount) and not Decimal.inf?(amount),
          do: {id, Decimal.to_string(amount), row.allocation_id}

    allocations = Map.new(resolved, fn {id, amount, _} -> {id, amount} end)
    allocation_ids = Map.new(resolved, fn {id, _, allocation_id} -> {id, allocation_id} end)

    {allocations, allocation_ids, map_size(allocations) != length(rows)}
  end

  # ============================================================================
  # Bulk Deposit Assignment Event Handlers
  # ============================================================================

  def handle_close_bulk_deposit_assignment(socket) do
    {:noreply,
     socket
     |> assign(:bulk_assigning_deposit_account, false)
     |> assign(:bulk_deposit_account_id, nil)}
  end

  def handle_save_bulk_deposit_assignment(socket) do
    deposit_account_id = socket.assigns.bulk_deposit_account_id
    selected_ids = socket.assigns.selected_ids
    tenant = socket.assigns.tenant

    if is_nil(deposit_account_id) or deposit_account_id == "" do
      {:noreply, put_flash(socket, :error, "Please select a deposit account")}
    else
      selected_set = MapSet.new(selected_ids)
      records = Enum.filter(socket.assigns.payments, &MapSet.member?(selected_set, &1.id))
      missing_count = MapSet.size(selected_set) - length(records)
      command_key = socket.assigns.payment_bulk_command_key

      provenance = [
        surface: :ui,
        action: :bulk_assign_deposit_account,
        idempotency_key: command_key,
        idempotency_scope: "payment:ui:bulk",
        correlation_id: command_key,
        executor_id: "BackfillWeb.Canonical.PaymentLive:bulk_assign_deposit_account"
      ]

      {success_count, failure_count} =
        case PaymentWorkflow.perform_bulk_action(
               tenant,
               records,
               :assign_deposit_account,
               deposit_account_id,
               actor: socket.assigns[:actor],
               actor_provenance: provenance
             ) do
          {:ok, summary} ->
            {summary.success_count, summary.failure_count + missing_count}

          {:error, _reason} ->
            {0, MapSet.size(selected_set)}
        end

      flash_message =
        cond do
          failure_count == 0 ->
            "Assigned deposit account to #{success_count} payment(s)"

          success_count == 0 ->
            "Failed to assign deposit account to all payments"

          true ->
            "Assigned to #{success_count} payment(s), #{failure_count} failed"
        end

      flash_type = if failure_count == 0, do: :info, else: :warning

      {:noreply,
       socket
       |> assign(:bulk_assigning_deposit_account, false)
       |> assign(:bulk_deposit_account_id, nil)
       |> assign(:payment_bulk_command_key, Ecto.UUID.generate())
       |> assign(:selected_ids, MapSet.new())
       |> load_payments()
       |> put_flash(flash_type, flash_message)}
    end
  end
end

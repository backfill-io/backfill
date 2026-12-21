# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BillPaymentLive do
  @moduledoc "List, review, record and void vendor bill payments."
  use BackfillWeb, :live_view

  alias Backfill.Domains.Procurement
  alias Backfill.Finance.PurchasingList
  alias Backfill.Inbound.Finance.BillPaymentWorkflow
  alias Backfill.Permissions
  alias BackfillWeb.Canonical.BillPaymentLive.Form, as: BillPaymentForm
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.ActivityHelpers
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Helpers.ListPage.State
  alias BackfillWeb.ListConfigs.BillPaymentListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.Form1099Field
  alias BackfillWeb.SettlementErrors

  import BackfillWeb.CoreComponents, only: [icon: 1, styled_select: 1]

  use BackfillWeb.ListPage,
    config_module: BillPaymentListConfig,
    resource_name: :payments,
    load_fn: :load_payments,
    push_url_fn: :push_url_params,
    select_fn: :select_payment,
    load_detail_fn: :load_payment_detail,
    clear_fn: :clear_selection,
    selected_record_key: :selected_payment,
    push_url_replace: true,
    contract: Backfill.Contracts.Surface.BillPayment,
    saved_views: {:bill_payments, "/bill-payments"}

  @impl true
  def mount(params, _session, socket) do
    form_command_key = Ecto.UUID.generate()

    socket =
      socket
      |> Mount.init_list_assigns(
        config_module: BillPaymentListConfig,
        resource_name: :payments,
        selected_record_key: :selected_payment
      )
      |> assign(:page_title, "Bill Payments")
      |> assign(:current_page, :bill_payments)
      |> assign(:payment_references, %{vendors: %{}, bills: %{}})
      |> assign(:journal_entries, [])
      |> assign(:activity_timeline, [])
      |> assign(:bills, [])
      |> assign(:vendor_filter, nil)
      |> assign(
        :form,
        to_form(
          BillPaymentForm.default_form_data(socket.assigns.selected_tenant.functional_currency)
        )
      )
      |> assign(:selected_bill, nil)
      |> assign(:bill_payment_form_command_key, form_command_key)
      |> assign(
        :bill_payment_form_command_token,
        DocumentFormHelpers.sign_form_command(
          socket.assigns,
          socket.assigns.selected_tenant.id,
          params["id"],
          form_command_key,
          :bill_payment_form_command
        )
      )
      |> assign(:submitting, false)

    socket = if connected?(socket), do: load_saved_views(socket), else: socket

    {:ok, socket, layout: false}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = __lp_ensure_list_loaded__(socket, params)

    socket =
      case socket.assigns.live_action do
        :index ->
          socket
          |> assign(:page_title, "Bill Payments")
          |> assign(:selected_id, nil)
          |> assign(:selected_payment, nil)
          |> assign(:payment_detail_calculation, nil)
          |> assign(:selected_bill, nil)

        :new ->
          socket = if connected?(socket), do: BillPaymentForm.load_bills(socket), else: socket

          socket
          |> assign(:selected_id, nil)
          |> assign(:selected_payment, nil)
          |> assign(:payment_detail_calculation, nil)
          |> BillPaymentForm.prepare_new(params["bill_id"])

        :show ->
          load_payment_detail(socket, params["id"])
      end

    {:noreply, socket}
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    visible_cols =
      Enum.filter(assigns.all_columns, fn col ->
        col.id in assigns.visible_columns
      end)

    assigns = assign(assigns, :visible_cols, visible_cols)

    ~H"""
    <Layouts.app {assigns}>
      <ListPageLayout.assistant_context type="bill_payment" id={@selected_payment && @selected_payment.id} />
      <ListPageLayout.list_page_layout
        title="Bill Payments"
        total_count={@total_count}
        selected_count={MapSet.size(@selected_ids)}
        actions={BillPaymentListConfig.bulk_actions()}
        show_detail={@live_action == :new or not is_nil(@selected_payment)}
        page={@page}
        total_pages={@total_pages}
        per_page={@per_page}
        record_name="payments"
      >
        <:primary_action>
          <.link
            navigate={~p"/bill-payments/new"}
            class="btn btn-primary btn-sm gap-2"
          >
            <.icon name="hero-plus" class="size-4" />
            <span class="hidden sm:inline">New Bill Payment</span>
          </.link>
        </:primary_action>

        <:toolbar>
          <ListPageLayout.list_toolbar
            config={BillPaymentListConfig}
            scope={:bill_payments}
            columns={@all_columns}
            visible_columns={@visible_columns}
            group_by={@group_by}
            sort_field={@sort_field}
            sort_dir={@sort_dir}
            saved_views={@saved_views}
            selected_view_id={@selected_view_id}
            show_save_modal={@show_save_modal}
          />
        </:toolbar>

        <:filters>
          <TableFilters.party_table_filters
            filters={@filters}
            filter_config={BillPaymentListConfig.filter_config()}
            party="vendor"
            value={@vendor_filter}
            party_source={{:vendor, @tenant.id, @actor}}
          />
        </:filters>

        <:table>
          <div
            id="payments-table-container"
            class="flex flex-1 min-h-0"
            phx-window-keydown="inbox_keydown"
          >
            <DataTable.data_table
              id="payments-table"
              records={group_records(@payments, @group_by)}
              columns={@visible_cols}
              selected_ids={@selected_ids}
              selected_id={@selected_id}
              sort_field={@sort_field}
              sort_dir={@sort_dir}
              group_by={@group_by}
              collapsed_groups={@collapsed_groups}
              show_detail={@live_action == :new or not is_nil(@selected_payment)}
              empty_icon="hero-banknotes"
              empty_title="No payments found"
              empty_subtitle="Try adjusting your filters or record a new payment"
            >
              <:row :let={payment}>
                <.payment_cells
                  payment={payment}
                  vendor={@payment_references.vendors[payment.vendor_id]}
                  bill={@payment_references.bills[payment.bill_id]}
                  visible_columns={@visible_columns}
                />
              </:row>
              <:group_header :let={%{group_key: group_key}}>
                <span>{format_group_label(@group_by, group_key, @payment_references)}</span>
              </:group_header>
            </DataTable.data_table>
          </div>
        </:table>

        <:detail>
          <%= if @live_action == :new do %>
            <DetailPane.detail_pane
              title="New Bill Payment"
              breadcrumbs={[{"Bill Payments", ~p"/bill-payments"}]}
              expanded={@detail_expanded}
              on_toggle_expand="toggle_detail_expand"
            >
              <.bill_payment_form
                form={@form}
                party_source={{:vendor, @tenant.id, @actor}}
                bills={@bills}
                selected_bill={@selected_bill}
                bill_payment_form_command_token={@bill_payment_form_command_token}
              />
              <:footer>
                <DetailPaneFooter.detail_pane_footer
                  form_id="bill-payment-form"
                  submitting={@submitting}
                  cancel_path={~p"/bill-payments"}
                  save_label="Record & View"
                  save_close_label="Record & Close"
                />
              </:footer>
            </DetailPane.detail_pane>
          <% end %>
          <DetailPane.detail_pane
            :if={@selected_payment}
            title={DocumentReference.label(@selected_payment, :bill_payment)}
            breadcrumbs={[{"Bill Payments", ~p"/bill-payments"}]}
            expanded={@detail_expanded}
            on_toggle_expand="toggle_detail_expand"
          >
            <div id="bill-payment-show" class="h-full">
              <RecordPage.record_page
                tenant={@tenant}
                record={@selected_payment}
                resource_type={:bill_payment}
                display_id={Formatting.format_currency(@selected_payment.amount, @selected_payment.currency)}
                status={@selected_payment.status}
                source={@selected_payment.source_system}
                active_tab={@active_tab}
                actor={@actor}
                journal_entries={@journal_entries}
                related_documents={@related_documents}
                activity_timeline={@activity_timeline}
              >
                <:header_subtitle>{vendor_name(@payment_vendor)}</:header_subtitle>
                <:core_actions>
                  <button
                    :if={can_void?(@actor, @tenant, @selected_payment)}
                    type="button"
                    id="void-bill-payment"
                    class="btn btn-sm btn-outline btn-error"
                    phx-click="void_bill_payment"
                    phx-value-id={@selected_payment.id}
                    phx-disable-with="Voiding…"
                    data-confirm="Void this bill payment? Any amounts it applied will be restored to the bills. The payment will remain in the history."
                  >
                    Void payment
                  </button>
                </:core_actions>
                <:overview_content>
                  <.overview_tab payment={@selected_payment} vendor={@payment_vendor} bill={@payment_bill} />
                </:overview_content>
                <:right_rail_core>
                  <TransactionTotalsPanel.transaction_totals_panel
                    id="bill-payment-detail-totals-panel"
                    title="Totals"
                    variant={:details}
                    calculation={@payment_detail_calculation}
                    currency={@selected_payment.currency}
                    fallback_totals={DocumentTotalsSource.rollup_totals(@selected_payment)}
                  />
                  <.payment_summary_panel payment={@selected_payment} />
                </:right_rail_core>
              </RecordPage.record_page>
            </div>
          </DetailPane.detail_pane>
        </:detail>
      </ListPageLayout.list_page_layout>

      <%= if @show_bulk_modal && @pending_bulk_action do %>
        <BulkActionModal.bulk_action_modal
          action={@pending_bulk_action}
          selected_records={@selected_records_for_modal}
          on_confirm="confirm_bulk_action"
          on_cancel="cancel_bulk_action"
          record_display_fn={&payment_display/1}
        />
      <% end %>
    </Layouts.app>
    """
  end

  attr(:form, :any, required: true)
  attr(:party_source, :any, required: true)
  attr(:bills, :list, default: [])
  attr(:selected_bill, :map, default: nil)
  attr(:bill_payment_form_command_token, :string, required: true)

  defp bill_payment_form(assigns) do
    ~H"""
    <div class="p-4">
      <.form
        for={@form}
        id="bill-payment-form"
        phx-change="validate"
        phx-submit="save"
        phx-auto-recover="recover"
        class="space-y-6"
      >
        <input
          type="hidden"
          name="_bill_payment_form_command"
          value={@bill_payment_form_command_token}
        />
        <TransactionTotalsPanel.totals_form_layout>
          <:main>
            <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
              <h3 class="text-sm font-medium text-base-content mb-4">Vendor</h3>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Vendor <span class="text-error">*</span>
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="vendor-select"
                  name="payment[vendor_id]"
                  value={@form[:vendor_id].value}
                  party_source={@party_source}
                  placeholder="Search vendors..."
                  on_select="vendor_selected"
                />
              </div>
            </div>

            <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
              <h3 class="text-sm font-medium text-base-content mb-4">Bill (Optional)</h3>
              <div class="space-y-4">
                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Link to Bill
                  </label>
                  <.live_component
                    module={SearchableSelect}
                    id="bill-select"
                    name="payment[bill_id]"
                    value={@form[:bill_id].value}
                    options={Enum.map(@bills, fn bill ->
                      %{
                        id: to_string(bill.id),
                        name:
                          "#{DocumentReference.label(bill, :vendor_bill)} - #{Formatting.format_currency(bill.total_amount, bill.currency)}",
                        secondary: to_string(bill.approval_status)
                      }
                    end)}
                    placeholder="Search bills or leave empty..."
                    on_select="bill_selected"
                  />
                </div>

                <%= if @selected_bill do %>
                  <div class="bg-base-300/50 rounded p-3 text-sm">
                    <div class="flex justify-between">
                      <span class="text-base-content/60">Bill Total:</span>
                      <span class="font-medium">
                        {Formatting.format_currency(@selected_bill.total_amount, @selected_bill.currency)}
                      </span>
                    </div>
                    <div class="mt-1 flex justify-between">
                      <span class="text-base-content/60">Status:</span>
                      <span>{@selected_bill.approval_status}</span>
                    </div>
                  </div>
                <% end %>
              </div>
            </div>

            <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
              <h3 class="text-sm font-medium text-base-content mb-4">Payment Details</h3>
              <div class="grid grid-cols-2 gap-4">
                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Amount <span class="text-error">*</span>
                  </label>
                  <input
                    type="number"
                    name="payment[amount]"
                    value={@form[:amount].value}
                    step="0.01"
                    min="0"
                    required
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Currency <span class="text-error">*</span>
                  </label>
                  <.styled_select
                    name="payment[currency]"
                    value={@form[:currency].value}
                    options={BackfillWeb.Live.Canonical.DocumentFormHelpers.currency_options(assigns, @form[:currency].value)}
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Payment Method
                  </label>
                  <.styled_select
                    name="payment[payment_method]"
                    value={@form[:payment_method].value}
                    options={[
                      {"Check", "check"},
                      {"ACH / Bank Transfer", "ach"},
                      {"Wire Transfer", "wire"},
                      {"Credit/Debit Card", "card"},
                      {"Cash", "cash"},
                      {"Other", "other"}
                    ]}
                    prompt="Select method..."
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Payment Date
                  </label>
                  <input
                    type="date"
                    name="payment[payment_date]"
                    value={@form[:payment_date].value}
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>

                <Form1099Field.select
                  id="payment-form-1099-type"
                  name="payment[form_1099_type]"
                  value={@form[:form_1099_type].value}
                />
              </div>
            </div>

          </:main>

          <:rail>
            <TransactionTotalsPanel.transaction_totals_panel
              id="bill-payment-form-totals-panel"
              title="Totals"
              variant={:form}
              currency={@form[:currency].value}
              fallback_totals={BillPaymentForm.draft_totals(@form)}
            />
          </:rail>
        </TransactionTotalsPanel.totals_form_layout>
      </.form>
    </div>
    """
  end

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Payment Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Vendor</dt>
            <dd class="font-medium">
              <.link :if={@vendor} navigate={~p"/vendors/#{@vendor.id}"} class="link link-primary">
                {vendor_name(@vendor)}
              </.link>
              <span :if={!@vendor}>Vendor unavailable</span>
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Payment Date</dt>
            <dd class="font-medium">{Formatting.format_date(@payment.payment_date)}</dd>
          </div>
          <div :if={@payment.bill_id}>
            <dt class="text-base-content/60">Bill</dt>
            <dd class="font-medium">
              <.link :if={@bill} navigate={~p"/vendor-bills/#{@bill.id}"} class="link link-primary">
                {DocumentReference.label(@bill, :vendor_bill)}
              </.link>
              <span :if={!@bill}>Bill unavailable</span>
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Payment Method</dt>
            <dd>{Formatting.format_payment_method(@payment.payment_method)}</dd>
          </div>
        </dl>
      </div>
    </div>
    """
  end

  defp payment_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{Formatting.format_source(@payment.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <span>{String.capitalize(to_string(@payment.status))}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{Formatting.format_datetime(@payment.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{Formatting.format_datetime(@payment.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end

  attr(:payment, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:bill, :map)
  attr(:vendor, :map)

  defp payment_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(amount)}>
      <.payment_cell payment={@payment} column={col_id} vendor={@vendor} bill={@bill} />
    </DataTable.cells>
    """
  end

  attr(:payment, :map, required: true)
  attr(:column, :string, required: true)
  attr(:bill, :map)
  attr(:vendor, :map)

  defp payment_cell(%{column: "payment_date"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{Formatting.format_date(@payment.payment_date)}</span>
    """
  end

  defp payment_cell(%{column: column} = assigns)
       when column in ["payment_id", "payment_number"] do
    ~H"""
    <span class="font-medium text-base-content">{payment_label(@payment, @bill)}</span>
    """
  end

  defp payment_cell(%{column: "vendor"} = assigns) do
    ~H"""
    <span>{vendor_name(@vendor)}</span>
    """
  end

  defp payment_cell(%{column: "bill_id"} = assigns) do
    ~H"""
    <span>{if @bill, do: DocumentReference.label(@bill, :vendor_bill), else: "—"}</span>
    """
  end

  defp payment_cell(%{column: "amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">{Formatting.format_currency(@payment.amount, @payment.currency)}</span>
    """
  end

  defp payment_cell(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@payment.currency}</span>
    """
  end

  defp payment_cell(%{column: "payment_method"} = assigns) do
    ~H"""
    <span>{Formatting.format_payment_method(@payment.payment_method)}</span>
    """
  end

  defp payment_cell(%{column: "payment_method_type"} = assigns) do
    ~H"""
    <span>{@payment.payment_method_type || "—"}</span>
    """
  end

  defp payment_cell(%{column: "status"} = assigns) do
    ~H"""
    <span class="badge badge-sm badge-ghost">{@payment.status || "completed"}</span>
    """
  end

  defp payment_cell(%{column: "approval_status"} = assigns) do
    ~H"""
    <span class="badge badge-sm badge-ghost">{@payment.approval_status || "—"}</span>
    """
  end

  defp payment_cell(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{Formatting.format_source(@payment.source_system)}</span>
    """
  end

  defp payment_cell(assigns) do
    ~H"""
    <span>—</span>
    """
  end

  # ============================================================================
  # Event Handlers — shared delegates
  # ============================================================================

  @impl true
  def handle_event("void_bill_payment", %{"id" => id}, socket) do
    %{selected_payment: payment, tenant: tenant, actor: actor} = socket.assigns

    if match?(%{id: ^id}, payment) and can_void?(actor, tenant, payment) do
      {:noreply, void_payment(socket, tenant, actor, payment)}
    else
      {:noreply, put_flash(socket, :error, "This bill payment cannot be voided.")}
    end
  end

  @impl true
  def handle_event("validate", %{"payment" => _params} = params, socket) do
    BillPaymentForm.handle_validate(params, socket)
  end

  @impl true
  def handle_event("save", %{"payment" => _params} = params, socket) do
    BillPaymentForm.handle_save(params, socket)
  end

  @impl true
  def handle_event("recover", params, socket),
    do:
      DocumentFormHelpers.recover_form(
        socket,
        params,
        :bill_payment_form_command,
        &BillPaymentForm.handle_validate/2
      )

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) when tab in ["activity", "versions"],
    do: ActivityHelpers.open_activity(socket, "bill_payment", socket.assigns.selected_payment.id)

  @impl true
  def handle_event("filter_change", params, socket),
    do:
      Events.apply_filters(socket, params, @filter_spec, &push_url_params/1,
        reset: [selected_id: nil, selected_payment: nil]
      )

  @impl true
  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1, vendor_filter: nil)

  # ============================================================================
  # Handle Info (from LiveComponents)
  # ============================================================================

  @impl true
  def handle_info({"filter_vendor_selected", %{id: id}}, socket),
    do: Events.select_party_filter(socket, :vendor_filter, id, &push_url_params/1)

  @impl true
  def handle_info({"vendor_selected", payload}, socket) do
    BillPaymentForm.handle_vendor_selected(payload, socket)
  end

  @impl true
  def handle_info({"bill_selected", payload}, socket) do
    BillPaymentForm.handle_bill_selected(payload, socket)
  end

  # ============================================================================
  # Data Loading
  # ============================================================================

  defp build_export_query(socket) do
    Pagination.query(socket, :bill_payments, &PurchasingList.bill_payments/4)
  end

  defp load_payments(socket) do
    empty = [payments: [], payment_references: %{vendors: %{}, bills: %{}}]

    Pagination.load(socket, build_export_query(socket), empty, fn socket, payments ->
      refs =
        PurchasingList.bill_payment_references(
          payments,
          socket.assigns.tenant.id,
          socket.assigns.actor
        )

      assign(socket, payments: payments, payment_references: refs)
    end)
  end

  defp load_payment_detail(socket, payment_id) do
    tenant = socket.assigns.tenant

    with {:ok, payment} <-
           Procurement.get_canonical_bill_payment(payment_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(payment.id, tenant.id, actor: socket.assigns.actor) do
      refs =
        if Enum.any?(
             socket.assigns.payments,
             &(&1.id == payment.id and &1.updated_at == payment.updated_at)
           ) do
          socket.assigns.payment_references
        else
          PurchasingList.bill_payment_references([payment], tenant.id, socket.assigns.actor)
        end

      socket
      |> DocumentDetail.assign_detail(detail, :selected_payment, payment)
      |> assign(:selected_id, payment.id)
      |> assign(:payment_vendor, refs.vendors[payment.vendor_id])
      |> assign(:payment_bill, refs.bills[payment.bill_id])
      |> assign(:page_title, DocumentReference.title(payment, :bill_payment))
      |> assign(
        :payment_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> put_flash(:error, "Bill payment not found.")
        |> assign(:page_title, "Bill Payments")
        |> assign(:selected_id, nil)
        |> assign(:selected_payment, nil)
        |> assign(:payment_detail_calculation, nil)
    end
  end

  defp group_records(records, nil), do: records

  defp group_records(records, "vendor") do
    Enum.group_by(records, fn r -> r.vendor_id || "Unknown" end)
  end

  defp group_records(records, "payment_method") do
    Enum.group_by(records, fn r -> r.payment_method || "Unknown" end)
  end

  defp group_records(records, _), do: records

  # ============================================================================
  # Helper Functions
  # ============================================================================

  defp can_void?(actor, tenant, payment) do
    payment.status in [:completed, :pending] and payment.approval_status != :void and
      Permissions.permitted_in_tenant?(actor, tenant.id, "finance:write")
  end

  defp void_payment(socket, tenant, actor, payment) do
    command_key = "void:#{payment.id}:#{payment.updated_at}"

    provenance =
      DocumentFormHelpers.command_provenance(
        :void,
        payment.id,
        command_key,
        "bill_payment:ui:void",
        "BackfillWeb.Canonical.BillPaymentLive:void"
      )

    with {:ok, current} <-
           Procurement.get_canonical_bill_payment(payment.id, tenant: tenant.id, actor: actor),
         true <- current.updated_at == payment.updated_at and can_void?(actor, tenant, current),
         {:ok, _voided} <-
           BillPaymentWorkflow.delete(tenant, current, :void,
             actor: actor,
             actor_provenance: provenance,
             quarantine?: false
           ) do
      socket
      |> refresh_payment(payment.id)
      |> put_flash(:success, "Bill payment voided.")
    else
      false ->
        socket
        |> refresh_payment(payment.id)
        |> put_flash(:error, "This payment changed. Review it before trying again.")

      {:error, reason} ->
        put_flash(socket, :error, void_error(reason))
    end
  end

  defp refresh_payment(socket, id) do
    socket
    |> State.reload(&load_payments/1, :payments)
    |> load_payment_detail(id)
  end

  defp void_error(reason)
       when reason in [:resource_head_missing, :resource_head_integrity_invalid],
       do: "This payment's history could not be verified. No balances were changed."

  defp void_error(reason),
    do:
      SettlementErrors.message(reason, "Could not void this bill payment. Refresh and try again.")

  defp execute_bulk_action(socket, _action, _records), do: socket

  defp payment_label(payment, nil), do: payment_display(payment)

  defp payment_label(payment, bill) do
    DocumentReference.reference(payment) ||
      "Payment for #{DocumentReference.label(bill, :vendor_bill)}"
  end

  defp payment_display(payment), do: DocumentReference.label(payment, :bill_payment)

  defp vendor_name(%{name: name}) when name not in [nil, ""], do: name
  defp vendor_name(_), do: "Vendor unavailable"

  defp format_group_label("vendor", key, refs), do: vendor_name(refs.vendors[key])
  defp format_group_label("payment_method", key, _refs), do: Formatting.format_payment_method(key)
  defp format_group_label(_, key, _refs), do: key || "Unknown"
end

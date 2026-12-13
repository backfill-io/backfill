# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.BillPaymentLive do
  @moduledoc """
  LiveView for bill payment management.

  Features:
  - Index view: Full-width data table with sortable columns, bulk actions, grouping
  - Show view: Detailed payment view (full-page RecordPage)
  """
  use BackfillWeb, :live_view

  require Ash.Query

  alias Backfill.Domains.Procurement
  alias Backfill.Finance.PurchasingList
  alias BackfillWeb.Canonical.BillPaymentLive.Form, as: BillPaymentForm
  alias BackfillWeb.Components.ActivityTab
  alias BackfillWeb.Components.JournalEntriesTab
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
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Helpers.ListPage.UrlState
  alias BackfillWeb.ListConfigs.BillPaymentListConfig
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers

  import BackfillWeb.CoreComponents, only: [icon: 1, styled_select: 1]

  @filter_spec [
    status: "status",
    source: "source",
    date_from: {"from", :date},
    date_to: {"to", :date}
  ]

  use BackfillWeb.ListPage,
    id_filters: [vendor_id: :vendor_filter],
    config_module: BillPaymentListConfig,
    resource_name: :payments,
    load_fn: :load_payments,
    push_url_fn: :push_url_params,
    select_fn: :select_payment,
    clear_fn: :clear_selection,
    selected_record_key: :selected_payment,
    contract: Backfill.Contracts.Surface.BillPayment,
    saved_views: %{
      scope: :bill_payments,
      base_path: "/bill-payments",
      url_keys: %{"vendor_filter" => "vendor_id"},
      filter_keys: %{
        "vendor_id" => {:assign, :vendor_filter},
        "status" => :status,
        "source" => :source,
        "from" => :date_from,
        "to" => :date_to
      }
    }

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

    socket =
      if connected?(socket) do
        socket
        |> BillPaymentForm.load_bills()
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
        :index ->
          socket
          |> assign(:selected_id, nil)
          |> assign(:selected_payment, nil)
          |> assign(:payment_detail_calculation, nil)
          |> assign(:selected_bill, nil)

        :new ->
          socket
          |> assign(:selected_id, nil)
          |> assign(:selected_payment, nil)
          |> assign(:payment_detail_calculation, nil)
          |> BillPaymentForm.prepare_new(params["bill_id"])

        :show ->
          payment_id = params["id"]
          load_payment_detail(socket, payment_id)
      end

    {:noreply, socket}
  end

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(%{live_action: action} = assigns) when action in [:index, :new] do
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
        show_detail={@live_action == :new}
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
              selected_id=""
              sort_field={@sort_field}
              sort_dir={@sort_dir}
              group_by={@group_by}
              collapsed_groups={@collapsed_groups}
              show_detail={@live_action == :new}
              row_click_event="select_payment"
              empty_icon="hero-banknotes"
              empty_title="No payments found"
              empty_subtitle="Try adjusting your filters or record a new payment"
            >
              <:row :let={payment}>
                <.payment_cells payment={payment} visible_columns={@visible_columns} />
              </:row>
              <:group_header :let={%{group_key: group_key}}>
                <span>{format_group_label(@group_by, group_key)}</span>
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

  def render(%{live_action: :show} = assigns) do
    ~H"""
    <Layouts.app {assigns}>
      <ListPageLayout.assistant_context type="bill_payment" id={@selected_payment && @selected_payment.id} />
      <%= if @selected_payment do %>
        <div class="h-full flex flex-col">
          <div class="px-6 pt-4">
            <RecordPage.back_link to={~p"/bill-payments"} label="Back to Payments" />
          </div>

          <div class="flex-1 min-h-0">
            <RecordPage.record_page
              tenant={@tenant}
              record={@selected_payment}
              resource_type={:bill_payment}
              display_id={Formatting.truncate_id(@selected_payment.id)}
              status={@selected_payment.status || "completed"}
              source={@selected_payment.source_system}
              active_tab={@active_tab}
            actor={@actor}
            >
              <:header_subtitle>
                Vendor: {@selected_payment.vendor_id}
              </:header_subtitle>

              <:overview_content>
                <.overview_tab payment={@selected_payment} />
              </:overview_content>


              <:ledger_content>
                <JournalEntriesTab.render entries={@journal_entries} />
              </:ledger_content>

              <:activity_content>
                <.live_component module={ActivityTab} id="activity-tab" timeline={@activity_timeline} tenant={@tenant} actor={@actor} />
              </:activity_content>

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
        </div>
      <% else %>
        <div class="flex items-center justify-center h-full">
          <div class="text-center">
            <p class="text-base-content/60">Payment not found</p>
            <.link navigate={~p"/bill-payments"} class="mt-4 text-primary hover:underline">
              Back to Payments
            </.link>
          </div>
        </div>
      <% end %>
    </Layouts.app>
    """
  end

  # ============================================================================
  # Show View Components
  # ============================================================================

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
                          "#{bill.document_number || Formatting.truncate_id(bill.id)} - #{Formatting.format_currency(bill.total_amount, bill.currency)}",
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
            <dd class="font-medium">{@payment.vendor_id}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Payment Date</dt>
            <dd class="font-medium">{Formatting.format_date(@payment.payment_date)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Bill</dt>
            <dd class="font-medium">{@payment.bill_id || "—"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Payment Method</dt>
            <dd>{@payment.payment_method || "—"}</dd>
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
          <span>{@payment.source_system}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <span>{@payment.status || "completed"}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{Formatting.format_datetime(@payment.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{Formatting.format_datetime(@payment.updated_at)}</span>
        </div>
        <%= if @payment.bill_id do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Linked Bill</span>
            <.link
              navigate={~p"/vendor-bills/#{@payment.bill_id}"}
              class="text-primary hover:underline"
            >
              View Bill
            </.link>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  attr(:payment, :map, required: true)
  attr(:visible_columns, :list, required: true)

  defp payment_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(amount)}>
        <.payment_cell payment={@payment} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:payment, :map, required: true)
  attr(:column, :string, required: true)

  defp payment_cell(%{column: "payment_date"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{Formatting.format_date(@payment.payment_date)}</span>
    """
  end

  defp payment_cell(%{column: "payment_id"} = assigns) do
    ~H"""
    <span class="font-medium text-base-content">{@payment.source_id || Formatting.truncate_id(@payment.id)}</span>
    """
  end

  defp payment_cell(%{column: "payment_number"} = assigns) do
    ~H"""
    <span>{@payment.payment_number || @payment.source_id || Formatting.truncate_id(@payment.id)}</span>
    """
  end

  defp payment_cell(%{column: "vendor"} = assigns) do
    ~H"""
    <span>{@payment.vendor_id || "—"}</span>
    """
  end

  defp payment_cell(%{column: "bill_id"} = assigns) do
    ~H"""
    <span class="text-base-content/50">{Formatting.truncate_id(@payment.bill_id)}</span>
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
    <span>{@payment.payment_method || "—"}</span>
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
  def handle_event("select_payment", %{"id" => id}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/bill-payments/#{id}")}
  end

  @impl true
  def handle_event("close_detail", _params, socket) do
    {:noreply, push_navigate(socket, to: ~p"/bill-payments")}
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
    do: Events.reset_filters(socket, [], &push_url_params/1, vendor_filter: nil)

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
    Pagination.query(socket, &PurchasingList.bill_payments/4,
      vendor_id: socket.assigns[:vendor_filter]
    )
  end

  defp load_payments(socket) do
    Pagination.load(socket, build_export_query(socket), :payments)
  end

  defp load_payment_detail(socket, payment_id) do
    tenant = socket.assigns.tenant

    with {:ok, payment} <-
           Procurement.get_canonical_bill_payment(payment_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(payment.id, tenant.id, actor: socket.assigns.actor) do
      socket
      |> DocumentDetail.assign_detail(detail, :selected_payment, payment)
      |> assign(
        :page_title,
        "Bill Payment • #{payment.source_id || Formatting.truncate_id(payment.id)}"
      )
      |> assign(
        :payment_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Bill Payments")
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
  # URL State Management
  # ============================================================================

  defp push_url_params(socket) do
    params =
      UrlState.build_list_params(socket, BillPaymentListConfig, @filter_spec)
      |> Backfill.MapUtils.maybe_put("vendor_id", socket.assigns[:vendor_filter])

    path = ~p"/bill-payments?#{params}"
    push_patch(socket, to: path, replace: true)
  end

  # ============================================================================
  # Helper Functions
  # ============================================================================

  defp select_payment(socket, id) do
    push_navigate(socket, to: ~p"/bill-payments/#{id}")
  end

  defp clear_selection(socket) do
    assign(socket, :selected_ids, MapSet.new())
  end

  defp execute_bulk_action(socket, _action, _records), do: socket

  defp payment_display(payment) do
    Formatting.truncate_id(payment.id)
  end

  defp format_group_label("vendor", key), do: key
  defp format_group_label("payment_method", key), do: key
  defp format_group_label(_, key), do: key || "Unknown"
end

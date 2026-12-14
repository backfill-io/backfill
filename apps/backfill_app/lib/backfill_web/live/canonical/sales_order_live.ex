# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesOrderLive do
  @moduledoc """
  LiveView for sales order list and detail access.
  """
  use BackfillWeb, :live_view

  alias BackfillWeb.Live.Canonical.DocumentEditor
  import DocumentEditor, only: [is_line_editor_event: 1]

  require Ash.Query

  alias Ash.Query
  alias Backfill.Contracts.ProjectionSupport
  alias Backfill.Documents.ListFilters
  alias Backfill.Resources.Finance.SalesOrder
  alias BackfillWeb.Canonical.SalesOrderLive.Form, as: SalesOrderForm
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.LineItemsColumns
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Components.LineItemsGrid
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.SearchableSelect
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.Helpers.ListPage.Events
  alias BackfillWeb.Helpers.ListPage.Mount
  alias BackfillWeb.ListConfigs.SalesOrderListConfig
  alias BackfillWeb.Live.Canonical.{DocumentFormTotals, DocumentLineItems}

  import BackfillWeb.CoreComponents, only: [icon: 1, input: 1, styled_select: 1]

  use BackfillWeb.ListPage,
    config_module: SalesOrderListConfig,
    resource_name: :sales_orders,
    load_fn: :load_sales_orders,
    push_url_fn: :push_url_params,
    select_fn: :select_sales_order,
    clear_fn: :clear_selection,
    load_detail_fn: :load_sales_order_detail,
    selected_record_key: :sales_order,
    saved_views: {:sales_orders, "/sales-orders"}

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> Mount.init_list_assigns(
        config_module: SalesOrderListConfig,
        resource_name: :sales_orders,
        selected_record_key: :sales_order
      )
      |> assign(:current_page, :sales_orders)
      |> assign(:saved_views, [])
      |> assign(
        :form,
        to_form(
          SalesOrderForm.default_form_data(socket.assigns.selected_tenant.functional_currency)
        )
      )
      |> assign(:items, [])
      |> assign(:line_items, [LineItemsEditor.initial_line_item()])
      |> assign(:sales_order_line_items, [])
      |> assign(:line_visible_columns, LineItemsColumns.default_visible(:sales_order))
      |> assign(:line_column_picker_open, false)
      |> assign(:submitting, false)
      |> DocumentFormTotals.assign_defaults()

    socket =
      if connected?(socket) do
        socket
        |> load_items()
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
        action when action in [:show, :edit] ->
          sales_order_id = params["id"]

          socket
          |> assign(:selected_id, sales_order_id)
          |> load_sales_order_detail(sales_order_id)

        :new ->
          socket
          |> assign(:selected_id, nil)
          |> assign(:sales_order, nil)
          |> SalesOrderForm.prepare_new()

        :index ->
          socket
          |> assign(:selected_id, nil)
          |> assign(:sales_order, nil)
      end

    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    visible_cols =
      Enum.filter(assigns.all_columns, fn col ->
        col.id in assigns.visible_columns
      end)

    show_detail = assigns.live_action == :new or assigns.sales_order != nil

    assigns =
      assigns
      |> assign(:visible_cols, visible_cols)
      |> assign(:show_detail, show_detail)
      |> assign(:can_edit, SalesOrderForm.editable?(assigns.sales_order, assigns.actor))

    ~H"""
    <Layouts.app {assigns}>
      <div
        id="assistant-page-context"
        phx-hook="AssistantContext"
        data-assistant-context
        data-type="sales_order"
        data-id={(@sales_order && @sales_order.id) || ""}
      >
      </div>
      <ListPageLayout.list_page_layout
        title="Sales Orders"
        total_count={@total_count}
        selected_count={MapSet.size(@selected_ids)}
        show_detail={@show_detail}
        page={@page}
        total_pages={@total_pages}
        per_page={@per_page}
        record_name="sales orders"
      >
        <:primary_action>
          <.link navigate={~p"/sales-orders/new"} class="btn btn-primary btn-sm gap-2">
            <.icon name="hero-plus" class="size-4" />
            <span class="hidden sm:inline">New Sales Order</span>
          </.link>
        </:primary_action>

        <:toolbar>
          <ListPageLayout.list_toolbar
            config={SalesOrderListConfig}
            scope={:sales_orders}
            columns={@all_columns}
            visible_columns={@visible_columns}
            group_by={@group_by}
            sort_field={@sort_field}
            sort_dir={@sort_dir}
            saved_views={@saved_views}
            selected_view_id={@selected_view_id}
            show_save_modal={@show_save_modal}
            export={false}
          />
        </:toolbar>

        <:filters>
          <TableFilters.table_filters
            filters={@filters}
            filter_config={SalesOrderListConfig.filter_config()}
          />
        </:filters>

        <:table>
          <div
            id="sales-orders-table-container"
            class="flex flex-1 min-h-0"
            phx-window-keydown="inbox_keydown"
          >
            <DataTable.data_table
              id="sales-orders-table"
              records={group_records(@sales_orders, @group_by)}
              columns={@visible_cols}
              selected_ids={@selected_ids}
              selected_id={@selected_id}
              sort_field={@sort_field}
              sort_dir={@sort_dir}
              group_by={@group_by}
              collapsed_groups={@collapsed_groups}
              show_detail={@show_detail}
              row_click_event="select_record"
              empty_icon="hero-clipboard-document-list"
              empty_title="No sales orders found"
              empty_subtitle="Sales orders will appear here when created or imported"
            >
              <:row :let={sales_order}>
                <.sales_order_cells sales_order={sales_order} visible_columns={@visible_columns} />
              </:row>
              <:group_header :let={%{group_key: group_key}}>
                <span>{group_key || "Ungrouped"}</span>
              </:group_header>
            </DataTable.data_table>
          </div>
        </:table>

        <:detail>
          <%= if @live_action == :new do %>
            <DetailPane.detail_pane
              id="sales-order-detail-pane"
              title="New Sales Order"
              breadcrumbs={[{"Sales Orders", ~p"/sales-orders"}]}
              expanded={@detail_expanded}
              on_toggle_expand="toggle_detail_expand"
            >
              <.sales_order_form
                form={@form}
                party_source={{:customer, @tenant.id, @actor}}
                line_items={@line_items}
                items={@items}
                line_visible_columns={@line_visible_columns}
                line_column_picker_open={@line_column_picker_open}
              />
              <:footer>
                <DetailPaneFooter.detail_pane_footer
                  form_id="sales-order-form"
                  submitting={@submitting}
                  cancel_path={~p"/sales-orders"}
                  save_label="Create & View"
                  save_close_label="Create & Close"
                />
              </:footer>
            </DetailPane.detail_pane>
          <% else %>
            <%= if @sales_order do %>
              <DetailPane.detail_pane
                id="sales-order-detail-pane"
                title={@sales_order.document_number || @sales_order.source_id}
                breadcrumbs={[{"Sales Orders", ~p"/sales-orders"}]}
                expanded={@detail_expanded}
                on_toggle_expand="toggle_detail_expand"
              >
                <RecordPage.record_page
                  tenant={@tenant}
                  record={@sales_order}
                  resource_type={:sales_order}
                  display_id={@sales_order.document_number || @sales_order.source_id}
                  status={ProjectionSupport.stringify_status(@sales_order.status)}
                  source={@sales_order.source_system}
                  active_tab={@active_tab}
                  actor={@actor}
                  show_right_rail={false}
                >
                  <:core_actions>
                    <.link
                      :if={@can_edit and @live_action == :show}
                      navigate={~p"/sales-orders/#{@sales_order.id}/edit"}
                      class="btn btn-ghost btn-sm gap-1"
                    >
                      <.icon name="hero-pencil-square" class="size-4" /> Edit draft
                    </.link>
                  </:core_actions>
                  <:overview_content>
                    <.draft_form :if={@can_edit and @live_action == :edit} order={@sales_order} />
                    <.sales_order_overview
                      sales_order={@sales_order}
                      line_items={@sales_order_line_items}
                    />
                  </:overview_content>
                </RecordPage.record_page>
              </DetailPane.detail_pane>
            <% end %>
          <% end %>
        </:detail>
      </ListPageLayout.list_page_layout>
    </Layouts.app>
    """
  end

  attr(:form, :any, required: true)
  attr(:party_source, :any, required: true)
  attr(:line_items, :list, default: [])
  attr(:items, :list, default: [])
  attr(:line_visible_columns, :list, required: true)
  attr(:line_column_picker_open, :boolean, default: false)

  defp sales_order_form(assigns) do
    ~H"""
    <div class="p-4">
      <.form
        for={@form}
        id="sales-order-form"
        phx-change="validate"
        phx-submit="save"
        class="space-y-6"
      >
        <TransactionTotalsPanel.totals_form_layout>
          <:main>
            <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
              <h3 class="text-sm font-medium text-base-content mb-4">Customer</h3>
              <div>
                <label class="block text-sm font-medium text-base-content/70 mb-1">
                  Customer
                </label>
                <.live_component
                  module={SearchableSelect}
                  id="sales-order-customer-select"
                  name="sales_order[customer_id]"
                  value={@form[:customer_id].value}
                  party_source={@party_source}
                  placeholder="Search customers..."
                  on_select="customer_selected"
                />
              </div>
            </div>

            <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
              <h3 class="text-sm font-medium text-base-content mb-4">Sales Order Details</h3>
              <div class="grid grid-cols-2 gap-4">
                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Document Number
                  </label>
                  <input
                    type="text"
                    name="sales_order[document_number]"
                    value={@form[:document_number].value}
                    placeholder="SO-1001"
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Status
                  </label>
                  <.styled_select
                    name="sales_order[status]"
                    value={@form[:status].value}
                    options={[
                      {"Draft", "draft"},
                      {"Open", "open"},
                      {"Closed", "closed"},
                      {"Void", "void"}
                    ]}
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Currency
                  </label>
                  <.styled_select
                    name="sales_order[currency]"
                    value={@form[:currency].value}
                    options={
                      BackfillWeb.Live.Canonical.DocumentFormHelpers.currency_options(
                        assigns,
                        @form[:currency].value
                      )
                    }
                  />
                </div>

                <div>
                  <label class="block text-sm font-medium text-base-content/70 mb-1">
                    Issued Date
                  </label>
                  <input
                    type="date"
                    name="sales_order[issued_at]"
                    value={@form[:issued_at].value}
                    class="w-full px-3 py-2 text-sm border border-neutral rounded-lg bg-base-100 focus:ring-2 focus:ring-primary"
                  />
                </div>
              </div>
            </div>

            <LineItemsGrid.grid
              id="sales-order-line-items-grid"
              line_items={@line_items}
              columns={LineItemsColumns.sales_order_columns(items: @items)}
              visible_columns={@line_visible_columns}
              currency={@form[:currency].value}
              field_prefix="lines"
              picker_open={@line_column_picker_open}
              toggle_column_event="toggle_line_column"
              toggle_column_picker_event="toggle_line_column_picker"
              close_column_picker_event="close_line_column_picker"
            />
          </:main>

          <:rail>
            <TransactionTotalsPanel.transaction_totals_panel
              id="sales-order-form-totals-panel"
              title="Totals"
              variant={:form}
              currency={@form[:currency].value}
              line_items={@line_items}
            />
          </:rail>
        </TransactionTotalsPanel.totals_form_layout>
      </.form>
    </div>
    """
  end

  attr(:order, :map, required: true)

  defp draft_form(assigns) do
    ~H"""
    <.form
      for={%{}}
      id="sales-order-draft"
      phx-submit="save_draft"
      class="mb-6 rounded-lg border border-neutral p-4"
    >
      <h3 class="mb-3 text-sm font-medium">Edit draft</h3>
      <.input
        name="sales_order[document_number]"
        label="Document number"
        value={@order.document_number}
      />
      <.input
        type="date"
        name="sales_order[issued_at]"
        label="Issue date"
        required={not is_nil(@order.issued_at)}
        value={@order.issued_at && DateTime.to_date(@order.issued_at)}
      />
      <div class="mt-4 flex justify-end gap-2">
        <.link navigate={~p"/sales-orders/#{@order.id}"} class="btn btn-ghost btn-sm">Cancel</.link>
        <button type="submit" class="btn btn-primary btn-sm" phx-disable-with="Saving…">
          Save changes
        </button>
      </div>
    </.form>
    """
  end

  attr(:sales_order, :map, required: true)
  attr(:line_items, :list, default: [])

  defp sales_order_overview(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-3">Overview</h3>
        <dl class="grid grid-cols-2 gap-3 text-sm">
          <div>
            <dt class="text-base-content/50">Customer</dt>
            <dd class="text-base-content">{customer_name(@sales_order)}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Date</dt>
            <dd class="text-base-content">{Formatting.format_date(@sales_order.issued_at)}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Currency</dt>
            <dd class="text-base-content">{@sales_order.currency}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Sales Order ID</dt>
            <dd class="text-base-content truncate" title={@sales_order.source_id}>
              {@sales_order.source_id}
            </dd>
          </div>
          <div>
            <dt class="text-base-content/50">Source</dt>
            <dd class="text-base-content">{@sales_order.source_system}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Created</dt>
            <dd class="text-base-content">{Formatting.format_datetime(@sales_order.inserted_at)}</dd>
          </div>
        </dl>
      </div>

      <%= if @sales_order.metadata not in [nil, %{}] do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-3">Metadata</h3>
          <pre class="text-xs text-base-content/80 whitespace-pre-wrap break-all">{Jason.encode!(@sales_order.metadata, pretty: true)}</pre>
        </div>
      <% end %>

      <DocumentTable.line_items lines={@line_items} currency={@sales_order.currency} />
    </div>
    """
  end

  attr(:sales_order, :map, required: true)
  attr(:visible_columns, :list, required: true)

  defp sales_order_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(total_amount)}>
        <.sales_order_cell sales_order={@sales_order} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:sales_order, :map, required: true)
  attr(:column, :string, required: true)

  defp sales_order_cell(%{column: "id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@sales_order.id}</span>
    """
  end

  defp sales_order_cell(%{column: "issued_at"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{Formatting.format_date(@sales_order.issued_at)}</span>
    """
  end

  defp sales_order_cell(%{column: "document_number"} = assigns) do
    ~H"""
    <span class="font-medium text-base-content">{@sales_order.document_number || "—"}</span>
    """
  end

  defp sales_order_cell(%{column: "customer"} = assigns) do
    ~H"""
    <span>{customer_name(@sales_order)}</span>
    """
  end

  defp sales_order_cell(%{column: "total_amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">
      {Formatting.format_currency(@sales_order.total_amount, @sales_order.currency)}
    </span>
    """
  end

  defp sales_order_cell(%{column: "status"} = assigns) do
    ~H"""
    <span class="badge badge-sm badge-ghost">{display_status(@sales_order.status)}</span>
    """
  end

  defp sales_order_cell(%{column: "approval_status"} = assigns) do
    ~H"""
    <span class="badge badge-sm badge-ghost">{display_status(@sales_order.approval_status)}</span>
    """
  end

  defp sales_order_cell(%{column: "currency"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{@sales_order.currency}</span>
    """
  end

  defp sales_order_cell(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{@sales_order.source_system}</span>
    """
  end

  defp sales_order_cell(%{column: "sales_order_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">
      {Map.get(@sales_order, :sales_order_id) || @sales_order.source_id || "—"}
    </span>
    """
  end

  defp sales_order_cell(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-base-content/60">{Formatting.format_datetime(@sales_order.inserted_at)}</span>
    """
  end

  defp sales_order_cell(assigns) do
    ~H"""
    <span>—</span>
    """
  end

  @impl true
  def handle_event("filter_change", params, socket),
    do: Events.apply_filters(socket, params, @filter_spec, &push_url_params/1)

  def handle_event("clear_filters", _params, socket),
    do: Events.reset_filters(socket, @filter_spec, &push_url_params/1)

  def handle_event("close_detail", _params, socket) do
    {:noreply, push_navigate(socket, to: ~p"/sales-orders")}
  end

  @impl true
  def handle_event("validate", %{"sales_order" => params} = all_params, socket) do
    socket |> assign(:form, to_form(params)) |> DocumentEditor.validate_lines(all_params)
  end

  @impl true
  def handle_event("validate", params, socket),
    do: DocumentEditor.validate_lines(socket, params)

  @impl true
  def handle_event("add_line", _params, socket), do: DocumentEditor.add_line(socket)

  @impl true
  def handle_event("remove_line", %{"index" => index}, socket),
    do: DocumentEditor.remove_line(socket, index)

  @impl true
  def handle_event(event, params, socket) when is_line_editor_event(event),
    do: DocumentEditor.handle(event, params, socket, :sales_order)

  @impl true
  def handle_event("save_draft", %{"sales_order" => params}, socket),
    do: SalesOrderForm.save_draft(socket, params)

  @impl true
  def handle_event("save", _params, %{assigns: %{live_action: :edit}} = socket),
    do: {:noreply, socket}

  @impl true
  def handle_event("save", %{"sales_order" => _params} = params, socket) do
    lines =
      params |> DocumentEditor.submitted_lines() |> Enum.reject(&LineItemsEditor.line_blank?/1)

    if lines == [] do
      {:noreply,
       socket
       |> assign(:line_items, DocumentEditor.editing_lines(params))
       |> put_flash(:error, "At least one line item is required")}
    else
      socket = assign(socket, :line_items, lines)
      SalesOrderForm.handle_save(params, lines, socket)
    end
  end

  @impl true
  def handle_info({"customer_selected", payload}, socket) do
    SalesOrderForm.handle_customer_selected(payload, socket)
  end

  @impl true
  def handle_info({"item_selected", payload}, socket),
    do: DocumentEditor.select_item(socket, payload)

  defp load_sales_orders(socket) do
    tenant_id = socket.assigns.tenant.id
    actor = socket.assigns[:actor]
    per_page = socket.assigns.per_page

    query =
      SalesOrder
      |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
      |> Query.load(customer: Query.select(Backfill.Resources.Finance.Customer, [:name]))
      |> apply_filters(socket.assigns.filters)
      |> apply_sort(socket.assigns.sort_field, socket.assigns.sort_dir)

    case Backfill.Documents.ListPage.read(query, socket.assigns.page, per_page) do
      {:ok, sales_orders, total_count} ->
        total_pages = max(1, ceil(total_count / per_page))

        socket
        |> assign(:sales_orders, sales_orders)
        |> assign(:total_count, total_count)
        |> assign(:total_pages, total_pages)

      {:error, _error} ->
        socket
        |> put_flash(:error, "Failed to load sales orders")
        |> assign(:sales_orders, [])
        |> assign(:total_count, 0)
        |> assign(:total_pages, 1)
    end
  end

  defp load_sales_order_detail(socket, id) do
    tenant_id = socket.assigns.tenant.id
    actor = socket.assigns[:actor]

    query =
      SalesOrder
      |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
      |> Query.load(customer: Query.select(Backfill.Resources.Finance.Customer, [:name]))
      |> Query.filter(id == ^id)

    with {:ok, %SalesOrder{} = sales_order} <- Ash.read_one(query),
         {:ok, detail} <- DocumentDetail.load(sales_order.id, tenant_id, actor: actor) do
      line_items = DocumentLineItems.for_detail(detail)

      socket
      |> DocumentDetail.assign_detail(detail, :sales_order, sales_order)
      |> assign(
        :page_title,
        "Sales Order • #{sales_order.document_number || sales_order.source_id || Formatting.truncate_id(sales_order.id)}"
      )
      |> assign(:sales_order_line_items, line_items)
    else
      {:ok, nil} ->
        socket
        |> put_flash(:error, "Sales order not found")
        |> assign(:page_title, "Sales Orders")
        |> assign(:sales_order, nil)
        |> assign(:sales_order_line_items, [])

      {:error, _error} ->
        socket
        |> put_flash(:error, "Failed to load sales order")
        |> assign(:page_title, "Sales Orders")
        |> assign(:sales_order, nil)
        |> assign(:sales_order_line_items, [])
    end
  end

  defp apply_filters(query, filters) do
    query
    |> maybe_filter_search(filters[:search])
    |> ListFilters.filter_enum_status(:status, filters[:status])
    |> ListFilters.filter_source(filters[:source])
    |> ListFilters.filter_datetime_range(:issued_at, filters[:date_from], filters[:date_to])
  end

  defp maybe_filter_search(query, nil), do: query
  defp maybe_filter_search(query, ""), do: query

  defp maybe_filter_search(query, search) do
    like = "%#{search}%"

    Query.filter(
      query,
      ilike(document_number, ^like) or ilike(source_id, ^like) or
        exists(customer, tenant_id == ^query.tenant and ilike(name, ^like))
    )
  end

  defp apply_sort(query, sort_field, sort_dir) do
    field =
      case sort_field do
        "document_number" -> :document_number
        "total_amount" -> :total_amount
        "status" -> :status
        "currency" -> :currency
        "source_system" -> :source_system
        "inserted_at" -> :inserted_at
        _ -> :issued_at
      end

    Query.sort(query, [{field, sort_dir}])
  end

  defp group_records(records, nil), do: records
  defp group_records(records, ""), do: records

  defp group_records(records, "customer") do
    Enum.group_by(records, &customer_name/1)
  end

  defp group_records(records, "status") do
    Enum.group_by(records, fn record -> display_status(record.status) end)
  end

  defp group_records(records, "month") do
    Enum.group_by(records, fn record ->
      case record.issued_at do
        %DateTime{} = issued_at -> Calendar.strftime(issued_at, "%B %Y")
        %NaiveDateTime{} = issued_at -> Calendar.strftime(issued_at, "%B %Y")
        _ -> "Undated"
      end
    end)
  end

  defp group_records(records, _group_by), do: %{"All" => records}

  defp load_items(socket) do
    tenant = socket.assigns.tenant

    items =
      Backfill.Resources.Finance.Item
      |> Query.filter(active == true)
      |> Query.sort(name: :asc)
      |> Ash.read!(tenant: tenant.id)

    assign(socket, :items, items)
  end

  defp customer_name(%{customer: %{name: name}}) when is_binary(name) and name != "", do: name
  defp customer_name(%{customer_id: nil}), do: "—"
  defp customer_name(%{customer_id: customer_id}), do: customer_id

  defp display_status(nil), do: "—"

  defp display_status(status) when is_atom(status) do
    status |> Atom.to_string() |> ProjectionSupport.humanize()
  end

  defp display_status(status), do: ProjectionSupport.humanize(status)
end

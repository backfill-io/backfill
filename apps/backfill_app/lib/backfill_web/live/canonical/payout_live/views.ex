# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PayoutLive.Views do
  @moduledoc """
  HEEx view components for PayoutLive.

  Contains the main page template, table row cells, detail pane tabs,
  and display helper functions.
  """
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Components.ActivityTab
  alias BackfillWeb.Components.BreakdownTab
  alias BackfillWeb.Components.JournalEntriesTab
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.ListConfigs.PayoutListConfig
  alias BackfillWeb.ListViewConfig

  import BackfillWeb.Components.Badge, only: [badge: 1]
  import BackfillWeb.Components.StatusBadge
  import BackfillWeb.CoreComponents, only: [icon: 1]

  import BackfillWeb.Helpers.Formatting,
    only: [format_currency: 2, format_datetime: 1, truncate_id: 1]

  # ============================================================================
  # Main Page Template
  # ============================================================================

  def payout_page(assigns) do
    ~H"""
    <Layouts.app {assigns}>
      <div id="assistant-page-context" phx-hook="AssistantContext" data-assistant-context data-type="payout" data-id={@selected_payout && @selected_payout.id || ""}></div>
      <ListPageLayout.list_page_layout
        title="Payouts"
        total_count={@total_count}
        selected_count={MapSet.size(@selected_ids)}
        show_detail={@selected_payout != nil}
        page={@page}
        total_pages={@total_pages}
        per_page={@per_page}
        record_name="payouts"
      >

        <:toolbar>
          <ListPageLayout.list_toolbar
            config={PayoutListConfig}
            scope={:payouts}
            columns={PayoutListConfig.columns()}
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
            filter_config={PayoutListConfig.filter_config()}
          />
        </:filters>

        <:table>
          <div class="flex-1 flex flex-col min-h-0">
            <DataTable.data_table
              id="payouts-table"
              records={if @group_by, do: @grouped_payouts || %{}, else: @payouts}
              columns={ListViewConfig.get_visible_columns(PayoutListConfig, @visible_columns)}
              selected_ids={@selected_ids}
              selected_id={@selected_id}
              sort_field={@sort_field}
              sort_dir={@sort_dir}
              group_by={@group_by}
              collapsed_groups={@collapsed_groups}
              show_detail={@selected_payout != nil}
              empty_icon="hero-arrow-up-on-square"
              empty_title="No payouts found"
              empty_subtitle="Try adjusting your filters or check your Stripe connection"
            >
              <:row :let={payout}>
                <.payout_cells payout={payout} visible_columns={@visible_columns} />
              </:row>
              <:group_header :let={%{group_key: group_key}}>
                <.group_label group_by={@group_by} group_key={group_key} />
              </:group_header>
            </DataTable.data_table>
          </div>
        </:table>

        <:detail>
          <%= if @selected_payout do %>
            <DetailPane.detail_pane
              title={RecordDisplay.label(@selected_payout)}
              breadcrumbs={[{"Payouts", ~p"/payouts"}]}
              expanded={@detail_expanded}
              on_toggle_expand="toggle_detail_expand"
            >
              <div id="payout-show" class="h-full">
                <RecordPage.record_page
                  tenant={@tenant}
                  record={@selected_payout}
                  resource_type={:payout}
                  display_id={RecordDisplay.label(@selected_payout)}
                  status={@selected_payout.status}
                  source={@selected_payout.source_system}
                  active_tab={@active_tab}
                actor={@actor}
                >
                  <:header_subtitle>
                    <%= if @selected_payout.source_id do %>
                      Source: {@selected_payout.source_id}
                    <% end %>
                  </:header_subtitle>

                  <:overview_content>
                    <.overview_tab payout={@selected_payout} linked_payments={@linked_payments} />
                  </:overview_content>

                  <:breakdown_content>
                    <BreakdownTab.render payout={@selected_payout} breakdown={@payout_breakdown} />
                  </:breakdown_content>


                  <:ledger_content>
                    <JournalEntriesTab.render entries={@journal_entries} />
                  </:ledger_content>

                  <:activity_content>
                    <.live_component module={ActivityTab} id="activity-tab" timeline={@activity_timeline} tenant={@tenant} actor={@actor} />
                  </:activity_content>

                  <:right_rail_core>
                    <TransactionTotalsPanel.transaction_totals_panel
                      id="payout-detail-totals-panel"
                      title="Totals"
                      variant={:details}
                      calculation={@payout_detail_calculation}
                      currency={@selected_payout.currency}
                      fallback_totals={DocumentTotalsSource.rollup_totals(@selected_payout)}
                    />
                    <.payout_summary_panel payout={@selected_payout} />
                  </:right_rail_core>
                </RecordPage.record_page>
              </div>
            </DetailPane.detail_pane>
          <% end %>
        </:detail>
      </ListPageLayout.list_page_layout>
    </Layouts.app>
    """
  end

  # ============================================================================
  # Payout Row Cells
  # ============================================================================

  attr(:payout, :map, required: true)
  attr(:visible_columns, :list, required: true)

  def payout_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(amount)}>
        <.cell_content payout={@payout} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:payout, :map, required: true)
  attr(:column, :string, required: true)

  defp cell_content(%{column: "arrival_date"} = assigns) do
    ~H"""
    <span>{format_date(@payout.arrival_date || @payout.inserted_at)}</span>
    """
  end

  defp cell_content(%{column: "source_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@payout.source_id || truncate_id(@payout.id)}</span>
    """
  end

  defp cell_content(%{column: "amount"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_amount(@payout.amount, @payout.currency)}</span>
    """
  end

  defp cell_content(%{column: "currency"} = assigns) do
    ~H"""
    <span>{@payout.currency}</span>
    """
  end

  defp cell_content(%{column: "status"} = assigns) do
    ~H"""
    <.status_badge status={@payout.status} />
    """
  end

  defp cell_content(%{column: "reconciled"} = assigns) do
    ~H"""
    <.reconciliation_badge reconciled={@payout.reconciled} payout={@payout} />
    """
  end

  defp cell_content(%{column: "method"} = assigns) do
    ~H"""
    <span>{@payout.method || "-"}</span>
    """
  end

  defp cell_content(%{column: "direction"} = assigns) do
    ~H"""
    <span>{format_direction(@payout.direction)}</span>
    """
  end

  defp cell_content(%{column: "destination"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@payout.destination || "-"}</span>
    """
  end

  defp cell_content(%{column: "inserted_at"} = assigns) do
    ~H"""
    <span class="text-xs text-base-content/60">{format_datetime(@payout.inserted_at)}</span>
    """
  end

  defp cell_content(assigns) do
    ~H"""
    <span>-</span>
    """
  end

  # ============================================================================
  # Group Label
  # ============================================================================

  attr(:group_by, :string, required: true)
  attr(:group_key, :any, required: true)

  def group_label(%{group_by: "status"} = assigns) do
    ~H"""
    <.status_badge status={@group_key} />
    """
  end

  def group_label(%{group_by: "reconciled"} = assigns) do
    ~H"""
    <span>{@group_key}</span>
    """
  end

  def group_label(%{group_by: "month"} = assigns) do
    ~H"""
    <span>{@group_key || "No Date"}</span>
    """
  end

  def group_label(assigns) do
    ~H"""
    <span>{@group_key || "Unknown"}</span>
    """
  end

  # ============================================================================
  # Detail Pane — Overview Tab
  # ============================================================================

  attr(:payout, :map, required: true)
  attr(:linked_payments, :list, required: true)

  def overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Payout Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Arrival Date</dt>
            <dd>{format_datetime(@payout.arrival_date)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Currency</dt>
            <dd class="font-medium">{@payout.currency}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Method</dt>
            <dd class="font-medium">{@payout.method || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Direction</dt>
            <dd class="font-medium">{format_direction(@payout.direction)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Destination</dt>
            <dd class="truncate" title={@payout.destination}>{@payout.destination || "-"}</dd>
          </div>
          <%= if @payout.description do %>
            <div class="col-span-2">
              <dt class="text-base-content/60">Description</dt>
              <dd>{@payout.description}</dd>
            </div>
          <% end %>
        </dl>
      </div>

      <.reconciliation_section payout={@payout} />

      <.linked_payments_section payout={@payout} linked_payments={@linked_payments} />

    </div>
    """
  end

  # ============================================================================
  # Reconciliation Section
  # ============================================================================

  attr(:payout, :map, required: true)

  defp reconciliation_section(%{payout: %{reconciled: true}} = assigns) do
    unmapped = compute_unmapped_amount(assigns.payout)
    assigns = assign(assigns, :unmapped_amount, unmapped)

    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <div class="flex items-center justify-between mb-4">
        <h3 class="text-sm font-medium text-base-content">Reconciliation</h3>
        <.reconciliation_badge reconciled={true} payout={@payout} />
      </div>

      <%= if @unmapped_amount && Decimal.compare(@unmapped_amount, Decimal.new(0)) != :eq do %>
        <div class="mb-4 rounded-lg bg-warning/10 border border-warning/30 p-3 text-sm text-warning">
          <div class="flex items-center gap-2">
            <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
            <span>Unmapped amount: {format_amount(@unmapped_amount, @payout.currency)}</span>
          </div>
        </div>
      <% end %>

      <dl class="grid grid-cols-2 gap-4 text-sm">
        <div>
          <dt class="text-base-content/60">Gross Amount</dt>
          <dd class="font-medium">{format_amount(@payout.gross_amount, @payout.currency)}</dd>
        </div>
        <div>
          <dt class="text-base-content/60">Fees</dt>
          <dd class="font-medium">{format_amount(@payout.fees_amount, @payout.currency)}</dd>
        </div>
        <%= if @payout.refunds_amount do %>
          <div>
            <dt class="text-base-content/60">Refunds</dt>
            <dd>{format_amount(@payout.refunds_amount, @payout.currency)}</dd>
          </div>
        <% end %>
        <%= if @payout.disputes_amount do %>
          <div>
            <dt class="text-base-content/60">Disputes</dt>
            <dd>{format_amount(@payout.disputes_amount, @payout.currency)}</dd>
          </div>
        <% end %>
        <%= if @payout.adjustments_amount do %>
          <div>
            <dt class="text-base-content/60">Adjustments</dt>
            <dd>{format_amount(@payout.adjustments_amount, @payout.currency)}</dd>
          </div>
        <% end %>
        <%= if @payout.application_fees_amount do %>
          <div>
            <dt class="text-base-content/60">App Fees</dt>
            <dd>{format_amount(@payout.application_fees_amount, @payout.currency)}</dd>
          </div>
        <% end %>
        <%= if @payout.transaction_count do %>
          <div>
            <dt class="text-base-content/60">Transaction Count</dt>
            <dd class="font-medium">{@payout.transaction_count}</dd>
          </div>
        <% end %>
        <%= if @payout.reconciled_at do %>
          <div>
            <dt class="text-base-content/60">Reconciled At</dt>
            <dd>{format_datetime(@payout.reconciled_at)}</dd>
          </div>
        <% end %>
      </dl>
    </div>
    """
  end

  defp reconciliation_section(assigns) do
    manual? = get_in(assigns.payout.metadata, ["automatic"]) == false
    assigns = assign(assigns, :manual, manual?)

    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <div class="flex items-center justify-between mb-4">
        <h3 class="text-sm font-medium text-base-content">Reconciliation</h3>
        <.reconciliation_badge reconciled={false} payout={@payout} />
      </div>
      <p class="text-sm text-base-content/50 italic">
        <%= if @manual do %>
          Manual payout — Stripe does not support balance transaction queries for manual payouts
        <% else %>
          Awaiting reconciliation — balance transactions will be fetched on next sync
        <% end %>
      </p>
    </div>
    """
  end

  # ============================================================================
  # Linked Payments Section
  # ============================================================================

  attr(:payout, :map, required: true)
  attr(:linked_payments, :list, required: true)

  defp linked_payments_section(assigns) do
    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <h3 class="text-sm font-medium text-base-content mb-4">Linked Payments</h3>
      <%= if Enum.any?(@linked_payments) do %>
        <table class="w-full text-sm">
          <thead>
            <tr class="text-xs text-base-content/60 uppercase tracking-wider border-b border-neutral">
              <th class="text-left pb-2">Payment</th>
              <th class="text-right pb-2">Amount</th>
              <th class="text-left pb-2">Status</th>
              <th class="text-left pb-2">Date</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-neutral/50">
            <%= for payment <- @linked_payments do %>
              <tr>
                <td class="py-2">
                  <.link
                    navigate={~p"/payments/#{payment.id}"}
                    class="text-primary hover:underline font-mono text-xs"
                  >
                    {RecordDisplay.label(payment)}
                  </.link>
                </td>
                <td class="py-2 text-right tabular-nums">
                  {format_amount(payment.amount, payment.currency)}
                </td>
                <td class="py-2">
                  <.status_badge status={payment.status} />
                </td>
                <td class="py-2 text-xs text-base-content/60">
                  {format_date(payment.occurred_at || payment.inserted_at)}
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      <% else %>
        <p class="text-sm text-base-content/50 italic">No payments linked to this payout yet</p>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Detail Pane — Summary Panel
  # ============================================================================

  attr(:payout, :map, required: true)

  def payout_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.status_badge status={@payout.status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span class="text-right truncate max-w-[150px]" title={@payout.source_id}>
            {@payout.source_id}
          </span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Direction</span>
          <span>{format_direction(@payout.direction)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Reconciled</span>
          <.reconciliation_badge reconciled={@payout.reconciled} payout={@payout} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@payout.inserted_at)}</span>
        </div>
        <%= if @payout.reconciled && @payout.transaction_count do %>
          <div class="flex justify-between">
            <span class="text-base-content/60">Transactions</span>
            <span>{@payout.transaction_count}</span>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Reconciliation Badge
  # ============================================================================

  attr(:reconciled, :boolean, required: true)
  attr(:payout, :map, required: true)

  def reconciliation_badge(%{reconciled: true} = assigns) do
    unmapped = compute_unmapped_amount(assigns.payout)

    variant =
      if unmapped && Decimal.compare(unmapped, Decimal.new(0)) != :eq do
        "warning"
      else
        "success"
      end

    label =
      if unmapped && Decimal.compare(unmapped, Decimal.new(0)) != :eq do
        "Partial"
      else
        "Reconciled"
      end

    assigns = assign(assigns, :variant, variant)
    assigns = assign(assigns, :label, label)

    ~H"""
    <.badge variant={@variant} size="sm">{@label}</.badge>
    """
  end

  def reconciliation_badge(assigns) do
    ~H"""
    <.badge size="sm">Pending</.badge>
    """
  end

  # ============================================================================
  # Display Helpers
  # ============================================================================

  defp format_amount(nil, _), do: "-"
  defp format_amount(amount, currency), do: format_currency(amount, currency)

  defp format_date(nil), do: "-"
  defp format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d, %Y")
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(_), do: "-"

  defp format_direction("to_bank"), do: "To Bank"
  defp format_direction("from_bank"), do: "From Bank"
  defp format_direction(nil), do: "-"
  defp format_direction(other), do: other

  defp compute_unmapped_amount(payout) do
    gross = payout.gross_amount || Decimal.new(0)
    fees = payout.fees_amount || Decimal.new(0)
    refunds = payout.refunds_amount || Decimal.new(0)
    disputes = payout.disputes_amount || Decimal.new(0)
    adjustments = payout.adjustments_amount || Decimal.new(0)
    app_fees = payout.application_fees_amount || Decimal.new(0)

    computed =
      gross
      |> Decimal.sub(fees)
      |> Decimal.add(refunds)
      |> Decimal.add(disputes)
      |> Decimal.add(adjustments)
      |> Decimal.add(app_fees)

    Decimal.sub(payout.amount, computed)
  rescue
    _ -> nil
  end
end

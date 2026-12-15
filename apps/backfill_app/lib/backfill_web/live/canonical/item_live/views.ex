# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.ItemLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.ItemLive.EditorForm
  alias BackfillWeb.Components.ActivityTab
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Helpers.Formatting
  alias BackfillWeb.ListConfigs.ItemListConfig

  embed_templates("page.html")

  def render(assigns) do
    visible_cols =
      Enum.filter(assigns.all_columns, fn col ->
        col.id in assigns.visible_columns
      end)

    assigns = assign(assigns, :visible_cols, visible_cols)

    page(assigns)
  end

  defp panel_title(:new, _item), do: "New Item"
  defp panel_title(:edit, item), do: "Edit #{RecordDisplay.label(item)}"
  defp panel_title(:view, item), do: RecordDisplay.label(item)
  defp panel_title(_, _), do: "Item"

  # ============================================================================
  # Item Detail Content Component
  # ============================================================================

  attr(:item, :map, required: true)
  attr(:accounts, :list, default: [])

  defp item_overview(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Item Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/50">SKU</dt>
            <dd class="font-medium">{@item.sku || "—"}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Item Type</dt>
            <dd class="font-medium">{format_item_type(@item.item_type)}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Unit Label</dt>
            <dd class="font-medium">{@item.unit_label || "—"}</dd>
          </div>
          <%= if @item.description do %>
            <div class="col-span-2">
              <dt class="text-base-content/50">Description</dt>
              <dd class="whitespace-pre-wrap">{@item.description}</dd>
            </div>
          <% end %>
        </dl>
      </div>

      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Usage</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/50">Sold to Customers</dt>
            <dd class="font-medium">{format_boolean(@item.is_sold)}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Purchased from Vendors</dt>
            <dd class="font-medium">{format_boolean(@item.is_purchased)}</dd>
          </div>
          <div>
            <dt class="text-base-content/50">Track Inventory</dt>
            <dd class="font-medium">{format_boolean(@item.track_inventory)}</dd>
          </div>
        </dl>
      </div>

      <%= if @item.is_sold || @item.unit_price || @item.revenue_account_id do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Sales</h3>
          <dl class="grid grid-cols-2 gap-4 text-sm">
            <div>
              <dt class="text-base-content/50">Unit Price</dt>
              <dd class="font-medium tabular-nums">{format_decimal(@item.unit_price)}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">Revenue Account</dt>
              <dd class="font-medium">{account_name(@item.revenue_account_id, @accounts)}</dd>
            </div>
          </dl>
        </div>
      <% end %>

      <%= if @item.is_purchased || @item.purchase_cost || @item.expense_account_id do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Purchasing</h3>
          <dl class="grid grid-cols-2 gap-4 text-sm">
            <div>
              <dt class="text-base-content/50">Purchase Cost</dt>
              <dd class="font-medium tabular-nums">{format_decimal(@item.purchase_cost)}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">Expense Account</dt>
              <dd class="font-medium">{account_name(@item.expense_account_id, @accounts)}</dd>
            </div>
          </dl>
        </div>
      <% end %>

      <%= if @item.track_inventory do %>
        <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
          <h3 class="text-sm font-medium text-base-content mb-4">Inventory</h3>
          <dl class="grid grid-cols-2 gap-4 text-sm">
            <div>
              <dt class="text-base-content/50">Quantity on Hand</dt>
              <dd class="font-medium tabular-nums">{format_decimal(@item.quantity_on_hand)}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">Reorder Point</dt>
              <dd class="font-medium tabular-nums">{format_decimal(@item.reorder_point)}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">Asset Account</dt>
              <dd class="font-medium">{account_name(@item.asset_account_id, @accounts)}</dd>
            </div>
            <div>
              <dt class="text-base-content/50">COGS Account</dt>
              <dd class="font-medium">{account_name(@item.cogs_account_id, @accounts)}</dd>
            </div>
          </dl>
        </div>
      <% end %>

      <%!-- Metadata --%>
      <%= if @item.metadata && map_size(@item.metadata) > 0 do %>
        <div>
          <h3 class="text-sm font-medium text-base-content/60 mb-3">Metadata</h3>
          <pre class="text-xs font-mono bg-base-200 rounded-lg p-4 overflow-x-auto"><%= Jason.encode!(@item.metadata, pretty: true) %></pre>
        </div>
      <% end %>
    </div>
    """
  end

  attr(:item, :map, required: true)

  defp item_summary_panel(assigns) do
    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <span class={[
            "badge badge-sm",
            @item.active && "badge-success",
            !@item.active && "badge-error"
          ]}>
            {if @item.active, do: "Active", else: "Inactive"}
          </span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{Formatting.format_source(@item.source_system)}</span>
        </div>
        <div class="flex justify-between gap-3">
          <span class="text-base-content/60">Source ID</span>
          <span class="text-right truncate max-w-[150px]" title={@item.source_id}>
            {@item.source_id}
          </span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{Formatting.format_datetime(@item.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{Formatting.format_datetime(@item.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end

  attr(:item, :map, required: true)
  attr(:visible_columns, :list, required: true)

  defp item_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(unit_price)}>
        <.item_cell item={@item} column={col_id} />
    </DataTable.cells>
    """
  end

  attr(:item, :map, required: true)
  attr(:column, :string, required: true)

  defp item_cell(%{column: "product_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@item.source_id || "-"}</span>
    """
  end

  defp item_cell(%{column: "name"} = assigns) do
    ~H"""
    <span class="font-medium text-base-content">{RecordDisplay.label(@item)}</span>
    <p :if={@item.description} class="text-xs text-base-content/60 truncate max-w-xs">
      {@item.description}
    </p>
    """
  end

  defp item_cell(%{column: "sku"} = assigns) do
    ~H"""
    <span :if={@item.sku} class="font-mono text-base-content/70">
      {@item.sku}
    </span>
    <span :if={!@item.sku} class="text-base-content/40">—</span>
    """
  end

  defp item_cell(%{column: column} = assigns) when column in ["type", "item_type"] do
    ~H"""
    <span class={[
      "badge badge-sm",
      @item.item_type == :good && "badge-primary",
      @item.item_type == :service && "badge-secondary"
    ]}>
      {format_item_type(@item.item_type)}
    </span>
    """
  end

  defp item_cell(%{column: "unit_price"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_decimal(@item.unit_price)}</span>
    """
  end

  defp item_cell(%{column: "preferred_vendor_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@item.preferred_vendor_id || "-"}</span>
    """
  end

  defp item_cell(%{column: "class_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@item.class_id || "-"}</span>
    """
  end

  defp item_cell(%{column: "subsidiary_id"} = assigns) do
    ~H"""
    <span class="font-mono text-xs">{@item.subsidiary_id || "-"}</span>
    """
  end

  defp item_cell(%{column: "locations"} = assigns) do
    ~H"""
    <span>{format_locations(@item.locations)}</span>
    """
  end

  defp item_cell(%{column: "source_system"} = assigns) do
    ~H"""
    <span class="text-base-content/70">{@item.source_system}</span>
    """
  end

  defp item_cell(%{column: "active"} = assigns) do
    ~H"""
    <span class={[
      "badge badge-sm",
      @item.active && "badge-success",
      !@item.active && "badge-error"
    ]}>
      {if @item.active, do: "Active", else: "Inactive"}
    </span>
    """
  end

  defp item_cell(%{column: "updated_at"} = assigns) do
    ~H"""
    <span class="text-base-content/60">{Formatting.format_datetime(@item.updated_at)}</span>
    """
  end

  defp item_cell(assigns) do
    ~H"""
    <span>—</span>
    """
  end

  # ============================================================================
  # Formatting Helpers
  # ============================================================================

  def format_item_type(:service), do: "Service"
  def format_item_type(:good), do: "Product"
  def format_item_type(_), do: "Unknown"

  defp format_boolean(true), do: "Yes"
  defp format_boolean(false), do: "No"
  defp format_boolean(_), do: "—"

  defp format_decimal(nil), do: "—"
  defp format_decimal(%Decimal{} = d), do: Decimal.to_string(d)
  defp format_decimal(value), do: to_string(value)

  defp format_locations(locations) when is_list(locations) and locations != [] do
    "#{length(locations)} location(s)"
  end

  defp format_locations(_), do: "—"

  defp account_name(nil, _accounts), do: "—"
  defp account_name("", _accounts), do: "—"

  defp account_name(account_id, accounts) do
    accounts
    |> Enum.find(&(to_string(&1.id) == to_string(account_id)))
    |> case do
      nil -> "—"
      account -> account.name
    end
  end

  defp format_group_label("item_type", key), do: key
  defp format_group_label("source_system", key), do: key
  defp format_group_label("active", key), do: key
  defp format_group_label(_, key), do: key || "Unknown"

  defp group_records(records, nil), do: records

  defp group_records(records, "item_type") do
    Enum.group_by(records, fn r -> format_item_type(r.item_type) end)
  end

  defp group_records(records, "source_system") do
    Enum.group_by(records, fn r -> r.source_system || "unknown" end)
  end

  defp group_records(records, "active") do
    Enum.group_by(records, fn r -> if r.active, do: "Active", else: "Inactive" end)
  end

  defp group_records(records, _), do: records

  # ============================================================================
  # URL State Management
  # ============================================================================
end

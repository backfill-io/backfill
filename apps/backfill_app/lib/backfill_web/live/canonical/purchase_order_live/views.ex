# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PurchaseOrderLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Canonical.PurchaseOrderLive.EditorForm
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.OrderDetail
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.ListConfigs.PurchaseOrderListConfig
  alias BackfillWeb.ListViewConfig
  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [format_date: 1]

  import BackfillWeb.Helpers.RelatedDocuments, only: [has_fulfilling_edge?: 1]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  # ============================================================================
  # Row Cells
  # ============================================================================

  attr(:po, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:vendors, :list, required: true)

  defp po_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(total_amount)}>
        <.cell_content po={@po} column={col_id} vendors={@vendors} />
    </DataTable.cells>
    """
  end

  attr(:po, :map, required: true)
  attr(:column, :string, required: true)
  attr(:vendors, :list, required: true)

  defp cell_content(%{column: "issued_at"} = assigns) do
    ~H"""
    <span>{format_date(@po.issued_at)}</span>
    """
  end

  defp cell_content(%{column: "vendor"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">{get_vendor_name(@po, @vendors)}</span>
    """
  end

  defp cell_content(%{column: "expected_date"} = assigns) do
    ~H"""
    <span>{format_date(@po.expected_date)}</span>
    """
  end

  defp cell_content(assigns) do
    ~H"""
    <DocumentTable.cell document={@po} column={@column} />
    """
  end

  # ============================================================================
  # Group Label
  # ============================================================================

  # ============================================================================
  # Helpers
  # ============================================================================

  defdelegate get_vendor_name(record, vendors), to: BackfillWeb.Live.Canonical.DocumentFormHelpers
end

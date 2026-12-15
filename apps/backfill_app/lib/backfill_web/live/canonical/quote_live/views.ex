# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.QuoteLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias Backfill.Documents.RecordDisplay
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.OrderDetail
  alias BackfillWeb.Components.OrderDetailsForm
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.SalesDocumentForm
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.ListConfigs.QuoteListConfig
  alias BackfillWeb.ListViewConfig

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [get_customer_name: 2, format_date: 1]

  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.RelatedDocuments, only: [has_fulfilling_edge?: 1]

  embed_templates("page.html")

  def render(assigns) do
    page(assigns)
  end

  # ============================================================================
  # Row Cells
  # ============================================================================

  attr(:quote, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:customers, :list, required: true)

  defp quote_cells(assigns) do
    ~H"""
    <DataTable.cells :let={col_id} columns={@visible_columns} numeric={~w(total_amount)}>
        <.cell_content quote={@quote} column={col_id} customers={@customers} />
    </DataTable.cells>
    """
  end

  attr(:quote, :map, required: true)
  attr(:column, :string, required: true)
  attr(:customers, :list, required: true)

  defp cell_content(%{column: "issued_at"} = assigns) do
    ~H"""
    <span>{format_date(@quote.issued_at)}</span>
    """
  end

  defp cell_content(%{column: "customer"} = assigns) do
    ~H"""
    <span class="truncate max-w-[200px] block">{get_customer_name(@quote, @customers)}</span>
    """
  end

  defp cell_content(%{column: "status"} = assigns) do
    ~H"""
    <.status_badge status={display_status(@quote)} />
    """
  end

  defp cell_content(%{column: "expires_at"} = assigns) do
    ~H"""
    <span>{format_date(@quote.expires_at)}</span>
    """
  end

  defp cell_content(assigns) do
    ~H"""
    <DocumentTable.cell document={@quote} column={@column} />
    """
  end

  # ============================================================================
  # Group Label
  # ============================================================================

  # ============================================================================
  # Helpers
  # ============================================================================

  def display_status(quote) do
    if quote.approval_status in [:approved, :void] do
      quote.status
    else
      quote.approval_status
    end
  end
end

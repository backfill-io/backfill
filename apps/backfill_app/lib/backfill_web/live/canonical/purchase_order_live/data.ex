# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PurchaseOrderLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2, put_flash: 3]
  use BackfillWeb, :verified_routes
  alias Backfill.Documents.ListPage
  alias Backfill.Domains.Procurement
  alias Backfill.Finance.OrderFilters
  alias Backfill.Finance.PurchasingList
  alias BackfillWeb.Canonical.PurchaseOrderLive.Views
  alias BackfillWeb.Components.OrderDetailsForm
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  # ============================================================================
  # Data Loading
  # ============================================================================

  def build_export_query(socket) do
    ids = Pagination.id_values(socket.assigns, OrderFilters.ids(:purchase_orders))
    Pagination.query(socket, &PurchasingList.purchase_orders/4, ids)
  end

  def load_purchase_orders(socket) do
    Pagination.load_with_parties(
      socket,
      build_export_query(socket),
      {:purchase_orders, :grouped_pos},
      :vendor,
      &group_pos/3
    )
  end

  defp group_pos(pos, "vendor_id", vendors) do
    Enum.group_by(pos, fn po -> Views.get_vendor_name(po, vendors) end)
  end

  defp group_pos(pos, "approval_status", _vendors) do
    Enum.group_by(pos, fn po -> po.approval_status end)
  end

  defp group_pos(pos, "month", _vendors), do: ListPage.group_by_month(pos, & &1.issued_at)

  defp group_pos(pos, _, _vendors), do: %{"All" => pos}

  def load_po_detail(socket, po_id) do
    tenant = socket.assigns.tenant

    with {:ok, po} <-
           Procurement.get_canonical_purchase_order(po_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(po.id, tenant.id, actor: socket.assigns.actor) do
      vendor = load_vendor(po.vendor_id, tenant.id, socket.assigns[:actor])

      socket
      |> DocumentDetail.assign_detail(detail, :selected_po, po)
      |> assign(:page_title, "Purchase Order • #{po.document_number || truncate_id(po.id)}")
      |> assign(:po_vendor, vendor)
      |> DocumentDetail.assign_lines(detail, :po_line_items, :po_detail_calculation)
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Purchase Orders")
        |> assign(:selected_po, nil)
        |> assign(:po_detail_calculation, nil)
    end
  end

  def load_po_for_edit(socket, po_id) do
    tenant = socket.assigns.tenant

    case Procurement.get_canonical_purchase_order(po_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, po} ->
        form_data = OrderDetailsForm.fields(po)

        socket
        |> DocumentEditor.edit_document_lines(:selected_po, po, form_data,
          dimension_keys: :accounting
        )

      {:error, _} ->
        socket
        |> put_flash(:error, "Purchase order not found")
        |> push_navigate(to: ~p"/purchase-orders")
    end
  end

  defdelegate load_vendor(id, tenant, actor), to: DocumentFormHelpers

  defdelegate load_account_options(socket), to: AccountOptions
end

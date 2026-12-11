# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2, put_flash: 3]
  use BackfillWeb, :verified_routes
  alias Backfill.Domains.Procurement
  alias Backfill.Finance.CreditList
  alias BackfillWeb.Canonical.VendorCreditLive.Views
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentLineItems
  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  # ============================================================================
  # Data Loading
  # ============================================================================

  def build_export_query(socket) do
    Pagination.query(socket, &CreditList.vendor_credits/4,
      vendor_id: socket.assigns[:vendor_filter],
      import_job_id: socket.assigns[:import_job_id]
    )
  end

  def load_vendor_credits(socket) do
    Pagination.load_with_parties(
      socket,
      build_export_query(socket),
      {:vendor_credits, :grouped_vendor_credits},
      :vendor,
      fn rows, group, parties ->
        CreditList.group(rows, group, "vendor_id", &Views.get_vendor_name(&1, parties))
      end
    )
  end

  def load_vendor_credit_detail(socket, credit_id) do
    tenant = socket.assigns.tenant

    with {:ok, credit} <-
           Procurement.get_canonical_vendor_credit(credit_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(credit.id, tenant.id, actor: socket.assigns.actor) do
      vendor = load_vendor(credit.vendor_id, tenant.id, socket.assigns[:actor])
      applications = CreditList.applications_from_edges(credit, detail.related_documents)

      socket
      |> DocumentDetail.assign_detail(detail, :selected_vendor_credit, credit)
      |> assign(
        :page_title,
        "Vendor Credit • #{credit.document_number || truncate_id(credit.id)}"
      )
      |> assign(:credit_vendor, vendor)
      |> DocumentDetail.assign_lines(
        detail,
        :credit_line_items,
        :credit_detail_calculation
      )
      |> assign(:credit_applications, applications)
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Vendor Credits")
        |> assign(:selected_vendor_credit, nil)
        |> assign(:credit_detail_calculation, nil)
    end
  end

  def load_vendor_credit_for_edit(socket, credit_id) do
    tenant = socket.assigns.tenant

    case Procurement.get_canonical_vendor_credit(credit_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, credit} ->
        form_data = %{
          "document_number" => credit.document_number,
          "credit_date" =>
            if(credit.credit_date || credit.document_date,
              do: Date.to_iso8601(credit.credit_date || credit.document_date),
              else: ""
            ),
          "total_amount" => credit.total_amount && Decimal.to_string(credit.total_amount),
          "currency" => credit.currency,
          "vendor_id" => credit.vendor_id,
          "description" => credit.description
        }

        socket
        |> DocumentEditor.edit_document_lines(:selected_vendor_credit, credit, form_data,
          identify: &DocumentLineItems.identify_lines/1
        )

      {:error, _} ->
        socket
        |> put_flash(:error, "Vendor credit not found")
        |> push_navigate(to: ~p"/vendor-credits")
    end
  end

  defdelegate load_vendor(id, tenant, actor), to: DocumentFormHelpers
end

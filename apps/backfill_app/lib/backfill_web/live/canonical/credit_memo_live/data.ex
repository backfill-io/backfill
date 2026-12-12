# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.CreditMemoLive.Data do
  @moduledoc false

  alias BackfillWeb.Live.Canonical.DocumentEditor

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2, put_flash: 3]
  use BackfillWeb, :verified_routes
  alias Backfill.Domains.Procurement
  alias Backfill.Finance.CreditList
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [load_customer: 3, get_customer_name: 2]

  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  # ============================================================================
  # Data Loading
  # ============================================================================

  def build_export_query(socket) do
    Pagination.query(socket, &CreditList.credit_memos/4,
      customer_id: socket.assigns[:customer_filter],
      import_job_id: socket.assigns[:import_job_id]
    )
  end

  def load_credit_memos(socket) do
    Pagination.load_with_parties(
      socket,
      build_export_query(socket),
      {:credit_memos, :grouped_credit_memos},
      :customer,
      fn rows, group, parties ->
        CreditList.group(rows, group, "customer_id", &get_customer_name(&1, parties))
      end
    )
  end

  def load_credit_memo_detail(socket, memo_id) do
    tenant = socket.assigns.tenant

    with {:ok, memo} <-
           Procurement.get_canonical_credit_memo(memo_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(memo.id, tenant.id, actor: socket.assigns.actor) do
      customer =
        load_customer(
          detail.payload["customer_id"] || memo.customer_id,
          tenant.id,
          socket.assigns.actor
        )

      applications = CreditList.applications_from_edges(memo, detail.related_documents)

      socket
      |> DocumentDetail.assign_detail(detail, :selected_credit_memo, memo)
      |> assign(:page_title, "Credit Memo • #{memo.document_number || truncate_id(memo.id)}")
      |> assign(:memo_customer, customer)
      |> DocumentDetail.assign_lines(detail, :memo_line_items, :memo_detail_calculation)
      |> assign(:credit_applications, applications)
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Credit Memos")
        |> assign(:selected_credit_memo, nil)
        |> assign(:memo_detail_calculation, nil)
    end
  end

  def load_credit_memo_for_edit(socket, memo_id) do
    tenant = socket.assigns.tenant

    case Procurement.get_canonical_credit_memo(memo_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, memo} ->
        form_data = %{
          "document_number" => memo.document_number,
          "issued_at" =>
            if(memo.issued_at,
              do: Calendar.strftime(memo.issued_at, "%Y-%m-%d"),
              else: ""
            ),
          "currency" => memo.currency,
          "customer_id" => memo.customer_id
        }

        socket
        |> DocumentEditor.edit_document_lines(:selected_credit_memo, memo, form_data,
          identify: &DocumentLineItems.identify_lines/1
        )

      {:error, _} ->
        socket
        |> put_flash(:error, "Credit memo not found")
        |> push_navigate(to: ~p"/credit-memos")
    end
  end
end

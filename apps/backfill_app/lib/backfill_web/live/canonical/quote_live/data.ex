# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.QuoteLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2, put_flash: 3]
  use BackfillWeb, :verified_routes
  alias Backfill.Documents.ListPage
  alias Backfill.Domains.Procurement
  alias Backfill.Finance.OrderFilters
  alias Backfill.Finance.SalesList
  alias BackfillWeb.Canonical.QuoteLive.Views
  alias BackfillWeb.Components.OrderDetailsForm
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Live.Canonical.DocumentEditor

  import BackfillWeb.Live.Canonical.DocumentFormHelpers,
    only: [load_customer: 3, get_customer_name: 2]

  import BackfillWeb.Helpers.Formatting, only: [truncate_id: 1]

  # ============================================================================
  # Data Loading
  # ============================================================================

  def build_export_query(socket) do
    ids = Pagination.id_values(socket.assigns, OrderFilters.ids(:quotes))
    Pagination.query(socket, &SalesList.quotes/4, ids)
  end

  def load_quotes(socket) do
    Pagination.load_with_parties(
      socket,
      build_export_query(socket),
      {:quotes, :grouped_quotes},
      :customer,
      &group_quotes/3
    )
  end

  defp group_quotes(quotes, "customer_id", customers) do
    Enum.group_by(quotes, fn q -> get_customer_name(q, customers) end)
  end

  defp group_quotes(quotes, "status", _customers) do
    Enum.group_by(quotes, fn q -> Views.display_status(q) end)
  end

  defp group_quotes(quotes, "month", _customers),
    do: ListPage.group_by_month(quotes, & &1.issued_at)

  defp group_quotes(quotes, _, _customers), do: %{"All" => quotes}

  def load_quote_detail(socket, quote_id) do
    tenant = socket.assigns.tenant

    with {:ok, quote} <-
           Procurement.get_canonical_quote(quote_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(quote.id, tenant.id, actor: socket.assigns.actor) do
      customer =
        load_customer(
          detail.payload["customer_id"] || quote.customer_id,
          tenant.id,
          socket.assigns.actor
        )

      socket
      |> DocumentDetail.assign_detail(detail, :selected_quote, quote)
      |> assign(:page_title, "Quote • #{quote.document_number || truncate_id(quote.id)}")
      |> assign(:quote_customer, customer)
      |> DocumentDetail.assign_lines(detail, :quote_line_items, :quote_detail_calculation)
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Quotes")
        |> assign(:selected_quote, nil)
        |> assign(:quote_detail_calculation, nil)
    end
  end

  def load_quote_for_edit(socket, quote_id) do
    tenant = socket.assigns.tenant

    case Procurement.get_canonical_quote(quote_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, quote} ->
        form_data = OrderDetailsForm.fields(quote)

        socket
        |> DocumentEditor.edit_document_lines(:selected_quote, quote, form_data,
          dimension_keys: :accounting
        )

      {:error, _} ->
        socket
        |> put_flash(:error, "Quote not found")
        |> push_navigate(to: ~p"/quotes")
    end
  end
end

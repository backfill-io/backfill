# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesOrderLive.Form do
  @moduledoc """
  Form helpers for creating sales orders and editing draft headers.
  """

  import Phoenix.Component, only: [assign: 3, to_form: 1]
  import Phoenix.LiveView, only: [put_flash: 3, push_navigate: 2]

  use Phoenix.VerifiedRoutes,
    endpoint: BackfillWeb.Endpoint,
    router: BackfillWeb.Router

  alias Backfill.Canonical.SalesOrder, as: CanonicalSalesOrder
  alias Backfill.Documents.VersionedLineItems
  alias Backfill.Domains.Procurement
  alias Backfill.Permissions
  alias Backfill.Repo
  alias Backfill.Resources.DocumentLine
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentFormTotals

  def default_form_data(currency) do
    %{
      "customer_id" => "",
      "document_number" => "",
      "status" => "draft",
      "currency" => currency,
      "issued_at" => Date.to_iso8601(Date.utc_today())
    }
  end

  def prepare_new(socket) do
    socket
    |> assign(
      :form,
      to_form(default_form_data(socket.assigns.selected_tenant.functional_currency))
    )
    |> assign(:sales_order, nil)
    |> assign(:line_items, [LineItemsEditor.initial_line_item()])
    |> assign(:submitting, false)
    |> DocumentFormTotals.reset()
  end

  def prefill_duplicate(socket, order, lines) do
    fields = %{"customer_id" => order.customer_id || "", "currency" => order.currency}
    DocumentEditor.prefill(socket, fields, lines)
  end

  def handle_save(%{"sales_order" => params} = all_params, lines, socket) do
    socket = assign(socket, :submitting, true)

    case create_sales_order(socket.assigns.tenant, params, lines, socket.assigns[:actor]) do
      {:ok, sales_order} ->
        socket =
          socket
          |> assign(:submitting, false)
          |> put_flash(:success, "Sales order created successfully")

        case all_params["save_action"] do
          "save" -> {:noreply, push_navigate(socket, to: ~p"/sales-orders/#{sales_order.id}")}
          _ -> {:noreply, push_navigate(socket, to: ~p"/sales-orders")}
        end

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:submitting, false)
         |> put_flash(:error, "Could not create order. Check the number and line items.")}
    end
  end

  def editable?(%{status: :draft, approval_status: :draft, tenant_id: tenant_id}, actor),
    do: Permissions.permitted_in_tenant?(actor, tenant_id, "finance:write")

  def editable?(_, _), do: false

  def save_draft(socket, %{"document_number" => number, "issued_at" => date})
      when is_binary(number) and is_binary(date) do
    %{sales_order: order, actor: actor, tenant: tenant} = socket.assigns
    attrs = %{document_number: number, issue_date: date}

    with :edit <- socket.assigns.live_action,
         true <- editable?(order, actor),
         {:ok, updated} <-
           Procurement.edit_sales_order_draft(order, attrs, tenant: tenant.id, actor: actor) do
      {:noreply,
       socket
       |> put_flash(:success, "Draft updated")
       |> push_navigate(to: ~p"/sales-orders/#{updated.id}")}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Could not save this draft. Reload and try again.")}
    end
  end

  def save_draft(socket, _params), do: {:noreply, socket}

  def handle_customer_selected(%{id: customer_id}, socket) do
    form_data = current_form_data(socket) |> Map.put("customer_id", customer_id || "")
    {:noreply, assign(socket, :form, to_form(form_data))}
  end

  def create_sales_order(tenant, params, lines, actor) do
    total_amount = LineItemsEditor.calculate_total(lines)
    status = status_atom(params["status"])
    approval_status = if status in [:draft, :void], do: status, else: :approved

    attrs = %{
      tenant_id: tenant.id,
      source_id: blank_to_nil(params["document_number"]) || "manual-#{Ash.UUID.generate()}",
      document_number: blank_to_nil(params["document_number"]),
      customer_id: blank_to_nil(params["customer_id"]),
      status: status,
      approval_status: approval_status,
      currency: params["currency"],
      total_amount: total_amount,
      subtotal: total_amount,
      tax_amount: Decimal.new(0),
      discount_amount: Decimal.new(0),
      issued_at: parse_datetime(params["issued_at"]),
      metadata: %{}
    }

    operation = fn ->
      with {:ok, sales_order} <-
             Procurement.create_manual_sales_order(attrs, tenant: tenant.id, actor: actor),
           {:ok, _version} <-
             create_version_and_lines(tenant, sales_order, params, lines, total_amount, actor) do
        {:ok, sales_order}
      end
    end

    Repo.transact(fn -> Repo.with_tenant(tenant.id, operation) end)
  end

  defp current_form_data(socket) do
    form = socket.assigns.form

    cond do
      is_map(form.params) and map_size(form.params) > 0 -> form.params
      is_map(form.source) -> form.source
      true -> default_form_data(socket.assigns.selected_tenant.functional_currency)
    end
  end

  defp status_atom(nil), do: :draft
  defp status_atom(status) when is_atom(status), do: status
  defp status_atom("draft"), do: :draft
  defp status_atom("open"), do: :open
  defp status_atom("closed"), do: :closed
  defp status_atom("void"), do: :void
  defp status_atom(_), do: :draft

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp parse_datetime(nil), do: nil
  defp parse_datetime(""), do: nil

  defp parse_datetime(value) when is_binary(value) do
    with {:ok, date} <- Date.from_iso8601(value),
         {:ok, datetime} <- DateTime.new(date, ~T[00:00:00], "Etc/UTC") do
      datetime
    else
      _ -> nil
    end
  end

  defp create_version_and_lines(tenant, sales_order, params, lines, total, actor) do
    canonical = build_canonical_struct(sales_order, params, lines, total)

    VersionedLineItems.persist_canonical(sales_order, tenant.id, canonical, actor: actor)
  end

  defp build_canonical_struct(sales_order, params, lines, total) do
    line_items =
      DocumentFormHelpers.product_lines(
        lines,
        params["currency"] || sales_order.currency,
        fn attrs, line ->
          dimensions = DocumentLine.accounting_dimensions(line["dimensions"] || %{})
          struct!(CanonicalSalesOrder.LineItem, Map.put(attrs, :dimensions, dimensions))
        end
      )

    %CanonicalSalesOrder{
      id: sales_order.document_number || sales_order.source_id,
      source_id: sales_order.source_id,
      source_system: sales_order.source_system || "manual",
      currency: sales_order.currency,
      total_amount: total,
      status: to_string(sales_order.status),
      approval_status: to_string(sales_order.approval_status),
      issued_at: sales_order.issued_at,
      customer_id: sales_order.customer_id,
      document_number: sales_order.document_number,
      line_items: line_items,
      metadata: %{}
    }
  end
end

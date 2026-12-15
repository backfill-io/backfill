# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SalesReceiptLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2, put_flash: 3]
  use BackfillWeb, :verified_routes
  alias Backfill.Documents.RecordDisplay
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Ledger
  alias Backfill.Finance.SalesList
  alias BackfillWeb.Canonical.SalesReceiptLive.Views
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers
  alias BackfillWeb.Live.Canonical.DocumentLineItems
  import BackfillWeb.Helpers.ListPage.Parsing, only: [presence: 1]

  # ============================================================================
  # Data Loading
  # ============================================================================

  def load_editor_options(socket) do
    socket
    |> DocumentFormHelpers.load_item_and_dimension_options()
    |> load_revenue_account_options()
    |> load_deposit_account_options()
  end

  defp load_revenue_account_options(socket) do
    tenant = socket.assigns.tenant

    case Ledger.list_canonical_accounts(tenant: tenant.id, actor: socket.assigns[:actor]) do
      {:ok, accounts} ->
        options =
          accounts
          |> Enum.sort_by(& &1.code)
          |> AccountOptions.hierarchical_account_options(filter_types: ["revenue"])

        assign(socket, :revenue_account_options, options)

      {:error, _} ->
        assign(socket, :revenue_account_options, [])
    end
  end

  defp load_deposit_account_options(socket) do
    options =
      AccountOptions.cash_account_options(socket.assigns.tenant.id, socket.assigns[:actor])

    assign(socket, :deposit_account_options, options)
  end

  def build_export_query(socket) do
    Pagination.query(socket, :sales_receipts, &SalesList.sales_receipts/4)
  end

  def load_sales_receipts(socket) do
    tenant = socket.assigns.tenant

    Pagination.load(
      socket,
      build_export_query(socket),
      [sales_receipts: [], sales_receipt_rows: %{}],
      fn socket, sales_receipts ->
        sales_receipt_rows =
          sales_receipts
          |> SalesList.sales_receipt_rows(tenant.id, socket.assigns[:actor])
          |> Map.new()

        socket
        |> assign(:sales_receipts, sales_receipts)
        |> assign(:sales_receipt_rows, sales_receipt_rows)
      end
    )
  end

  def load_sales_receipt_detail(socket, receipt_id) do
    tenant = socket.assigns.tenant

    with {:ok, receipt} <-
           Finance.get_sales_receipt(receipt_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(receipt.id, tenant.id, actor: socket.assigns.actor) do
      socket
      |> assign(:active_tab, "overview")
      |> DocumentDetail.assign_detail(detail, :selected_sales_receipt, receipt)
      |> assign(
        :page_title,
        "Sales Receipt • #{RecordDisplay.label(receipt)}"
      )
      |> DocumentDetail.assign_lines(detail, :line_items, :receipt_detail_calculation)
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Sales Receipts")
        |> assign(:selected_sales_receipt, nil)
        |> assign(:versions, [])
        |> assign(:journal_entries, [])
        |> assign(:related_documents, [])
        |> assign(:line_items, [])
        |> assign(:receipt_detail_calculation, nil)
    end
  end

  def prefill_duplicate(socket, receipt, lines) do
    %{revenue_account_options: revenue, deposit_account_options: deposits} = socket.assigns

    fields = %{
      "currency" => receipt.currency,
      "category" => receipt.category,
      "description" => receipt.description
    }

    socket
    |> DocumentEditor.prefill(fields, ensure_line_keys(lines))
    |> assign(
      customer_id: receipt.customer_id,
      revenue_account_id: AccountOptions.available_id(revenue, receipt.revenue_account_id),
      deposit_account_id: AccountOptions.available_id(deposits, receipt.deposit_account_id)
    )
  end

  def load_sales_receipt_for_edit(socket, receipt_id) do
    tenant = socket.assigns.tenant

    case Finance.get_sales_receipt(receipt_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, receipt} ->
        form_data = %{
          "document_number" => receipt.document_number,
          "receipt_date" =>
            if(receipt.receipt_date, do: Date.to_iso8601(receipt.receipt_date), else: ""),
          "currency" => receipt.currency,
          "category" => receipt.category,
          "description" => receipt.description
        }

        line_items =
          DocumentLineItems.load_for_edit(receipt.id, tenant.id,
            actor: socket.assigns.actor,
            empty_line_fun: &LineItemsEditor.initial_line_item/0
          )
          |> ensure_line_keys()

        socket
        |> DocumentEditor.edit_form(:selected_sales_receipt, receipt, form_data)
        |> assign(:revenue_account_id, receipt.revenue_account_id)
        |> assign(:deposit_account_id, receipt.deposit_account_id)
        |> assign(:customer_id, receipt.customer_id)
        |> assign(:line_items, line_items)

      {:error, _} ->
        socket
        |> put_flash(:error, "Sales receipt not found")
        |> push_navigate(to: ~p"/sales-receipts")
    end
  end

  def group_records(records, nil), do: records

  def group_records(records, "category") do
    Enum.group_by(records, fn r -> Views.format_category(r.category) end)
  end

  def group_records(records, "approval_status") do
    Enum.group_by(records, fn r ->
      String.capitalize(to_string(r.approval_status || "unknown"))
    end)
  end

  def group_records(records, _), do: records

  def ensure_line_keys(lines) do
    Enum.map(lines, fn line ->
      line_key =
        presence(line["line_key"]) || presence(line["id"]) || presence(line["line_ref"]) ||
          Ecto.UUID.generate()

      line
      |> Map.put("id", line_key)
      |> Map.put("line_key", line_key)
    end)
  end
end

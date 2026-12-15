# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorBillLive.Data do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 1]
  import Phoenix.LiveView, only: [push_patch: 2, put_flash: 3]
  use BackfillWeb, :verified_routes
  require Ash.Query
  alias Ash.Query
  alias Backfill.Domains.Procurement
  alias Backfill.Finance.DirectoryList
  alias Backfill.Finance.PurchasingList
  alias Backfill.Resources.Finance.Vendor
  alias BackfillWeb.Components.LineItemsEditor
  alias BackfillWeb.Helpers.AccountOptions
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.ListPage.Pagination
  alias BackfillWeb.Live.Canonical.DocumentEditor
  alias BackfillWeb.Live.Canonical.DocumentLineItems

  # ============================================================================
  # Data Loading
  # ============================================================================

  def build_export_query(socket) do
    Pagination.query(socket, :vendor_bills, &PurchasingList.vendor_bills/4)
  end

  def load_bills(socket) do
    Pagination.load(socket, build_export_query(socket), [bills: [], vendors: []], fn socket,
                                                                                     bills ->
      vendors =
        DirectoryList.page_parties(
          Vendor,
          socket.assigns.tenant.id,
          socket.assigns.actor,
          Enum.map(bills, & &1.vendor_id)
        )

      socket |> assign(:bills, bills) |> assign(:vendors, vendors)
    end)
  end

  def load_bill_detail(socket, bill_id) do
    tenant = socket.assigns.tenant

    with {:ok, bill} <-
           Procurement.get_canonical_vendor_bill(bill_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(bill.id, tenant.id, actor: socket.assigns.actor) do
      bill_payments = load_bill_payments(bill.id, tenant.id, socket.assigns[:actor])
      line_items = DocumentLineItems.for_detail(detail)

      socket
      |> DocumentDetail.assign_detail(detail, :selected_bill, bill)
      |> assign(:page_title, DocumentReference.title(bill, :vendor_bill))
      |> assign(
        :bill_vendor,
        DirectoryList.selected_party(
          :bill_vendor,
          tenant.id,
          socket.assigns.actor,
          bill.vendor_id
        )
      )
      |> assign(:bill_payments, bill_payments)
      |> assign(:bill_line_items, line_items)
      |> assign(
        :bill_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Vendor Bills")
        |> assign(:selected_bill, nil)
        |> assign(:bill_line_items, [])
        |> assign(:bill_detail_calculation, nil)
    end
  end

  def load_account_options(socket) do
    tenant = socket.assigns.tenant

    accounts =
      Backfill.Resources.Finance.Account
      |> Query.for_read(:read, %{}, actor: socket.assigns[:actor], tenant: tenant.id)
      |> Query.filter(active == true)
      |> Query.sort(code: :asc)
      |> Ash.read!()

    assign(socket, :account_options, AccountOptions.hierarchical_account_options(accounts))
  end

  def load_bill_for_edit(socket, bill_id) do
    case Procurement.get_canonical_vendor_bill(bill_id,
           tenant: socket.assigns.tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, bill} ->
        bill_date = bill.bill_date || bill.document_date

        form_data = %{
          "vendor_id" => bill.vendor_id,
          "document_number" => bill.document_number,
          "currency" => bill.currency,
          "bill_date" => bill_date && Date.to_iso8601(bill_date),
          "due_date" => bill.due_date && Date.to_iso8601(bill.due_date),
          "approval_status" => bill.approval_status
        }

        lines =
          DocumentLineItems.load_for_edit(bill.id, socket.assigns.tenant.id,
            actor: socket.assigns.actor,
            empty_line_fun: fn -> LineItemsEditor.initial_line_item(0) end
          )
          |> DocumentLineItems.identify_lines()

        socket
        |> assign(:form_mode, :edit)
        |> assign(:form, to_form(form_data))
        |> assign(:editing_bill, bill)
        |> assign(:line_items, lines)
        |> assign(:selected_id, bill_id)

      {:error, _} ->
        socket
        |> put_flash(:error, "Bill not found")
        |> push_patch(to: ~p"/vendor-bills")
    end
  end

  def prefill_duplicate(socket, bill, lines) do
    vendor =
      DirectoryList.selected_party(
        :bill_vendor,
        socket.assigns.tenant.id,
        socket.assigns.actor,
        bill.vendor_id
      )

    fields = %{
      "vendor_id" => if(vendor, do: vendor.id, else: ""),
      "currency" => bill.currency,
      "due_date" => duplicate_due_date(bill, socket.assigns.form.params["bill_date"])
    }

    DocumentEditor.prefill(socket, fields, DocumentLineItems.identify_lines(lines))
  end

  defp duplicate_due_date(bill, new_date) do
    with %Date{} = start <- bill.bill_date || bill.document_date,
         %Date{} = due <- bill.due_date,
         days when days >= 0 <- Date.diff(due, start) do
      new_date |> Date.from_iso8601!() |> Date.add(days) |> Date.to_iso8601()
    else
      _ -> ""
    end
  end

  def maybe_load_from_po(socket, %{"duplicate_from" => _}), do: socket

  def maybe_load_from_po(socket, %{"from_po" => po_id}) when po_id != "" do
    load_bill_from_po(socket, po_id)
  end

  def maybe_load_from_po(socket, _params), do: socket

  defp load_bill_from_po(socket, po_id) do
    tenant = socket.assigns.tenant

    case Procurement.get_canonical_purchase_order(po_id,
           tenant: tenant.id,
           actor: socket.assigns[:actor]
         ) do
      {:ok, po} ->
        line_items =
          DocumentLineItems.load_for_edit(po.id, tenant.id,
            dimension_keys: :accounting,
            actor: socket.assigns[:actor],
            empty_line_fun: &LineItemsEditor.initial_line_item/0
          )
          |> DocumentLineItems.identify_lines()

        form_data = %{
          "vendor_id" => po.vendor_id || "",
          "document_number" => "",
          "currency" => po.currency,
          "bill_date" => Date.to_iso8601(Date.utc_today()),
          "due_date" => ""
        }

        socket
        |> assign(:form, to_form(form_data))
        |> assign(:line_items, line_items)
        |> assign(:from_po_id, po.id)

      {:error, _} ->
        put_flash(socket, :error, "Purchase order not found")
    end
  end

  defp load_bill_payments(bill_id, tenant_id, actor) do
    Backfill.Resources.Finance.BillPayment
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(bill_id == ^bill_id)
    |> Query.sort(payment_date: :desc)
    |> Ash.read!()
  rescue
    _ -> []
  end

  def group_records(records, nil), do: records

  def group_records(records, "vendor_id") do
    Enum.group_by(records, & &1.vendor_id)
  end

  def group_records(records, "approval_status") do
    Enum.group_by(records, fn r -> r.approval_status || "unknown" end)
  end

  def group_records(records, "month") do
    Enum.group_by(records, fn r ->
      case r.document_date || r.bill_date do
        %Date{} = d -> Calendar.strftime(d, "%B %Y")
        _ -> "Unknown"
      end
    end)
  end

  def group_records(records, _), do: records
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorBillLive.Views do
  @moduledoc false
  use BackfillWeb, :html

  alias BackfillWeb.Canonical.VendorBillLive.Data
  alias BackfillWeb.Canonical.VendorBillLive.EditorForm
  alias BackfillWeb.Canonical.VendorCreditLive.FromBill
  alias BackfillWeb.Components.ActivityTab
  alias BackfillWeb.Components.DocumentTable
  alias BackfillWeb.Components.JournalEntriesTab
  alias BackfillWeb.Components.ListPage.BulkActionModal
  alias BackfillWeb.Components.ListPage.DataTable
  alias BackfillWeb.Components.ListPage.DetailPane
  alias BackfillWeb.Components.ListPage.DetailPaneFooter
  alias BackfillWeb.Components.ListPage.Layout, as: ListPageLayout
  alias BackfillWeb.Components.ListPage.TableFilters
  alias BackfillWeb.Components.PartyCreatorPane
  alias BackfillWeb.Components.RecordPage
  alias BackfillWeb.Components.RelatedTab
  alias BackfillWeb.Components.TransactionTotalsPanel
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.ListConfigs.VendorBillListConfig
  import BackfillWeb.Live.Canonical.DocumentFormHelpers, only: [format_date: 1]
  import BackfillWeb.Components.StatusBadge

  import BackfillWeb.Helpers.Formatting,
    only: [format_currency: 2, format_datetime: 1, format_source: 1, format_payment_method: 1]

  embed_templates("page.html")

  def render(assigns) do
    visible_cols =
      Enum.filter(assigns.all_columns, fn col ->
        col.id in assigns.visible_columns
      end)

    assigns = assign(assigns, :visible_cols, visible_cols)

    page(assigns)
  end

  attr(:bill, :map, required: true)
  attr(:credit?, :boolean, required: true)
  attr(:duplicate?, :boolean, required: true)
  attr(:void?, :boolean, required: true)

  defp bill_menu(assigns) do
    ~H"""
    <div :if={@credit? or @duplicate? or @void?} class="dropdown dropdown-end">
      <button type="button" tabindex="0" aria-label="More bill actions" class="btn btn-ghost btn-sm btn-square">
        <.icon name="hero-ellipsis-horizontal" class="size-5" />
      </button>
      <ul tabindex="0" class="dropdown-content menu p-2 shadow-lg bg-base-100 rounded-box w-48 z-30 border border-neutral">
        <li :if={@credit?}>
          <.link id="create-vendor-credit" navigate={~p"/vendor-credits/new?from_bill=#{@bill.id}"} class="no-underline text-base-content">
            <span class="hero-receipt-refund size-4" /> Create Credit
          </.link>
        </li>
        <li :if={@duplicate?}>
          <.link navigate={~p"/vendor-bills/new?duplicate_from=#{@bill.id}"} class="no-underline text-base-content">
            <span class="hero-document-duplicate size-4" /> Duplicate
          </.link>
        </li>
        <li :if={@void?}>
          <button
            id="void-vendor-bill"
            type="button"
            phx-click="void_bill"
            phx-value-id={@bill.id}
            data-confirm="Void this bill? This cannot be undone."
            class="text-warning"
          >
            <span class="hero-no-symbol size-4" /> Void
          </button>
        </li>
      </ul>
    </div>
    """
  end

  attr(:bill, :map, required: true)
  attr(:visible_columns, :list, required: true)
  attr(:vendors, :list, required: true)

  defp bill_cells(assigns) do
    ~H"""
    <%= for col_id <- @visible_columns do %>
      <td class={["px-4 py-2 text-sm", column_align_class(col_id), bill_column_class(@bill, col_id)]}>
        <.bill_cell bill={@bill} column={col_id} vendors={@vendors} />
      </td>
    <% end %>
    """
  end

  attr(:bill, :map, required: true)
  attr(:column, :string, required: true)
  attr(:vendors, :list, required: true)

  defp bill_cell(%{column: "document_date"} = assigns) do
    ~H"""
    <span>{format_date(@bill.document_date || @bill.bill_date)}</span>
    """
  end

  defp bill_cell(%{column: "vendor"} = assigns) do
    ~H"""
    <span>{get_vendor_name(@bill, @vendors)}</span>
    """
  end

  defp bill_cell(%{column: "due_date"} = assigns) do
    ~H"""
    <span>
      {format_date(@bill.due_date)}
      {if overdue?(@bill), do: " (overdue)"}
    </span>
    """
  end

  defp bill_cell(%{column: "amount_remaining"} = assigns) do
    ~H"""
    <span class="tabular-nums">{format_currency(@bill.amount_remaining, @bill.currency)}</span>
    """
  end

  defp bill_cell(assigns) do
    ~H"""
    <DocumentTable.cell document={@bill} column={@column} />
    """
  end

  defp bill_column_class(bill, "due_date") do
    if overdue?(bill), do: "text-error font-medium", else: nil
  end

  defp bill_column_class(_bill, _column), do: nil

  defp column_align_class("total_amount"), do: "text-right"
  defp column_align_class("amount_remaining"), do: "text-right"
  defp column_align_class(_), do: nil

  # ============================================================================
  # Tab Components
  # ============================================================================

  attr(:bill, :map, required: true)
  attr(:vendor, :map, default: nil)
  attr(:line_items, :list, default: [])

  defp overview_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
        <h3 class="text-sm font-medium text-base-content mb-4">Bill Details</h3>
        <dl class="grid grid-cols-2 gap-4 text-sm">
          <div>
            <dt class="text-base-content/60">Vendor</dt>
            <dd class="font-medium">
              <%= if @vendor do %>
                <.link
                  navigate={~p"/vendors/#{@vendor.id}"}
                  class="text-sm text-primary hover:underline"
                >
                  {@vendor.name}
                </.link>
              <% else %>
                {get_vendor_name(@bill, [])}
              <% end %>
            </dd>
          </div>
          <div>
            <dt class="text-base-content/60">Bill Date</dt>
            <dd>{format_date(@bill.document_date || @bill.bill_date)}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Bill Number</dt>
            <dd class="font-medium">{DocumentReference.visible(@bill.document_number) || "-"}</dd>
          </div>
          <div>
            <dt class="text-base-content/60">Due Date</dt>
            <dd class={overdue?(@bill) && "text-error font-medium"}>
              {format_date(@bill.due_date)}
              {if overdue?(@bill), do: "(overdue)"}
            </dd>
          </div>
        </dl>

        <.document_addresses document={@bill} />
      </div>

      <DocumentTable.line_items lines={@line_items} currency={@bill.currency} />
    </div>
    """
  end

  # Older records can have a direct bill_id without any settlement edges.
  # An existing edge (including a withdrawn one) supersedes that pointer.
  defp legacy_payments(assigns) do
    linked =
      for %{source_document_type: "bill_payment", source_document_id: id} <- assigns.related,
          into: MapSet.new(),
          do: id

    assigns =
      assign(
        assigns,
        :payments,
        Enum.reject(assigns.bill_payments, &MapSet.member?(linked, &1.id))
      )

    ~H"""
    <.link
      :for={payment <- @payments}
      navigate={~p"/bill-payments/#{payment.id}"}
      class="group mt-4 flex flex-wrap items-center justify-between gap-3 bg-base-200/30 rounded-lg border border-neutral p-4 hover:bg-base-200/70"
    >
      <div>
        <span class="text-primary font-medium group-hover:underline">
          {DocumentReference.title(payment, :bill_payment)}
        </span>
        <div class="text-sm text-base-content/60">
          <span :if={DocumentReference.reference(payment)}>{format_date(payment.payment_date)}</span>
          <span :if={payment.payment_method}>via {format_payment_method(payment.payment_method)}</span>
        </div>
      </div>
      <div class="flex items-center gap-3">
        <span class="font-medium tabular-nums">
          {format_currency(payment.amount, payment.currency)}
        </span>
        <.status_badge status={payment.status} />
      </div>
    </.link>
    """
  end

  defp bill_summary_panel(assigns) do
    # Vendor credits update the bill without creating bill payment rows.
    total_paid =
      assigns.bill.amount_paid ||
        Enum.reduce(assigns.bill_payments, Decimal.new(0), fn
          %{status: :completed, amount: amount}, total -> Decimal.add(total, amount)
          _, total -> total
        end)

    balance = assigns.bill.amount_remaining || Decimal.sub(assigns.bill.total_amount, total_paid)

    assigns =
      assigns
      |> assign(:total_paid, total_paid)
      |> assign(:balance, balance)

    ~H"""
    <div class="bg-base-200/50 rounded-lg border border-neutral overflow-hidden">
      <div class="px-4 py-3 border-b border-neutral bg-base-200/50">
        <h3 class="text-sm font-medium text-base-content">Summary</h3>
      </div>
      <div class="p-4 space-y-3 text-sm">
        <div class="flex justify-between">
          <span class="text-base-content/60">Status</span>
          <.status_badge status={@bill.approval_status} />
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Source</span>
          <span>{format_source(@bill.source_system)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Paid</span>
          <span class="text-success">{format_currency(@total_paid, @bill.currency)}</span>
        </div>
        <div class="flex justify-between font-medium border-t border-neutral pt-2">
          <span class="text-base-content/60">Balance</span>
          <span class={Decimal.positive?(@balance) && "text-warning"}>
            {format_currency(@balance, @bill.currency)}
          </span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Created</span>
          <span>{format_datetime(@bill.inserted_at)}</span>
        </div>
        <div class="flex justify-between">
          <span class="text-base-content/60">Updated</span>
          <span>{format_datetime(@bill.updated_at)}</span>
        </div>
      </div>
    </div>
    """
  end

  defp overdue?(%{payment_status: status}) when status in ["paid", :paid], do: false
  defp overdue?(%{due_date: nil}), do: false

  defp overdue?(%{due_date: due_date}) do
    Date.compare(due_date, Date.utc_today()) == :lt
  end

  def find_vendor(%{vendor_id: vendor_id}, vendors) when is_binary(vendor_id) do
    Enum.find(vendors, &(&1.id == vendor_id))
  end

  def find_vendor(_, _), do: nil

  defp get_vendor_name(bill, vendors) do
    case find_vendor(bill, vendors) do
      nil when is_binary(bill.vendor_id) -> "Vendor unavailable"
      nil -> "-"
      vendor -> vendor.name || "Vendor unavailable"
    end
  end

  defp bill_display(bill) do
    DocumentReference.label(bill, :vendor_bill)
  end
end

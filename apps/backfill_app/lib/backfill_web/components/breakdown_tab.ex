# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.BreakdownTab do
  @moduledoc """
  Component for displaying a payout's constituent records (charges, fees, refunds, etc.)
  grouped by category with a verification summary.
  """
  use Phoenix.Component

  alias Backfill.Documents.RecordDisplay
  alias Phoenix.LiveView.JS

  import BackfillWeb.Helpers.Formatting, only: [format_currency: 2]

  attr(:payout, :map, required: true)
  attr(:breakdown, :map, default: nil)

  def render(%{payout: %{reconciled: false}} = assigns) do
    manual? = get_in(assigns.payout.metadata, ["automatic"]) == false

    assigns = assign(assigns, :manual, manual?)

    ~H"""
    <div class="flex flex-col items-center justify-center py-12 text-center">
      <%= if @manual do %>
        <span class="hero-hand-raised size-8 text-base-content/30 mb-3" />
        <p class="text-sm font-medium text-base-content/60">Manual payout</p>
        <p class="text-xs text-base-content/40 mt-1">
          Transaction history is not available for manual payouts in Stripe
        </p>
      <% else %>
        <span class="hero-clock size-8 text-base-content/30 mb-3" />
        <p class="text-sm font-medium text-base-content/60">Not yet reconciled</p>
        <p class="text-xs text-base-content/40 mt-1">
          Balance transactions will be available after reconciliation
        </p>
      <% end %>
    </div>
    """
  end

  def render(%{breakdown: nil} = assigns) do
    ~H"""
    <div class="flex items-center justify-center py-12">
      <span class="loading loading-spinner loading-md text-primary" />
    </div>
    """
  end

  def render(assigns) do
    categories = build_categories(assigns.breakdown, assigns.payout)
    verification = build_verification(assigns.breakdown, assigns.payout)
    total_records = Enum.reduce(categories, 0, fn cat, acc -> acc + cat.count end)

    assigns =
      assigns
      |> assign(:categories, categories)
      |> assign(:verification, verification)
      |> assign(:total_records, total_records)

    ~H"""
    <div class="space-y-4">
      <.verification_bar verification={@verification} currency={@payout.currency} />

      <%= if @total_records == 0 do %>
        <div class="flex flex-col items-center justify-center py-8 text-center">
          <span class="hero-inbox size-8 text-base-content/30 mb-3" />
          <p class="text-sm text-base-content/50">No constituent records found</p>
        </div>
      <% else %>
        <%= for category <- @categories do %>
          <%= if category.count > 0 do %>
            <.category_section category={category} currency={@payout.currency} />
          <% end %>
        <% end %>
      <% end %>
    </div>
    """
  end

  # ============================================================================
  # Verification Summary Bar
  # ============================================================================

  attr(:verification, :map, required: true)
  attr(:currency, :string, required: true)

  defp verification_bar(assigns) do
    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral p-4">
      <div class="flex items-center justify-between mb-3">
        <h3 class="text-sm font-medium text-base-content">Verification</h3>
        <%= if @verification.balanced do %>
          <span class="px-2 py-0.5 text-xs font-medium rounded-full bg-success/20 text-success">
            Balanced
          </span>
        <% else %>
          <span class="px-2 py-0.5 text-xs font-medium rounded-full bg-warning/20 text-warning">
            Discrepancy: {format_amount(@verification.discrepancy, @currency)}
          </span>
        <% end %>
      </div>
      <div class="grid grid-cols-3 gap-4 text-sm">
        <div>
          <dt class="text-base-content/60 text-xs">Expected Gross</dt>
          <dd class="font-medium font-mono">{format_amount(@verification.expected_gross, @currency)}</dd>
        </div>
        <div>
          <dt class="text-base-content/60 text-xs">Computed Gross</dt>
          <dd class="font-medium font-mono">{format_amount(@verification.computed_gross, @currency)}</dd>
        </div>
        <div>
          <dt class="text-base-content/60 text-xs">Expected Net</dt>
          <dd class="font-medium font-mono">{format_amount(@verification.expected_net, @currency)}</dd>
        </div>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Category Section
  # ============================================================================

  attr(:category, :map, required: true)
  attr(:currency, :string, required: true)

  defp category_section(assigns) do
    section_id = "breakdown-#{assigns.category.id}"
    default_expanded = assigns.category.count < 20
    assigns = assign(assigns, :section_id, section_id)
    assigns = assign(assigns, :default_expanded, default_expanded)

    ~H"""
    <div class="bg-base-200/30 rounded-lg border border-neutral overflow-hidden">
      <button
        type="button"
        class="w-full px-4 py-3 flex items-center justify-between hover:bg-base-200/50 transition"
        phx-click={JS.toggle(to: "##{@section_id}")}
      >
        <div class="flex items-center gap-2">
          <span class={[@category.icon, "size-4 text-base-content/60"]} />
          <span class="text-sm font-medium text-base-content">{@category.label}</span>
          <span class="px-1.5 py-0.5 rounded-full text-xs bg-base-300 text-base-content/60">
            {@category.count}
          </span>
        </div>
        <span class="font-mono text-sm font-medium text-base-content">
          {format_amount(@category.total, @currency)}
        </span>
      </button>

      <div id={@section_id} class={[!@default_expanded && "hidden"]}>
        <div class="border-t border-neutral">
          <table class="w-full text-sm">
            <thead>
              <tr class="text-xs text-base-content/60 uppercase tracking-wider">
                <th class="text-left px-4 py-2">Record</th>
                <th class="text-right px-4 py-2">Amount</th>
                <th class="text-left px-4 py-2">{@category.type_column_label}</th>
                <th class="text-left px-4 py-2">Date</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-neutral/50">
              <%= for record <- @category.records do %>
                <tr class="hover:bg-base-200/30">
                  <td class="px-4 py-2">
                    <%= if record.link do %>
                      <.link
                        navigate={record.link}
                        class="text-primary hover:underline font-mono text-xs"
                      >
                        {record.display_id}
                      </.link>
                    <% else %>
                      <span class="font-mono text-xs">{record.display_id}</span>
                    <% end %>
                  </td>
                  <td class="px-4 py-2 text-right font-mono">
                    {format_amount(record.amount, @currency)}
                  </td>
                  <td class="px-4 py-2 text-xs">{record.type_value}</td>
                  <td class="px-4 py-2 text-xs text-base-content/60">{record.date}</td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Data Builders
  # ============================================================================

  defp build_categories(breakdown, _payout) do
    [
      build_category(
        "payments",
        "Charges & Payments",
        "hero-credit-card",
        "Status",
        breakdown.payments,
        fn p ->
          %{
            display_id: RecordDisplay.label(p),
            amount: p.amount,
            type_value: p.status || "-",
            date: format_date(p.occurred_at || p.inserted_at),
            link: "/payments/#{p.id}"
          }
        end
      ),
      build_category(
        "refunds",
        "Refunds",
        "hero-receipt-refund",
        "Status",
        breakdown.refund_receipts,
        fn r ->
          %{
            display_id: RecordDisplay.label(r),
            amount: r.total_amount,
            type_value: r.status || "-",
            date: format_date(r.refund_date || r.inserted_at),
            link: nil
          }
        end
      ),
      build_category(
        "fees",
        "Stripe Fees",
        "hero-banknotes",
        "Type",
        breakdown.stripe_fees,
        fn f ->
          %{
            display_id: RecordDisplay.label(f),
            amount: f.amount,
            type_value: f.fee_type || "-",
            date: format_date(f.inserted_at),
            link: nil
          }
        end
      ),
      build_category(
        "disputes",
        "Disputes",
        "hero-shield-exclamation",
        "Status",
        breakdown.disputes,
        fn d ->
          %{
            display_id: RecordDisplay.label(d),
            amount: d.amount,
            type_value: d.status || "-",
            date: format_date(d.created_at || d.inserted_at),
            link: nil
          }
        end
      ),
      build_category(
        "adjustments",
        "Adjustments",
        "hero-adjustments-horizontal",
        "Type",
        breakdown.adjustments,
        fn a ->
          %{
            display_id: RecordDisplay.label(a),
            amount: a.amount,
            type_value: a.adjustment_type || "-",
            date: format_date(a.inserted_at),
            link: nil
          }
        end
      ),
      build_category(
        "transfers",
        "Transfers",
        "hero-arrows-right-left",
        "Destination",
        breakdown.transfers,
        fn t ->
          %{
            display_id: RecordDisplay.label(t),
            amount: t.amount,
            type_value: t.destination_account_id || "-",
            date: format_date(t.created_at || t.inserted_at),
            link: nil
          }
        end
      ),
      build_category(
        "other",
        "Other",
        "hero-ellipsis-horizontal",
        "Type",
        breakdown.payout_reversals ++
          breakdown.application_fees ++
          breakdown.topups ++
          breakdown.reserve_transactions ++
          breakdown.contributions,
        fn r ->
          %{
            display_id: RecordDisplay.label(r),
            amount: Map.get(r, :amount) || Map.get(r, :total_amount),
            type_value: other_type_label(r),
            date: format_date(Map.get(r, :created_at) || r.inserted_at),
            link: nil
          }
        end
      )
    ]
  end

  defp build_category(id, label, icon, type_column_label, records, mapper) do
    mapped = Enum.map(records, mapper)

    total =
      Enum.reduce(mapped, Decimal.new(0), fn r, acc ->
        if r.amount, do: Decimal.add(acc, r.amount), else: acc
      end)

    %{
      id: id,
      label: label,
      icon: icon,
      type_column_label: type_column_label,
      records: mapped,
      count: length(mapped),
      total: total
    }
  end

  defp other_type_label(%Backfill.Resources.Finance.PayoutReversal{}), do: "Payout Reversal"
  defp other_type_label(%Backfill.Resources.Finance.ApplicationFee{}), do: "Application Fee"
  defp other_type_label(%Backfill.Resources.Finance.Topup{}), do: "Topup"
  defp other_type_label(%Backfill.Resources.Finance.ReserveTransaction{}), do: "Reserve"
  defp other_type_label(%Backfill.Resources.Finance.Contribution{}), do: "Contribution"
  defp other_type_label(_), do: "-"

  defp build_verification(breakdown, payout) do
    zero = Decimal.new(0)

    expected_gross = payout.gross_amount || zero
    expected_net = payout.amount || zero

    payment_total = sum_amounts(breakdown.payments, :amount)
    refund_total = sum_amounts(breakdown.refund_receipts, :total_amount)
    fee_total = sum_amounts(breakdown.stripe_fees, :amount)
    dispute_total = sum_amounts(breakdown.disputes, :amount)
    adjustment_total = sum_amounts(breakdown.adjustments, :amount)
    transfer_total = sum_amounts(breakdown.transfers, :amount)

    other_total =
      sum_amounts(breakdown.payout_reversals, :amount)
      |> Decimal.add(sum_amounts(breakdown.application_fees, :amount))
      |> Decimal.add(sum_amounts(breakdown.topups, :amount))
      |> Decimal.add(sum_amounts(breakdown.reserve_transactions, :amount))
      |> Decimal.add(sum_amounts(breakdown.contributions, :amount))

    computed_gross =
      payment_total
      |> Decimal.add(refund_total)
      |> Decimal.add(dispute_total)
      |> Decimal.add(adjustment_total)
      |> Decimal.add(transfer_total)
      |> Decimal.add(other_total)

    discrepancy = Decimal.sub(expected_gross, computed_gross)
    balanced = Decimal.compare(discrepancy, zero) == :eq

    %{
      expected_gross: expected_gross,
      expected_net: expected_net,
      computed_gross: computed_gross,
      fee_total: fee_total,
      discrepancy: discrepancy,
      balanced: balanced
    }
  end

  defp sum_amounts(records, field) do
    Enum.reduce(records, Decimal.new(0), fn r, acc ->
      val = Map.get(r, field)
      if val, do: Decimal.add(acc, val), else: acc
    end)
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp format_amount(nil, _), do: "-"
  defp format_amount(amount, currency), do: format_currency(amount, currency)

  defp format_date(nil), do: "-"
  defp format_date(%Date{} = d), do: Calendar.strftime(d, "%b %d, %Y")
  defp format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%b %d, %Y")
  defp format_date(_), do: "-"
end

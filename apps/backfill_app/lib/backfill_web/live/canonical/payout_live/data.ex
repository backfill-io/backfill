# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PayoutLive.Data do
  @moduledoc """
  Data loading, filtering, sorting for PayoutLive.

  All public functions accept a socket and return a socket (no tuple wrapping).
  """
  import Phoenix.Component, only: [assign: 3]

  require Ash.Query

  alias Ash.Query
  alias Backfill.Documents.ListPage
  alias Backfill.Domains.Stripe
  alias Backfill.Resources.Finance
  alias BackfillWeb.Helpers.DocumentDetail
  alias BackfillWeb.Helpers.DocumentTotalsSource
  alias BackfillWeb.Helpers.ListPage.Filtering
  alias BackfillWeb.Helpers.ListPage.Pagination

  # ============================================================================
  # Payout Loading
  # ============================================================================

  def load_payouts(socket) do
    tenant = socket.assigns.tenant

    query =
      Backfill.Resources.Finance.Payout
      |> Query.for_read(:read, %{}, actor: socket.assigns[:actor], tenant: tenant.id)
      |> apply_filters(socket.assigns.filters)
      |> apply_sort(socket.assigns.sort_field, socket.assigns.sort_dir)

    Pagination.load(socket, query, [payouts: [], grouped_payouts: nil], fn socket, payouts ->
      grouped = if socket.assigns.group_by, do: group_payouts(payouts, socket.assigns.group_by)
      socket |> assign(:payouts, payouts) |> assign(:grouped_payouts, grouped)
    end)
  end

  def load_payout_detail(socket, payout_id) do
    tenant = socket.assigns.tenant

    with {:ok, payout} <-
           Stripe.get_canonical_payout(payout_id,
             tenant: tenant.id,
             actor: socket.assigns[:actor]
           ),
         {:ok, detail} <- DocumentDetail.load(payout.id, tenant.id, actor: socket.assigns.actor) do
      linked_payments = load_linked_payments(payout.source_id, tenant.id, socket.assigns[:actor])

      socket
      |> DocumentDetail.assign_detail(detail, :selected_payout, payout)
      |> assign(
        :page_title,
        "Payout • #{payout.source_id || BackfillWeb.Helpers.Formatting.truncate_id(payout.id)}"
      )
      |> assign(:linked_payments, linked_payments)
      |> assign(:payout_breakdown, nil)
      |> assign(
        :payout_detail_calculation,
        DocumentTotalsSource.persisted_calculation(detail.payload)
      )
    else
      {:error, _} ->
        socket
        |> assign(:page_title, "Payouts")
        |> assign(:selected_payout, nil)
        |> assign(:payout_detail_calculation, nil)
    end
  end

  # ============================================================================
  # Linked Payments
  # ============================================================================

  def load_linked_payments(payout_source_id, tenant_id, actor) do
    breakdown_rows(Finance.Payment, [settlement_payout_id: payout_source_id], tenant_id, actor)
  end

  # ============================================================================
  # Counting
  # ============================================================================

  # ============================================================================
  # Filtering & Sorting
  # ============================================================================

  def apply_filters(query, filters) do
    query
    |> maybe_filter_search(filters[:search])
    |> Filtering.filter_status(filters[:status])
    |> maybe_filter_reconciled(filters[:reconciled])
    |> Filtering.filter_datetime_range(:arrival_date, filters[:date_from], filters[:date_to])
  end

  defp maybe_filter_search(query, nil), do: query
  defp maybe_filter_search(query, ""), do: query

  defp maybe_filter_search(query, search) do
    like = "%#{search}%"
    Query.filter(query, ilike(source_id, ^like))
  end

  defp maybe_filter_reconciled(query, nil), do: query
  defp maybe_filter_reconciled(query, ""), do: query
  defp maybe_filter_reconciled(query, "yes"), do: Query.filter(query, reconciled == true)
  defp maybe_filter_reconciled(query, "no"), do: Query.filter(query, reconciled == false)
  defp maybe_filter_reconciled(query, _), do: query

  def apply_sort(query, sort_field, sort_dir) do
    field =
      case sort_field do
        "arrival_date" -> :arrival_date
        "amount" -> :amount
        "inserted_at" -> :inserted_at
        _ -> :arrival_date
      end

    Query.sort(query, [{field, sort_dir}])
  rescue
    ArgumentError -> Query.sort(query, [{:arrival_date, :desc}])
  end

  # ============================================================================
  # Grouping
  # ============================================================================

  def group_payouts(payouts, "status") do
    Enum.group_by(payouts, & &1.status)
  end

  def group_payouts(payouts, "reconciled") do
    Enum.group_by(payouts, fn payout ->
      if payout.reconciled, do: "Reconciled", else: "Pending"
    end)
  end

  def group_payouts(payouts, "month"),
    do: ListPage.group_by_month(payouts, &(&1.arrival_date || &1.inserted_at))

  def group_payouts(payouts, _), do: %{"All" => payouts}

  # ============================================================================
  # Payout Breakdown
  # ============================================================================

  def load_payout_breakdown(socket) do
    payout = socket.assigns.selected_payout

    if payout == nil do
      assign(socket, :payout_breakdown, nil)
    else
      tenant_id = socket.assigns.tenant.id
      actor = socket.assigns[:actor]
      source_id = payout.source_id
      bt_ids = payout.balance_transaction_ids || []

      by_payout = [
        stripe_fees: Finance.StripeFee,
        adjustments: Finance.Adjustment,
        payout_reversals: Finance.PayoutReversal,
        reserve_transactions: Finance.ReserveTransaction,
        topups: Finance.Topup,
        contributions: Finance.Contribution
      ]

      by_transaction = [
        disputes: Finance.Dispute,
        transfers: Finance.Transfer,
        refund_receipts: Finance.RefundReceipt,
        application_fees: Finance.ApplicationFee
      ]

      payout_rows =
        Map.new(by_payout, fn {key, resource} ->
          {key, breakdown_rows(resource, [payout_id: source_id], tenant_id, actor)}
        end)

      transaction_rows =
        Map.new(by_transaction, fn {key, resource} ->
          {key,
           breakdown_rows(resource, [balance_transaction_id: [in: bt_ids]], tenant_id, actor)}
        end)

      breakdown =
        payout_rows
        |> Map.merge(transaction_rows)
        |> Map.put(:payments, load_linked_payments(source_id, tenant_id, actor))

      assign(socket, :payout_breakdown, breakdown)
    end
  end

  defp breakdown_rows(_resource, [balance_transaction_id: [in: []]], _tenant_id, _actor), do: []

  defp breakdown_rows(resource, filters, tenant_id, actor) do
    resource
    |> Query.for_read(:read, %{}, actor: actor, tenant: tenant_id)
    |> Query.filter(^filters)
    |> Ash.read!()
  rescue
    _ -> []
  end
end

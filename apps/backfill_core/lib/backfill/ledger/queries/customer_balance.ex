# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.CustomerBalance do
  @moduledoc """
  Query helpers for per-customer AR balance.

  Offsets invoice balances with unused credit memos and unapplied receipts
  in the same transaction currency.
  """

  import Ecto.Query, only: [from: 2]

  alias Backfill.Finance.PaymentApplications
  alias Backfill.Ledger.Queries.CounterpartyBalances
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, DocumentEdge}
  alias Backfill.Resources.Finance.CreditMemo
  alias Backfill.Resources.Finance.Invoice
  alias Backfill.Resources.Finance.Payment

  @doc """
  Returns balances in `totals_by_currency`. Scalar totals are nil when more than
  one transaction currency is present; amounts are never implicitly converted.
  """
  @spec balance(binary(), binary()) :: map()
  def balance(tenant_id, customer_id) do
    Repo.with_tenant(tenant_id, fn ->
      CounterpartyBalances.summarize(
        invoice_summary(tenant_id, customer_id),
        unapplied_credit_total(tenant_id, customer_id),
        :total_invoiced,
        unapplied_payments(tenant_id, customer_id)
      )
    end)
  end

  @doc """
  Returns open invoices for a customer, sorted by document_date ascending.
  """
  @spec open_invoices(binary(), binary()) :: [map()]
  def open_invoices(tenant_id, customer_id) do
    Repo.with_tenant(tenant_id, fn ->
      from(i in customer_invoices(tenant_id, customer_id),
        where:
          i.approval_status == ^:approved and i.payment_status in ^[:unpaid, :partially_paid],
        order_by: [asc: i.document_date]
      )
      |> Repo.all()
    end)
  end

  @doc """
  Returns unapplied credit memos for a customer (amount_remaining > 0, not void).
  """
  @spec unapplied_credits(binary(), binary()) :: [map()]
  def unapplied_credits(tenant_id, customer_id) do
    Repo.with_tenant(tenant_id, fn ->
      from(cm in CreditMemo,
        where: cm.tenant_id == ^tenant_id,
        where: cm.customer_id == ^customer_id,
        where: cm.approval_status != :void and cm.application_status != :applied,
        where: cm.amount_remaining > 0,
        select: %{
          id: cm.id,
          document_number: cm.document_number,
          total_amount: cm.total_amount,
          amount_applied: cm.amount_applied,
          amount_remaining: cm.amount_remaining,
          approval_status: cm.approval_status,
          application_status: cm.application_status,
          currency: cm.currency,
          issued_at: cm.issued_at
        },
        order_by: [asc: cm.issued_at]
      )
      |> Repo.all()
    end)
  end

  @doc """
  Returns the count of open invoices for a customer.
  """
  @spec open_invoice_count(binary(), binary()) :: non_neg_integer()
  def open_invoice_count(tenant_id, customer_id) do
    Repo.with_tenant(tenant_id, fn ->
      from(i in Invoice,
        where: i.tenant_id == ^tenant_id,
        where: i.customer_id == ^customer_id,
        where:
          i.approval_status == ^:approved and i.payment_status in ^[:unpaid, :partially_paid],
        select: count(i.id)
      )
      |> Repo.one()
    end)
  end

  # Private helpers

  defp unapplied_payments(tenant_id, customer_id) do
    receipts =
      from(p in Payment,
        left_join: v in CanonicalVersion,
        on:
          v.tenant_id == ^tenant_id and v.document_id == p.id and v.latest and
            v.document_type in ["payment", "finance.payment"],
        where: p.tenant_id == ^tenant_id and p.customer_id == ^customer_id,
        where: p.status == :completed and (is_nil(v.id) or v.version_type != :tombstone),
        select: {map(p, [:id, :amount, :currency, :status, :invoice_id, :metadata]), v.payload}
      )
      |> Repo.all()

    edges = settlement_edges(tenant_id, receipts)

    Enum.reduce(receipts, %{}, fn {payment, payload}, totals ->
      refs =
        PaymentApplications.references(payment, payload || %{}, Map.get(edges, payment.id, []))

      add_payment(totals, payment.currency, PaymentApplications.unapplied(payment, refs))
    end)
  end

  # A missing valuation leaves the entire offset unknown for this currency.
  defp add_payment(totals, currency, nil), do: Map.put(totals, currency, nil)

  defp add_payment(totals, currency, amount) do
    if Decimal.eq?(amount, 0),
      do: totals,
      else: Map.update(totals, currency, amount, &(&1 && Decimal.add(&1, amount)))
  end

  defp settlement_edges(_tenant_id, []), do: %{}

  defp settlement_edges(tenant_id, receipts) do
    ids = Enum.map(receipts, fn {payment, _} -> payment.id end)

    from(e in DocumentEdge,
      where: e.tenant_id == ^tenant_id and e.source_document_id in ^ids,
      where: e.edge_type == :settles and e.target_document_type == "invoice",
      select:
        map(e, [
          :source_document_id,
          :target_document_id,
          :target_document_type,
          :edge_type,
          :metadata
        ])
    )
    |> Repo.all()
    |> Enum.group_by(& &1.source_document_id)
  end

  defp customer_invoices(tenant_id, customer_id) do
    from(i in Invoice,
      where: i.tenant_id == ^tenant_id,
      where: i.customer_id == ^customer_id,
      select: %{
        id: i.id,
        document_number: i.document_number,
        document_date: i.document_date,
        total_amount: i.total_amount,
        amount_paid: i.amount_paid,
        balance_due:
          coalesce(
            i.balance_due,
            fragment("GREATEST(? - COALESCE(?, 0), 0)", i.total_amount, i.amount_paid)
          ),
        approval_status: i.approval_status,
        payment_status: i.payment_status,
        currency: i.currency
      }
    )
  end

  defp invoice_summary(tenant_id, customer_id) do
    invoices = Ecto.Query.subquery(customer_invoices(tenant_id, customer_id))

    from(i in invoices,
      group_by: i.currency,
      select: %{
        currency: i.currency,
        total_invoiced: sum(i.total_amount),
        total_paid: sum(i.amount_paid),
        balance_due:
          sum(
            fragment(
              "CASE WHEN ? = 'approved' AND ? IN ('unpaid', 'partially_paid') THEN ? ELSE 0 END",
              i.approval_status,
              i.payment_status,
              i.balance_due
            )
          )
      }
    )
    |> Repo.all()
  end

  defp unapplied_credit_total(tenant_id, customer_id) do
    from(cm in CreditMemo,
      where: cm.tenant_id == ^tenant_id,
      where: cm.customer_id == ^customer_id,
      where: cm.approval_status != :void and cm.application_status != :applied,
      where: cm.amount_remaining > 0,
      group_by: cm.currency,
      select: %{currency: cm.currency, unapplied_credits: sum(cm.amount_remaining)}
    )
    |> Repo.all()
  end
end

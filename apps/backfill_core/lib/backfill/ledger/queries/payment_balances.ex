# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.PaymentBalances do
  @moduledoc "Unapplied customer receipts and vendor payments in each transaction currency."

  import Ecto.Query, only: [from: 2]

  alias Backfill.Finance.PaymentApplications
  alias Backfill.Ledger.Queries.VendorBillIdentity
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalVersion, DocumentEdge}
  alias Backfill.Resources.Finance.Payment

  def customer(tenant_id, customer_id) do
    from(p in Payment, where: p.tenant_id == ^tenant_id and p.customer_id == ^customer_id)
    |> balances(tenant_id, ["payment", "finance.payment"], "invoice", :invoice_id)
  end

  def vendor(tenant_id, vendor_id) do
    from(p in VendorBillIdentity.payments_for_vendor(tenant_id, vendor_id),
      where: p.approval_status == :approved
    )
    |> balances(tenant_id, ["bill_payment", "finance.bill_payment"], "vendor_bill", :bill_id)
  end

  defp balances(query, tenant_id, types, target, reference) do
    fields = [:id, :amount, :currency, :status, reference, :metadata]

    receipts =
      from(p in query,
        left_join: v in CanonicalVersion,
        on:
          v.tenant_id == ^tenant_id and v.document_id == p.id and v.latest and
            v.document_type in ^types,
        where: p.status == :completed and (is_nil(v.id) or v.version_type != :tombstone),
        select: {map(p, ^fields), v.payload}
      )
      |> Repo.all()

    edges = settlement_edges(tenant_id, receipts, target)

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

  defp settlement_edges(_tenant_id, [], _target), do: %{}

  defp settlement_edges(tenant_id, receipts, target) do
    ids = Enum.map(receipts, fn {payment, _} -> payment.id end)

    from(e in DocumentEdge,
      where: e.tenant_id == ^tenant_id and e.source_document_id in ^ids,
      where: e.edge_type == :settles and e.target_document_type == ^target,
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
end

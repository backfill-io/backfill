# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.VendorBalance do
  @moduledoc """
  Query helpers for per-vendor AP balance.

  Uses the denormalized `amount_remaining` field on vendor bills and vendor
  credits for efficient vendor balance queries.

  Note: VendorBill.vendor_id is `:string` (stores UUID as string for manual vendors),
  while VendorCredit.vendor_id is `:uuid`.
  """

  import Ecto.Query, only: [from: 2]

  alias Backfill.Ledger.Queries.{CounterpartyBalances, PaymentBalances}
  alias Backfill.Ledger.Queries.VendorBillIdentity
  alias Backfill.Repo
  alias Backfill.Resources.Finance.VendorCredit

  @doc """
  Returns balances in `totals_by_currency`. Scalar totals are nil when more than
  one transaction currency is present; amounts are never implicitly converted.
  """
  @spec balance(binary(), binary()) :: map()
  def balance(tenant_id, vendor_id) do
    Repo.with_tenant(tenant_id, fn ->
      CounterpartyBalances.summarize(
        bill_summary(tenant_id, vendor_id),
        unapplied_credit_total(tenant_id, vendor_id),
        :total_billed,
        PaymentBalances.vendor(tenant_id, vendor_id)
      )
    end)
  end

  @doc """
  Returns the count of open bills for a vendor.
  """
  @spec open_bill_count(binary(), binary()) :: non_neg_integer()
  def open_bill_count(tenant_id, vendor_id) do
    Repo.with_tenant(tenant_id, fn ->
      from(b in VendorBillIdentity.for_vendor(tenant_id, vendor_id),
        where:
          b.approval_status == ^:approved and b.payment_status in ^[:unpaid, :partially_paid],
        select: count(b.id)
      )
      |> Repo.one()
    end)
  end

  # Private helpers

  defp bill_summary(tenant_id, vendor_id) do
    from(b in VendorBillIdentity.for_vendor(tenant_id, vendor_id),
      group_by: b.currency,
      select: %{
        currency: b.currency,
        total_billed: sum(b.total_amount),
        total_paid: sum(b.amount_paid),
        balance_due:
          sum(
            fragment(
              "CASE WHEN ? = 'approved' AND ? IN ('unpaid', 'partially_paid') THEN ? ELSE 0 END",
              b.approval_status,
              b.payment_status,
              b.amount_remaining
            )
          )
      }
    )
    |> Repo.all()
  end

  defp unapplied_credit_total(tenant_id, vendor_id) do
    from(vc in VendorCredit,
      where: vc.tenant_id == ^tenant_id,
      where: vc.vendor_id == ^vendor_id,
      where: vc.approval_status == :approved and vc.application_status != :applied,
      where: vc.amount_remaining > 0,
      group_by: vc.currency,
      select: %{currency: vc.currency, unapplied_credits: sum(vc.amount_remaining)}
    )
    |> Repo.all()
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorBillDetailBalanceTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.FinanceFixtures

  setup [:register_and_log_in_user]

  test "bill details include settlements without a separate payment record", ctx do
    # Applying a vendor credit updates the bill without creating a cash payment.
    view = open_bill(ctx, :partially_paid, "20.00")

    assert has_element?(view, "#detail-pane", ~r/Balance\s*\$20\.00/)
    assert has_element?(view, "#detail-pane", ~r/Paid\s*\$30\.00/)
  end

  test "bill details preserve an explicit zero remaining balance", ctx do
    view = open_bill(ctx, :paid, "0.00")

    assert has_element?(view, "#detail-pane", ~r/Balance\s*\$0\.00/)
  end

  test "bill details derive a missing balance from the recorded amount paid", ctx do
    view = open_bill(ctx, :partially_paid, nil)

    assert has_element?(view, "#detail-pane", ~r/Balance\s*\$20\.00/)
  end

  defp open_bill(%{conn: conn, tenant: tenant}, status, remaining) do
    bill =
      FinanceFixtures.create_canonical_vendor_bill!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: "bill-detail",
          document_number: "BILL-DETAIL",
          vendor_id: Ecto.UUID.generate(),
          bill_date: ~D[2026-07-16],
          approval_status: :approved,
          payment_status: status,
          currency: "USD",
          total_amount: Decimal.new("50.00"),
          amount_paid: Decimal.new("30.00"),
          amount_remaining: remaining && Decimal.new(remaining)
        },
        tenant: tenant.id,
        actor: conn.assigns.actor
      )

    {:ok, view, _html} = live(conn, ~p"/vendor-bills/#{bill.id}")
    view
  end
end

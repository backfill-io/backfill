# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.SettlementActivityTest do
  use BackfillWeb.ConnCase, async: true

  import BackfillWeb.Test.SettlementFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.{CreditMemoWorkflow, PaymentWorkflow}

  setup [:register_and_log_in_user]

  setup %{tenant: tenant, conn: conn} do
    actor = conn.assigns.actor
    ar = receivables(actor, "80.00")
    memo = issue_credit(actor, ar.customer)

    split = %{ar.first => "10.00", ar.second => "5.00"}
    opts = command(actor, :apply, ~D[2026-11-05], memo.id)
    {:ok, applied} = CreditMemoWorkflow.apply_credit(tenant, memo, split, opts)

    allocations = [%{"invoice_id" => ar.first, "amount" => "20.00"}]
    cash = payment(actor, ar, "PAY-1", "20.00", allocations, ~D[2026-11-06])

    # The payment survives withdrawal of the first invoice's credit until it is voided.
    opts = command(actor, :unapply, ~D[2026-11-08], memo.id)
    {:ok, _} = CreditMemoWorkflow.unapply_credit(tenant, applied, ar.first, opts)
    opts = command(actor, :void, ~D[2026-11-11], cash.id)
    {:ok, _} = PaymentWorkflow.perform_action(tenant, cash, :void, opts)

    %{invoice: ar.first, memo: memo.id, payment: cash.id}
  end

  test "credit memo activity separates a split application from a later withdrawal", ctx do
    view = activity(ctx.conn, ~p"/credit-memos/#{ctx.memo}")
    [withdrawal, split, issued] = row_texts(view)

    assert withdrawal =~ "Removed $10.00 from INV-3"
    assert withdrawal =~ "Nov 08, 2026"
    assert withdrawal =~ "$25.00 left"
    refute withdrawal =~ "INV-4"

    assert split =~ "Nov 05, 2026"
    assert split =~ "Applied $10.00 to INV-3"
    assert split =~ "Applied $5.00 to INV-4"
    assert split =~ "$15.00 left"
    assert issued =~ "Nov 03, 2026"
    assert issued =~ "$30.00 left"

    view |> element("[phx-click=toggle_version_detail]", "Removed $10.00") |> render_click()
    changes = row_texts(view, "[data-version-id] tbody tr")
    assert Enum.any?(changes, &String.contains?(&1, "Credit on INV-3 $10.00 → $0.00"))
    refute has_element?(view, "[data-version-id]", "No differences detected")
  end

  test "invoice activity distinguishes the credit withdrawal from the payment void", ctx do
    view = activity(ctx.conn, ~p"/invoices/#{ctx.invoice}")
    [voided, withdrawal, paid, credited | _] = row_texts(view)

    assert withdrawal =~ "CM-1"
    assert withdrawal =~ "Nov 08, 2026"
    assert withdrawal =~ "$10.00"
    assert withdrawal =~ "$60.00 due"

    assert credited =~ "CM-1"
    assert credited =~ "Nov 05, 2026"
    assert credited =~ "$10.00"
    assert credited =~ "$70.00 due"

    assert paid =~ "PAY-1"
    assert paid =~ "Nov 06, 2026"
    assert paid =~ "$20.00"
    assert paid =~ "$50.00 due"

    assert voided =~ "Voided payment PAY-1"
    assert voided =~ "Nov 11, 2026"
    assert voided =~ "$20.00"
    assert voided =~ "$80.00 due"
  end

  test "payment activity preserves the original invoice allocation after void", ctx do
    view = activity(ctx.conn, ~p"/payments/#{ctx.payment}")
    [voided, received] = row_texts(view)

    assert received =~ "Applied $20.00 to INV-3"
    assert received =~ "$0.00 unapplied"
    assert received =~ "Nov 06, 2026"
    assert voided =~ "Voided"
    assert voided =~ "Removed $20.00 from INV-3"
    refute voided =~ "Deleted"
    assert voided =~ "Nov 11, 2026"
    refute voided =~ "unapplied"

    view |> element("[phx-click=toggle_version_detail]", "Voided") |> render_click()
    changes = row_texts(view, "[data-version-id] tbody tr")
    assert Enum.count(changes, &String.contains?(&1, "Status Completed → Void")) == 1
    assert Enum.any?(changes, &String.contains?(&1, "Payment on INV-3 $20.00 → $0.00"))
  end

  defp issue_credit(actor, customer) do
    attrs =
      Map.merge(document(customer, "CM-1", "30.00", ~D[2026-11-03]), %{
        "status" => "open",
        "approval_status" => "approved"
      })

    opts = command(actor, :create, ~D[2026-11-03])
    {:ok, memo} = CreditMemoWorkflow.process(actor.tenant, attrs, opts)

    Procurement.get_canonical_credit_memo!(memo.document_id,
      tenant: actor.tenant.id,
      actor: actor
    )
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentActivityTest do
  use BackfillWeb.ConnCase, async: true

  import BackfillWeb.Test.SettlementFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Document
  alias Backfill.Inbound.Finance.{BillPaymentWorkflow, PaymentWorkflow}
  alias BackfillWeb.Test.PayablesFixtures

  setup [:register_and_log_in_user]

  test "a UI payment stays recognizable in related records and on reversal", %{
    conn: conn,
    tenant: tenant
  } do
    actor = conn.assigns.actor
    ar = receivables(actor)
    source = "ui-" <> String.duplicate("a", 64)
    allocations = [%{"invoice_id" => ar.first, "amount" => "40.00"}]
    cash = payment(actor, ar, source, "40.00", allocations, ~D[2026-11-13])

    {:ok, invoice, _} = live(conn, ~p"/invoices/#{ar.first}")
    payment_link = "#detail-pane a[href='/payments/#{cash.id}']"
    assert has_element?(invoice, payment_link, "Applied to this invoice")
    assert has_element?(invoice, payment_link, "$40.00 applied")
    refute has_element?(invoice, payment_link, source)

    {:ok, detail, _} = live(conn, ~p"/payments/#{cash.id}")
    assert has_element?(detail, "#payment-show", "Payment · Nov 13, 2026")

    assert has_element?(
             detail,
             "#payment-show a[href='/customers/#{ar.customer}']",
             "Service customer"
           )

    assert has_element?(detail, "#payment-show a[href='/invoices/#{ar.first}']", "INV-3")

    for selector <- ["#payment-show", "#payments-table"] do
      [text] = row_texts(detail, selector)
      refute text =~ source
      refute text =~ ar.customer
      refute text =~ String.slice(cash.id, 0, 8)
    end

    opts = command(actor, :void, ~D[2026-11-17], cash.id)
    {:ok, _} = PaymentWorkflow.perform_action(tenant, cash, :void, opts)
    view = activity(conn, ~p"/invoices/#{ar.first}")
    assert has_element?(view, "[data-version-id]", "Voided payment · $40.00 restored")
    assert has_element?(view, "[data-version-id]", "Applied $40.00 from payment")
    refute has_element?(view, "#detail-pane", source)
  end

  test "payment activity shows the amount moved between invoices and preserves unapplied cash",
       %{conn: conn, tenant: tenant} do
    actor = conn.assigns.actor
    ar = receivables(actor)
    allocations = [%{"invoice_id" => ar.first, "amount" => "100.00"}]
    payment = payment(actor, ar, "PAY-1", "125.00", allocations, ~D[2026-11-13])

    payload = current_payload(actor, payment.id)
    [original] = payload["allocations"]

    # The total applied remains $100. Only the distribution changes.
    edit =
      payload
      |> Map.delete("invoice_id")
      |> Map.put("allocations", [
        Map.put(original, "amount", "70.00"),
        %{
          "invoice_id" => ar.second,
          "amount" => "30.00",
          "allocated_at" => "2026-11-17T12:00:00Z"
        }
      ])

    opts = command(actor, :update, ~D[2026-11-17], payment.id)
    {:ok, _updated} = PaymentWorkflow.process(tenant, edit, opts)
    view = activity(conn, ~p"/payments/#{payment.id}")
    [moved, received] = row_texts(view)

    assert moved =~ "Removed $30.00 from INV-3"
    assert moved =~ "Applied $30.00 to INV-4"
    assert moved =~ "Nov 17, 2026"
    assert moved =~ "$25.00 unapplied"
    assert received =~ "Applied $100.00 to INV-3"
    assert received =~ "Nov 13, 2026"
    assert received =~ "$25.00 unapplied"

    view |> element("[phx-click=toggle_version_detail]", "Removed $30.00") |> render_click()
    changes = row_texts(view, "[data-version-id] tbody tr")
    assert Enum.any?(changes, &String.contains?(&1, "Payment on INV-3 $100.00 → $70.00"))
    assert Enum.any?(changes, &String.contains?(&1, "Payment on INV-4 $0.00 → $30.00"))
    refute has_element?(view, "[data-version-id]", "No differences detected")
  end

  test "a payment amount edit changes unapplied cash without repeating the invoice application",
       %{conn: conn, tenant: tenant} do
    actor = conn.assigns.actor
    ar = receivables(actor)
    allocations = [%{"invoice_id" => ar.first, "amount" => "100.00"}]
    payment = payment(actor, ar, "PAY-2", "125.00", allocations, ~D[2026-11-13])

    edit = Map.put(current_payload(actor, payment.id), "amount", "130.00")
    opts = command(actor, :update, ~D[2026-11-17], payment.id)
    {:ok, _updated} = PaymentWorkflow.process(tenant, edit, opts)

    view = activity(conn, ~p"/payments/#{payment.id}")
    [corrected, received] = row_texts(view)

    assert corrected =~ "$30.00 unapplied"
    assert corrected =~ "Nov 17, 2026"
    refute corrected =~ "Applied"
    refute corrected =~ "Removed"
    assert received =~ "Applied $100.00 to INV-3"
    assert received =~ "$25.00 unapplied"

    view |> element("[phx-click=toggle_version_detail]", "$30.00 unapplied") |> render_click()
    changes = row_texts(view, "[data-version-id] tbody tr")
    assert Enum.any?(changes, &String.contains?(&1, "Payment amount $125.00 → $130.00"))
    refute has_element?(view, "[data-version-id]", "No differences detected")
  end

  test "voiding an unapplied payment does not imply a deletion or an invoice change",
       %{conn: conn, tenant: tenant} do
    actor = conn.assigns.actor
    ar = receivables(actor)
    payment = payment(actor, ar, "PAY-3", "25.00", [], ~D[2026-11-13])
    opts = command(actor, :void, ~D[2026-11-17], payment.id)
    {:ok, _} = PaymentWorkflow.perform_action(tenant, payment, :void, opts)

    view = activity(conn, ~p"/payments/#{payment.id}")
    [voided, received] = row_texts(view)
    assert received =~ "$25.00 unapplied"
    assert voided =~ "Voided"
    refute voided =~ "Deleted"
    refute voided =~ "unapplied"
    refute voided =~ "Removed"

    view |> element("[phx-click=toggle_version_detail]", "Voided") |> render_click()
    assert [status] = row_texts(view, "[data-version-id] tbody tr")
    assert status =~ "Status Completed → Void"
    refute has_element?(view, "[data-version-id]", "No differences detected")
  end

  test "bill payment activity shows the split and the net change on each bill after a withdrawal",
       %{conn: conn, tenant: tenant} do
    actor = conn.assigns.actor
    ap = PayablesFixtures.payables(actor)

    attrs = %{
      "payment_id" => "BP-1",
      "vendor_id" => ap.vendor_id,
      "payment_date" => "2027-03-07",
      "payment_method" => "ach",
      "amount" => "50.00",
      "currency" => "USD",
      "status" => "completed",
      "approval_status" => "approved",
      "allocations" => [
        %{"bill_id" => ap.first, "amount" => "30.00"},
        %{"bill_id" => ap.second, "amount" => "20.00"}
      ]
    }

    opts = command(actor, :create, ~D[2027-03-07])
    {:ok, %{document_id: id}} = BillPaymentWorkflow.process(tenant, attrs, opts)

    edit =
      actor
      |> current_payload(id)
      |> Map.put("bill_id", ap.first)
      |> Map.put("allocations", [%{"bill_id" => ap.first, "amount" => "40.00"}])

    opts = command(actor, :update, ~D[2027-03-12], id)
    {:ok, _updated} = BillPaymentWorkflow.process(tenant, edit, opts)
    view = activity(conn, ~p"/bill-payments/#{id}")
    [changed, split] = row_texts(view)

    assert changed =~ "Removed $20.00 from BILL-4"
    assert changed =~ "Applied $10.00 to BILL-3"
    assert changed =~ "Mar 12, 2027"
    assert changed =~ "$10.00 unapplied"
    assert split =~ "Applied $30.00 to BILL-3"
    assert split =~ "Applied $20.00 to BILL-4"
    assert split =~ ~r/Mar 0?7, 2027/
    assert split =~ "$0.00 unapplied"

    bill = activity(conn, ~p"/vendor-bills/#{ap.second}")
    [withdrawal, initial | _] = row_texts(bill)
    assert withdrawal =~ "BP-1"
    assert withdrawal =~ "Mar 12, 2027"
    assert withdrawal =~ "$20.00"
    assert withdrawal =~ "$50.00 due"
    assert initial =~ "$30.00 due"
  end

  defp current_payload(actor, id) do
    version = Document.get_latest_document_version!(id, tenant: actor.tenant.id, actor: actor)
    Map.put(version.payload, "payment_id", version.payload["source_id"])
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditActivityTest do
  use BackfillWeb.ConnCase, async: true

  import BackfillWeb.Test.SettlementFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Inbound.Finance.VendorCreditWorkflow
  alias BackfillWeb.Test.PayablesFixtures

  setup [:register_and_log_in_user]

  setup %{tenant: tenant, conn: conn} do
    ctx = PayablesFixtures.payables(conn.assigns.actor)
    credit = PayablesFixtures.issue_credit(ctx)
    amounts = %{ctx.first => "10.00", ctx.second => "5.00"}
    opts = command(ctx.actor, :apply, ~D[2027-03-05], credit.id)
    {:ok, split} = VendorCreditWorkflow.apply_credit(tenant, credit, amounts, opts)

    Map.put(ctx, :split, split)
  end

  test "related credit and bill link both ways and distinguish each application from the total",
       ctx do
    {:ok, credit, _} = live(ctx.conn, ~p"/vendor-credits/#{ctx.split.id}")
    bill_link = "#detail-pane a[href='/vendor-bills/#{ctx.first}']"
    assert [_one_application] = row_texts(credit, bill_link)
    assert has_element?(credit, bill_link, "Credit applied to")
    assert has_element?(credit, bill_link, "BILL-3")
    assert has_element?(credit, bill_link, "$10.00 applied")
    assert has_element?(credit, bill_link, "$50.00 total")

    {:ok, bill, _} = live(ctx.conn, ~p"/vendor-bills/#{ctx.first}")
    credit_link = "#detail-pane a[href='/vendor-credits/#{ctx.split.id}']"
    assert has_element?(bill, credit_link, "Applied to this bill")
    assert has_element?(bill, credit_link, "VC-1")
    assert has_element?(bill, credit_link, "$10.00 applied")
    assert has_element?(bill, credit_link, "$30.00 total")
  end

  test "activity shows dated bill changes and the credit left after each application", ctx do
    opts = command(ctx.actor, :unapply, ~D[2027-03-11], ctx.split.id)
    {:ok, released} = VendorCreditWorkflow.unapply_credit(ctx.tenant, ctx.split, ctx.first, opts)
    opts = command(ctx.actor, :apply, ~D[2027-03-15], released.id)
    amounts = %{ctx.second => "30.00"}
    {:ok, applied} = VendorCreditWorkflow.apply_credit(ctx.tenant, released, amounts, opts)

    view = activity(ctx.conn, ~p"/vendor-credits/#{applied.id}")
    [latest, withdrawal, split, issued] = row_texts(view)

    # The second bill already had $5, so the increase was $25.
    assert latest =~ "Applied $25.00 to BILL-4"
    assert latest =~ "Mar 15, 2027"
    assert latest =~ "$0.00 left"

    assert withdrawal =~ "Removed $10.00 from BILL-3"
    assert withdrawal =~ "Mar 11, 2027"
    assert withdrawal =~ "$25.00 left"

    assert split =~ ~r/Mar 0?5, 2027/
    assert split =~ "Applied $10.00 to BILL-3"
    assert split =~ "Applied $5.00 to BILL-4"
    assert split =~ "$15.00 left"

    assert issued =~ ~r/Mar 0?3, 2027/
    assert issued =~ "$30.00 left"

    view |> element("[phx-click=toggle_version_detail]", "Removed $10.00") |> render_click()
    assert has_element?(view, "[data-version-id]", "Hide")
    changes = row_texts(view, "[data-version-id] tbody tr")
    assert Enum.any?(changes, &String.contains?(&1, "BILL-3 $10.00 → $0.00"))
    refute has_element?(view, "#detail-pane", "No differences detected")
  end

  test "activity preserves a reallocation with no net change in credit applied", ctx do
    opts = command(ctx.actor, :apply, ~D[2027-03-09], ctx.split.id)
    amounts = %{ctx.first => "7.50", ctx.second => "7.50"}
    {:ok, moved} = VendorCreditWorkflow.apply_credit(ctx.tenant, ctx.split, amounts, opts)
    view = activity(ctx.conn, ~p"/vendor-credits/#{moved.id}")

    assert has_element?(view, "#detail-pane", "Removed $2.50 from BILL-3")
    events = row_texts(view, "[id^='activity-event-']")
    [event] = Enum.filter(events, &String.contains?(&1, "Credit reallocated"))
    assert event =~ "Removed $2.50 from BILL-3"
    assert event =~ "Applied $2.50 to BILL-4"
    assert event =~ ~r/Mar 0?9, 2027/
    assert event =~ "$15.00 left"

    bill = activity(ctx.conn, ~p"/vendor-bills/#{ctx.first}")
    [latest, initial | _] = row_texts(bill)
    assert latest =~ "VC-1"
    assert latest =~ ~r/Mar 0?9, 2027/
    assert latest =~ "$2.50"
    assert latest =~ "$42.50 due"
    assert initial =~ "$40.00 due"

    bill |> element("[phx-click=toggle_version_detail]", "$42.50 due") |> render_click()
    changes = row_texts(bill, "[data-version-id] tbody tr")
    assert Enum.any?(changes, &String.contains?(&1, "Balance due $40.00 → $42.50"))
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.ReviewTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.{AccountsFixtures, FinancialProposals}
  alias BackfillWeb.Test.SettlementFixtures

  @tag sandbox_isolation: "REPEATABLE READ"
  test "a member can review and record a manual payment with chat disabled", %{conn: conn} do
    {_, tenant, _, proposer} = AccountsFixtures.member_fixture()
    refute tenant.assistant_enabled
    ar = SettlementFixtures.receivables(proposer)

    payment = %{
      "invoice_id" => ar.first,
      "amount" => "40",
      "currency" => "USD",
      "payment_date" => "2026-11-13",
      "deposit_account_id" => ar.cash
    }

    assert {:ok, proposal} =
             FinancialProposals.submit(proposer, :record_payment, payment,
               idempotency_key: Ecto.UUID.generate()
             )

    {user, _, membership, reviewer} = AccountsFixtures.member_fixture(%{tenant: tenant})
    conn = log_in_user(conn, user, tenant, membership)
    card = "#proposal-#{proposal.id}"
    approve = "#{card} button[phx-click='approve_proposal']"

    {:ok, review, _} = live(conn, "/assistant/review/#{proposal.id}")
    assert has_element?(review, approve, "Record payment")

    {:ok, inbox, _} = live(conn, "/inbox?type=drafts&id=#{proposal.result["task_id"]}")
    assert has_element?(inbox, "#inbox-detail-pane #{card}", "Service customer")
    inbox |> element(approve) |> render_click()

    assert has_element?(inbox, card, "Payment recorded")
    refute has_element?(inbox, approve)
    assert {:ok, recorded} = FinancialProposals.get(reviewer, proposal.id)
    assert recorded.status == :complete
    assert recorded.approved_by_id == user.id
  end
end

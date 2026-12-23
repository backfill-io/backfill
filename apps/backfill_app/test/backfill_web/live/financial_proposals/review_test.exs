# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.FinancialProposals.ReviewTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.{AccountsFixtures, FinancialProposals}
  alias Backfill.FinancialProposals.Workspace
  alias BackfillWeb.Test.SettlementFixtures

  test "an operator can open their own staged bank changes", %{conn: conn} do
    {user, tenant, membership, actor} = AccountsFixtures.member_fixture()
    ar = SettlementFixtures.receivables(actor)

    row = fn amount ->
      %{
        "bank_transaction_id" => Ecto.UUID.generate(),
        "bank_account_id" => Ecto.UUID.generate(),
        "currency" => "USD",
        "amount" => amount,
        "posted_at" => "2026-11-13T09:30:00Z"
      }
    end

    deposit =
      Map.merge(row.("40.00"), %{
        "invoice_id" => ar.first,
        "customer_id" => Ecto.UUID.generate(),
        "deposit_to_account_id" => ar.cash
      })

    category = Map.put(row.("-16.50"), "expense_account_id", Ecto.UUID.generate())
    {:ok, batch} = Workspace.create(actor, %{"title" => "Bank"}, "batch")

    changes = [
      %{"action" => "apply_deposit", "payload" => deposit},
      %{"action" => "categorize", "payload" => category}
    ]

    edit = %{"revision" => batch.revision, "changes" => changes}
    {:ok, %{items: items}} = Workspace.changes(actor, batch.id, edit, "changes")
    conn = log_in_user(conn, user, tenant, membership)

    for {item, title, amount} <-
          Enum.zip([items, ["Bank deposit", "Bank category"], ["40.00", "-16.50"]]) do
      {:ok, view, _} = live(conn, "/assistant/review/#{item.id}")
      card = "#proposal-#{item.id}"
      assert has_element?(view, card, title)
      assert has_element?(view, card, amount)
      assert has_element?(view, card, "2026-11-13")
      refute has_element?(view, "#{card} button")
    end
  end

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

    {:ok, inbox, _} = live(conn, "/inbox/#{proposal.result["task_id"]}?type=drafts")
    assert has_element?(inbox, "#inbox-detail-pane #{card}", "Service customer")
    inbox |> element(approve) |> render_click()

    assert has_element?(inbox, card, "Payment recorded")
    refute has_element?(inbox, approve)
    assert {:ok, recorded} = FinancialProposals.get(reviewer, proposal.id)
    assert recorded.status == :complete
    assert recorded.approved_by_id == user.id
  end
end

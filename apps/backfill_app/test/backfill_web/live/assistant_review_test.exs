# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AssistantReviewTest do
  use BackfillWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Backfill.{
    AccountsFixtures,
    Actor,
    Assistant,
    FinancialProposals,
    Tenants,
    TenantsFixtures
  }

  alias Backfill.Assistant.Commands
  alias Backfill.Domains.Assistant, as: Store
  alias Backfill.Domains.{Finance, Inbox, Ledger}

  setup %{conn: conn} do
    tenant =
      TenantsFixtures.tenant_fixture(%{with_default_chart: true})

    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    actor = Actor.new(user, tenant, membership)
    {:ok, tenant} = Tenants.update_tenant(tenant, %{assistant_enabled: true}, actor: actor)
    actor = %{actor | tenant: tenant}
    {:ok, accounts} = Ledger.list_canonical_accounts(Assistant.opts(actor))
    cash = Enum.find(accounts, &(&1.type == "asset"))
    {:ok, cash} = Ledger.update_canonical_account(cash, %{code: nil}, Assistant.opts(actor))
    equity = Enum.find(accounts, &(&1.type == "equity"))

    conversation =
      Store.create_conversation!(
        %{tenant_id: tenant.id, title: "Entry test"},
        Assistant.opts(actor)
      )

    message =
      Store.create_message!(
        %{tenant_id: tenant.id, conversation_id: conversation.id, role: :assistant},
        Assistant.opts(actor)
      )

    turn = Map.put(message, :tool_index, 0)

    payload = %{
      "entry_date" => Date.to_iso8601(Date.utc_today()),
      "currency" => "USD",
      "memo" => "Owner contribution",
      "lines" => [
        %{"account_id" => cash.id, "debit_amount" => "100", "credit_amount" => "0"},
        %{"account_id" => equity.id, "debit_amount" => "0", "credit_amount" => "100"}
      ]
    }

    %{
      conn: log_in_user(conn, user, tenant, membership),
      actor: actor,
      turn: turn,
      payload: payload,
      conversation: conversation,
      cash: cash,
      accounts: accounts
    }
  end

  test "payment proposals appear in the Proposals tab with their review control", ctx do
    proposal =
      Finance.create_proposal!(
        %{
          tenant_id: ctx.actor.tenant.id,
          conversation_id: ctx.conversation.id,
          message_id: ctx.turn.id,
          command_key: Ecto.UUID.generate(),
          kind: :payment,
          payload: %{"currency" => "USD", "amount" => "40", "payment_date" => "2026-09-16"},
          digest: "review-fixture",
          result: %{"customer_name" => "Payment customer", "balance_due" => "100"}
        },
        Assistant.opts(ctx.actor)
      )

    task =
      Inbox.create_task!(
        %{
          tenant_id: ctx.actor.tenant.id,
          task_type: :payment_review,
          source_type: "assistant_proposal",
          source_id: proposal.id,
          title: "Review payment: Payment customer",
          metadata: %{"proposal_id" => proposal.id}
        },
        Assistant.opts(ctx.actor)
      )

    {:ok, view, _} = live(ctx.conn, "/inbox?type=drafts")
    assert has_element?(view, "td", task.title)

    {:ok, view, _} = live(ctx.conn, "/inbox/#{task.id}?type=drafts")

    assert has_element?(
             view,
             "#inbox-detail-pane button[phx-click='approve_proposal']",
             "Record payment"
           )

    refute has_element?(view, "#inbox-detail-pane button[phx-click='resolve']")
  end

  test "inbox opens, edits and posts a draft in its detail pane", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    proposal = Finance.get_proposal!(result.proposal_id, Assistant.opts(ctx.actor))
    task_id = proposal.result["task_id"]
    {:ok, view, _} = live(ctx.conn, "/inbox/#{task_id}")

    assert has_element?(view, "#inbox-detail-pane #journal-draft-editor")

    assert has_element?(
             view,
             "#journal-draft-editor input[name='entry[entry_date]'][value='#{ctx.payload["entry_date"]}']"
           )

    assert has_element?(view, "#journal-draft-editor input[name='entry[currency]'][value='USD']")

    assert has_element?(
             view,
             "#journal-draft-editor input[name='lines[0][account_id]'][value='#{ctx.cash.id}']"
           )

    assert has_element?(view, "#journal-draft-editor", "Balanced")
    assert has_element?(view, "#journal-draft-editor input[name='entry[entry_number]']")
    assert has_element?(view, "#journal-draft-editor select[name='entry[post_mode]']")
    refute has_element?(view, "#inbox-detail-pane a[href^='/inbox/proposals/']")

    view
    |> form("#journal-draft-editor", %{"entry" => %{"memo" => "Revised contribution"}})
    |> render_change()

    view
    |> form("#journal-draft-editor", %{"entry" => %{"memo" => "Revised contribution"}})
    |> render_submit()

    updated = Finance.get_proposal!(proposal.id, Assistant.opts(ctx.actor))
    assert updated.payload["memo"] == "Revised contribution"
    refute updated.digest == proposal.digest

    view |> form("#journal-draft-editor") |> render_submit(%{"save_action" => "save_and_close"})
    posted = Finance.get_proposal!(proposal.id, Assistant.opts(ctx.actor))
    assert posted.status == :complete
    assert Inbox.get_task!(task_id, Assistant.opts(ctx.actor)).status == :resolved

    assert Ledger.read_one_journal_entry!(posted.result["document_id"], Assistant.opts(ctx.actor)).status ==
             :posted

    refute has_element?(view, "#journal-draft-editor")
    assert has_element?(view, "#inbox-detail-pane")
    assert has_element?(view, "#inbox-detail-pane", "Resolved")
  end

  test "row numbers that are not numbers leave the draft open and unchanged", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    {:ok, view, _} = live(ctx.conn, "/assistant/review/#{result.proposal_id}")
    editor = element(view, "#journal-draft-editor")

    extra = %{"x" => %{"account_id" => ctx.cash.id}, "-1" => %{"debit_amount" => "9"}}
    render_change(editor, %{"lines" => extra})

    assert has_element?(editor)
    assert Process.alive?(view.pid)
    proposal = Finance.get_proposal!(result.proposal_id, Assistant.opts(ctx.actor))
    assert Enum.map(proposal.payload["lines"], & &1["debit_amount"]) == ["100", "0"]
  end

  for source <- [:chat, :inbox] do
    test "chat card updates after approval from #{source}", ctx do
      {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
      proposal = Finance.get_proposal!(result.proposal_id, Assistant.opts(ctx.actor))
      panel = open_chat_with_proposal(ctx, proposal)
      card = "#proposal-#{proposal.id}"
      assert has_element?(panel, "#{card} button[phx-click='approve_proposal']")

      case unquote(source) do
        :chat ->
          panel |> element("#{card} button[phx-click='approve_proposal']") |> render_click()

        :inbox ->
          {:ok, inbox, _} = live(ctx.conn, "/inbox/#{proposal.result["task_id"]}")

          inbox
          |> form("#journal-draft-editor")
          |> render_submit(%{"save_action" => "save_and_close"})
      end

      assert has_element?(panel, card, "posted")
      refute has_element?(panel, "#{card} button[phx-click='approve_proposal']")
      refute has_element?(panel, "#{card} a", "Edit")
      assert has_element?(panel, "#assistant-messages article:only-child")
      assert has_element?(panel, "#assistant-messages", "Draft ready")
    end
  end

  test "chat card refreshes the saved draft and approval digest after inbox edits", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    proposal = Finance.get_proposal!(result.proposal_id, Assistant.opts(ctx.actor))
    panel = open_chat_with_proposal(ctx, proposal)
    {:ok, inbox, _} = live(ctx.conn, "/inbox/#{proposal.result["task_id"]}")

    inbox
    |> form("#journal-draft-editor", %{"entry" => %{"memo" => "Edited in inbox"}})
    |> render_submit()

    updated = Finance.get_proposal!(proposal.id, Assistant.opts(ctx.actor))
    assert has_element?(panel, "#proposal-#{proposal.id}", "Edited in inbox")

    assert has_element?(
             panel,
             "#proposal-#{proposal.id} button[phx-value-digest='#{updated.digest}']"
           )
  end

  test "dismissed drafts are read-only in chat and review until reopened from Inbox", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    {:ok, proposal} = FinancialProposals.get(ctx.actor, result.proposal_id)
    panel = open_chat_with_proposal(ctx, proposal)
    card = "#proposal-#{proposal.id}"
    {:ok, inbox, _} = live(ctx.conn, "/inbox/#{proposal.result["task_id"]}")
    assert has_element?(inbox, "#journal-draft-editor")

    assert {:ok, %{status: :dismissed}} = FinancialProposals.dismiss(ctx.actor, proposal.id)
    assert has_element?(panel, card, "dismissed")
    refute has_element?(panel, "#{card} button[phx-click='approve_proposal']")
    refute has_element?(panel, "#{card} a", "Edit")

    {:ok, review, _} = live(ctx.conn, "/assistant/review/#{proposal.id}")
    assert has_element?(review, card, "dismissed")
    refute has_element?(review, "#journal-draft-editor")
    refute has_element?(review, "#{card} button[phx-click='approve_proposal']")

    assert has_element?(inbox, "#inbox-detail-pane #{card}", "dismissed")
    refute has_element?(inbox, "#journal-draft-editor")
    inbox |> element("button[phx-click='reopen']") |> render_click()
    assert has_element?(inbox, "#journal-draft-editor")
  end

  defp open_chat_with_proposal(ctx, proposal) do
    message = Store.get_message!(ctx.turn.id, Assistant.opts(ctx.actor))

    Store.update_message!(
      message,
      %{
        text: "Draft ready",
        status: :complete,
        data: %{"cards" => [%{"result" => %{"proposal_id" => proposal.id}}]}
      },
      Assistant.opts(ctx.actor)
    )

    {:ok, panel, _} =
      live_isolated(ctx.conn, BackfillWeb.ChatPanelLive, session: get_session(ctx.conn))

    render_click(panel, "open")

    panel
    |> form("#assistant-history-form", %{"conversation_id" => ctx.conversation.id})
    |> render_change()

    panel
  end

  test "existing direct review links use the shared editor", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    {:ok, view, _} = live(ctx.conn, "/assistant/review/#{result.proposal_id}")
    assert has_element?(view, "#inbox-table")
    assert has_element?(view, "#inbox-detail-pane[data-split='true']")
    assert has_element?(view, "#inbox-detail-pane #journal-draft-editor")
    assert has_element?(view, "button[form='journal-draft-editor'][value='save_and_close']")
  end

  test "ledger account picker, line descriptions and balance totals work in the inbox", ctx do
    {:ok, result} = Commands.prepare(ctx.actor, :journal_entry, ctx.payload, ctx.turn, nil)
    proposal = Finance.get_proposal!(result.proposal_id, Assistant.opts(ctx.actor))
    {:ok, view, _} = live(ctx.conn, "/inbox/#{proposal.result["task_id"]}")
    account = Enum.find(ctx.accounts, &(&1.id != ctx.cash.id and &1.type == "asset"))

    view |> element("#journal-draft-editor-line-account-0-input") |> render_focus()
    # LiveViewTest does not relocate portal contents into the document body.
    assert has_element?(view, "#journal-draft-editor-line-account-0-dropdown-portal")

    view
    |> with_target("#journal-draft-editor-line-account-0")
    |> render_click("select", %{"id" => account.id, "name" => account.name})

    assert has_element?(view, "input[name='lines[0][account_id]'][value='#{account.id}']")

    view
    |> form("#journal-draft-editor", %{
      "lines" => %{"0" => %{"debit_amount" => "125", "memo" => "Updated line"}}
    })
    |> render_change()

    assert has_element?(view, "#journal-draft-editor", "Difference:")

    view
    |> form("#journal-draft-editor", %{"lines" => %{"1" => %{"credit_amount" => "125"}}})
    |> render_change()

    assert has_element?(view, "#journal-draft-editor", "Balanced")
    view |> form("#journal-draft-editor") |> render_submit(%{"save_action" => "save"})

    updated = Finance.get_proposal!(proposal.id, Assistant.opts(ctx.actor))
    assert hd(updated.payload["lines"])["account_id"] == account.id
    assert hd(updated.payload["lines"])["description"] == "Updated line"
    assert hd(updated.payload["lines"])["debit_amount"] == "125"
    assert updated.status == :draft
  end
end

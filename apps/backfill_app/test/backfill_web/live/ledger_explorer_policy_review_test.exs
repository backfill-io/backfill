# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerPolicyReviewTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.{AccountsFixtures, Tenants, TenantsFixtures}
  alias Backfill.Domains.Platform
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Test.{PolicyJournalFixtures, TenantRecords}

  @moduletag sandbox_isolation: "REPEATABLE READ"

  setup %{conn: conn} do
    tenant =
      TenantsFixtures.tenant_fixture(
        with_default_chart: true,
        posting_mode: :require_approval,
        onboarding_step: :complete
      )

    {user, _, membership, _} = AccountsFixtures.admin_fixture(%{tenant: tenant})
    conn = log_in_user(conn, user, tenant, membership, native_session: true)
    payload = PolicyJournalFixtures.payment_payload!(tenant)
    entry = PolicyJournalFixtures.generate!(payload, tenant)
    %{conn: conn, tenant: tenant, membership: membership, entry: entry, payload: payload}
  end

  test "a reviewer sees both sides of the receipt and posts the policy draft in place", ctx do
    id = ctx.entry.id
    {:ok, view, _} = live(ctx.conn, ~p"/ledger?status=draft")
    row = "tr[phx-value-id='#{id}']"
    assert has_element?(view, row, "Needs approval")
    view |> element(row) |> render_click()
    assert has_element?(view, "#policy-journal-review", "Bank")
    assert has_element?(view, "#policy-journal-review", "Accounts Receivable")
    assert has_element?(view, "#policy-journal-review td:nth-child(2)", "$75.00")
    assert has_element?(view, "#policy-journal-review td:nth-child(3)", "$75.00")
    refute has_element?(view, "#ledger-detail-pane a[href*='/edit']")
    refute has_element?(view, "#ledger-detail-pane a[href*='/duplicate']")

    for event <- ~w(edit_memo delete_entry post_entry) do
      refute has_element?(view, "#ledger-detail-pane button[phx-click='#{event}']")
    end

    view |> element("#approve-policy-draft", "Approve & post") |> render_click()
    refute has_element?(view, "#approve-policy-draft")
    refute has_element?(view, row)
    refute has_element?(view, "button[phx-click=reverse_entry]")
    assert has_element?(view, "#ledger-detail-pane", "Posted")
    saved = read_entry(ctx)
    assert saved.status == :posted
    assert saved.approval_status == :approved
    assert saved.posted_at
    assert saved.lineage_kind == :policy_run
    assert saved.policy_id == ctx.entry.policy_id
    assert saved.canonical_document_version_id == ctx.entry.canonical_document_version_id
    assert TenantRecords.count(ctx.tenant.id, JournalEntry) == 1
  end

  test "opening a reversal shows both drafts and approves the correction as a unit", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/entries/#{ctx.entry.id}")
    view |> element("#approve-policy-draft") |> render_click()

    replacement =
      PolicyJournalFixtures.generate!(%{ctx.payload | "amount" => "90.00"}, ctx.tenant)

    reversal =
      ctx.tenant.id
      |> TenantRecords.all(JournalEntry)
      |> Enum.find(&(&1.reverses_entry_id == ctx.entry.id))

    render_patch(view, ~p"/ledger/entries/#{reversal.id}")
    assert has_element?(view, "#policy-draft-#{reversal.id}", "Reversal")
    assert has_element?(view, "#policy-draft-#{reversal.id}", "$75.00")
    assert has_element?(view, "#policy-draft-#{replacement.id}", "Replacement")
    assert has_element?(view, "#policy-draft-#{replacement.id}", "$90.00")
    view |> element("#approve-policy-draft", "Approve & post both entries") |> render_click()
    assert read_entry(ctx).status == :reversed

    for entry <- [reversal, replacement] do
      assert %{status: :posted, approval_status: :approved} =
               TenantRecords.get!(ctx.tenant.id, JournalEntry, entry.id)
    end
  end

  test "an amended payment invalidates the review without approving its replacement", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/entries/#{ctx.entry.id}")

    replacement =
      PolicyJournalFixtures.generate!(%{ctx.payload | "amount" => "90.00"}, ctx.tenant)

    view |> element("#approve-policy-draft") |> render_click()
    assert has_element?(view, "#flash-error")
    refute has_element?(view, "#approve-policy-draft")
    assert read_entry(ctx).status == :superseded
    assert TenantRecords.get!(ctx.tenant.id, JournalEntry, replacement.id).status == :draft
  end

  test "manual actions and clicks from another presentation cannot post the draft", ctx do
    id = ctx.entry.id
    path = ~p"/ledger/entries/#{id}"
    {:ok, view, _} = live(ctx.conn, path)

    [token] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#approve-policy-draft")
      |> LazyHTML.attribute("phx-value-token")

    for event <- ~w(post_entry delete_entry edit_memo) do
      render_click(view, event, %{id: id})
    end

    render_submit(view, "update_memo", %{entry_id: id, memo: "changed"})
    render_click(view, "approve_policy_draft", %{id: Ecto.UUID.generate(), token: token})

    for action <- [~p"/ledger/entries/#{id}/edit", ~p"/ledger/entries/#{id}/duplicate"] do
      render_patch(view, action)
      assert_patch(view, path)
      refute has_element?(view, "#entry-form")
      assert has_element?(view, "#approve-policy-draft")
    end

    render_click(view, "approve_policy_draft", %{id: id, token: token})
    assert has_element?(view, "#flash-error", "Review the current draft")
    saved = read_entry(ctx)
    assert saved.status == :draft
    assert saved.memo == ctx.entry.memo
  end

  test "losing ledger access after review disables approval and preserves read-only access",
       ctx do
    path = ~p"/ledger/entries/#{ctx.entry.id}"
    {:ok, view, _} = live(ctx.conn, path)
    assert has_element?(view, "#approve-policy-draft")

    Platform.update_tenant_user!(ctx.membership, %{role: :viewer},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    view |> element("#approve-policy-draft") |> render_click()
    assert read_entry(ctx).status == :draft
    refute has_element?(view, "#approve-policy-draft")
    {:ok, viewer, _} = live(ctx.conn, path)
    assert has_element?(viewer, "#ledger-detail-pane", "Journal Lines")
    refute has_element?(viewer, "#approve-policy-draft")
    refute has_element?(viewer, "button[phx-click=post_entry]")
  end

  test "approval rechecks a newly closed period and permits a password retry only for its draft",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/entries/#{ctx.entry.id}")

    {:ok, tenant} =
      Tenants.set_closing_date(ctx.tenant, %{
        books_closed_through: ctx.entry.entry_date,
        closing_date_enforcement: :hard_block
      })

    view |> element("#approve-policy-draft") |> render_click()
    assert dialog(view) =~ "Hard block is enabled"
    refute dialog(view) =~ "unlock_period_entry"
    assert read_entry(ctx).status == :draft

    render_click(view, "close_period_unlock_modal")
    {:ok, tenant} = Tenants.set_closing_date_password(tenant, "close-test")
    {:ok, _} = Tenants.set_closing_date(tenant, %{closing_date_enforcement: :password})
    view |> element("#approve-policy-draft") |> render_click()
    assert dialog(view) =~ "unlock_period_entry"
    previous = challenge(view)
    render_submit(view, "unlock_period_entry", %{period_unlock: %{password: "close-test"}})
    assert has_element?(view, "#flash-error", "Review the current entry")
    assert read_entry(ctx).status == :draft
    unlock(view, previous, "wrong")
    assert has_element?(view, "#flash-error", "did not unlock this period")
    assert read_entry(ctx).status == :draft
    current = challenge(view)
    refute previous == current
    unlock(view, previous, "close-test")
    assert has_element?(view, "#flash-error", "Review the current entry")
    assert read_entry(ctx).status == :draft
    unlock(view, current, "close-test")
    assert read_entry(ctx).status == :posted
    refute has_element?(view, "#closed-period-portal")
  end

  defp read_entry(ctx), do: TenantRecords.get!(ctx.tenant.id, JournalEntry, ctx.entry.id)
  defp dialog(view), do: view |> element("template#closed-period-portal") |> render()

  defp challenge(view) do
    [{"template", _, contents}] =
      view
      |> dialog()
      |> LazyHTML.from_fragment()
      |> LazyHTML.to_tree(skip_whitespace_nodes: true)

    [token] =
      contents
      |> LazyHTML.from_tree()
      |> LazyHTML.query("input[name='period_unlock[review_token]']")
      |> LazyHTML.attribute("value")

    token
  end

  defp unlock(view, token, password) do
    render_submit(view, "unlock_period_entry", %{
      period_unlock: %{password: password, review_token: token}
    })
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterAuthorizationTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Backfill.Accounts.{Authentication, UserToken}
  alias Backfill.{AccountsFixtures, Actor, Repo, TokenSalts}
  alias Backfill.Domains.{Banking, Ledger, Platform}
  alias BackfillWeb.AccountRegisterLive

  setup context, do: register_and_log_in_user(context, native_session: true)

  setup %{tenant: tenant} do
    Repo.put_tenant(tenant.id)
    %{cash: gl_account!(tenant)}
  end

  test "Begin rechecks a session that expires after opening the form", ctx do
    view = open_register(ctx)
    click(view, "start_reconciliation")
    expire_session(ctx.user)

    view
    |> form("#reconcile-form", %{
      statement_start_date: "2026-01-01",
      statement_end_date: "2026-01-31",
      statement_ending_balance: "10"
    })
    |> render_submit()

    assert_access_changed(view)
    assert [] = statements(ctx)
  end

  test "removing the membership prevents clearing a posted entry", ctx do
    offset = gl_account!(ctx.tenant)

    entry =
      Ledger.create_journal_entry!(
        %{
          tenant_id: ctx.tenant.id,
          entry_date: ~D[2026-01-15],
          status: :posted,
          lines: [
            %{account_id: ctx.cash.id, line_number: 1, debit_amount: 5},
            %{account_id: offset.id, line_number: 2, credit_amount: 5}
          ]
        },
        tenant: ctx.tenant.id
      )

    view = open_draft(ctx, 5)
    selector = "input[phx-click=toggle_cleared][phx-value-id='#{entry.id}']"
    assert has_element?(view, selector)
    revoke_membership(ctx)
    view |> element(selector) |> render_click()

    assert_access_changed(view)
    assert [%{reconciled_transaction_ids: []}] = statements(ctx)
  end

  for event <- ["discard_reconciliation", "complete_reconciliation"] do
    test "an expired session blocks #{event} on a balanced draft", ctx do
      view = open_draft(ctx, 0)
      expire_session(ctx.user)
      click(view, unquote(event))

      assert_access_changed(view)
      assert [%{status: "in_progress", adjustment_je_id: nil}] = statements(ctx)
    end
  end

  test "removing the membership after preview blocks the adjustment and completion", ctx do
    view = open_draft(ctx, 10)
    click(view, "show_adjustment")
    assert has_element?(view, "#reconciliation-adjustment-form", "$10.00")
    revoke_membership(ctx)
    view |> form("#reconciliation-adjustment-form") |> render_submit()

    assert_access_changed(view)
    assert [%{status: "in_progress", adjustment_je_id: nil}] = statements(ctx)
    assert [] = Ledger.list_journal_entries!(tenant: ctx.tenant.id)
  end

  test "Ash receives the user's new role when a membership loses write permission", ctx do
    view = open_draft(ctx, 0)

    Platform.update_tenant_user!(ctx.tenant_user, %{role: :viewer},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    click(view, "discard_reconciliation")
    assert has_element?(view, "#flash-error", "Could not discard")
    assert [%{status: "in_progress"}] = statements(ctx)
  end

  test "Set Balance is hidden for viewers and explains a write permission lost after opening",
       ctx do
    view = open_register(ctx)
    click(view, "open_set_balance_modal")
    form_selector = "form[phx-submit=save_set_balance]"

    Platform.update_tenant_user!(ctx.tenant_user, %{role: :viewer},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    view
    |> form(form_selector, %{"as_of_date" => "2026-01-31", "balance" => "101.00"})
    |> render_submit()

    assert has_element?(
             view,
             "#flash-error",
             "You don't have permission to set this account's balance."
           )

    refute has_element?(view, form_selector)
    refute has_element?(open_register(ctx), "button[phx-click=open_set_balance_modal]")
    assert [] == Ledger.list_journal_entries!(tenant: ctx.tenant.id)
    assert [account] = Ledger.list_canonical_accounts!(tenant: ctx.tenant.id)
    assert account.id == ctx.cash.id
  end

  test "Set Balance rechecks an impersonation grant at submission", ctx do
    {admin, _tenant, _membership} = AccountsFixtures.user_with_tenant_fixture()
    admin = admin |> Ecto.Changeset.change(is_system_admin: true) |> Repo.update!()
    admin_token = Authentication.generate_session_token(admin)
    actor = Actor.new(ctx.user, ctx.tenant, ctx.tenant_user, impersonator: admin)
    claims = %{admin_id: admin.id, target_id: ctx.user.id, tenant_id: ctx.tenant.id}
    grant = Phoenix.Token.sign(BackfillWeb.Endpoint, TokenSalts.salt!(:impersonation), claims)

    conn =
      init_test_session(build_conn(), %{
        "user_token" => admin_token,
        "impersonation_token" => grant
      })

    view = open_register(%{ctx | conn: conn})
    click(view, "open_set_balance_modal")
    assert has_element?(view, "form[phx-submit=save_set_balance]")

    # Exercise the mounted event with a signed grant past its TTL without waiting on the clock.
    expired_grant =
      Phoenix.Token.sign(BackfillWeb.Endpoint, TokenSalts.salt!(:impersonation), claims,
        signed_at: System.system_time(:second) - 901
      )

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        actor: actor,
        tenant: ctx.tenant,
        account: ctx.cash,
        user_token: admin_token,
        impersonation_token: expired_grant
      }
    }

    params = %{"as_of_date" => "2026-01-31", "balance" => "10"}
    {:noreply, denied} = AccountRegisterLive.handle_event("save_set_balance", params, socket)
    assert {:redirect, %{to: "/log-in"}} = denied.redirected
    assert [] = Ledger.list_journal_entries!(tenant: ctx.tenant.id)

    view |> form("form[phx-submit=save_set_balance]", params) |> render_submit()
    assert has_element?(view, "#flash-success", "Balance adjusted successfully")
    assert [%{status: :posted}] = Ledger.list_journal_entries!(tenant: ctx.tenant.id)
  end

  defp open_register(ctx) do
    {:ok, view, _html} =
      live(
        ctx.conn,
        ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31"
      )

    view
  end

  defp open_draft(ctx, amount) do
    view = open_register(ctx)
    click(view, "start_reconciliation")

    view
    |> form("#reconcile-form", %{
      statement_start_date: "2026-01-01",
      statement_end_date: "2026-01-31",
      statement_ending_balance: to_string(amount)
    })
    |> render_submit()

    assert has_element?(view, "button[phx-click='discard_reconciliation']")
    view
  end

  defp click(view, event), do: view |> element("button[phx-click='#{event}']") |> render_click()

  defp assert_access_changed(view) do
    assert %{"error" => "Your access has changed. Please sign in again."} =
             assert_redirect(view, "/log-in")
  end

  defp expire_session(user) do
    from(t in UserToken, where: t.user_id == ^user.id and t.context == "session")
    |> Repo.update_all(set: [inserted_at: DateTime.add(DateTime.utc_now(:second), -31, :day)])
  end

  defp revoke_membership(ctx),
    do: Platform.destroy_tenant_user!(ctx.tenant_user, tenant: ctx.tenant.id, authorize?: false)

  defp statements(ctx),
    do: Banking.list_gl_reconciliations_for_account!(ctx.cash.id, tenant: ctx.tenant.id)
end

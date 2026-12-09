# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.GLReconciliationPeriodTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Banking, Ledger}

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)
    %{cash: gl_account!(tenant), offset: gl_account!(tenant, %{name: "Offset"})}
  end

  test "Begin reads the opening and closing balances after the page was loaded", ctx do
    {:ok, view, _} =
      live(
        ctx.conn,
        ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31"
      )

    deposit!(ctx, ~D[2025-12-31], 100)
    deposit!(ctx, ~D[2026-01-02], 25)
    begin_statement(view, "2026-01-01", "2026-01-31", "100")

    assert has_element?(view, "button[phx-click='complete_reconciliation']:not([disabled])")
    [statement] = Banking.list_gl_reconciliations_for_account!(ctx.cash.id, tenant: ctx.tenant.id)
    assert Decimal.equal?(statement.beginning_balance, 100)
    assert Decimal.equal?(statement.ending_book_balance, 125)
  end

  test "an inverted period leaves the form open and creates no statement", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{ctx.cash.id}")
    begin_statement(view, "2026-02-10", "2026-02-01", "10")

    assert has_element?(
             view,
             "#flash-error",
             "Statement end date must be on or after the start date"
           )

    assert has_element?(view, "#reconcile-form")
    assert Banking.list_gl_reconciliations_for_account!(ctx.cash.id, tenant: ctx.tenant.id) == []
  end

  defp begin_statement(view, start_date, end_date, balance) do
    view |> element("button[phx-click='start_reconciliation']") |> render_click()

    form =
      form(view, "#reconcile-form", %{
        statement_start_date: start_date,
        statement_end_date: end_date,
        statement_ending_balance: balance
      })

    render_change(form)
    render_submit(form)
  end

  defp deposit!(ctx, date, amount) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: ctx.tenant.id,
        status: :posted,
        entry_date: date,
        lines: [
          %{
            tenant_id: ctx.tenant.id,
            line_number: 1,
            account_id: ctx.cash.id,
            debit_amount: amount
          },
          %{
            tenant_id: ctx.tenant.id,
            line_number: 2,
            account_id: ctx.offset.id,
            credit_amount: amount
          }
        ]
      },
      tenant: ctx.tenant.id
    )
  end
end

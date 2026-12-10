# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.GLReconciliationPeriodTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.JournalEntryReversal

  setup context, do: register_and_log_in_user(context, native_session: true)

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

  test "a fractional-cent cleared difference cannot be previewed as a rounded adjustment", ctx do
    deposit = deposit!(ctx, ~D[2026-01-03], Decimal.new("0.996"))

    {:ok, view, _} =
      live(
        ctx.conn,
        ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-01-01&end_date=2026-01-31"
      )

    begin_statement(view, "2026-01-01", "2026-01-31", "1.00")
    view |> element(checkbox(deposit)) |> render_click()
    view |> element("button[phx-click='show_adjustment']") |> render_click()

    assert has_element?(view, "#flash-error", "USD amounts can have at most 2 decimal places")
    refute has_element?(view, "#reconciliation-adjustment-form")

    assert [%{status: "in_progress", adjustment_je_id: nil}] =
             Banking.list_gl_reconciliations_for_account!(ctx.cash.id, tenant: ctx.tenant.id)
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

  test "an open February register can clear a January deposit posted after February began", ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{ctx.cash.id}")
    begin_statement(view, "2026-01-01", "2026-01-31", "0")
    view |> element("button[phx-click='complete_reconciliation']") |> render_click()

    begin_statement(view, "2026-02-01", "2026-02-28", "25")
    refute has_element?(view, "#earlier-outstanding")
    deposit = deposit!(ctx, ~D[2026-01-23], 25)

    render_patch(
      view,
      ~p"/ledger/accounts/#{ctx.cash.id}?start_date=2026-02-01&end_date=2026-02-28"
    )

    assert has_element?(view, "span", "0 of 1 journal entry cleared")
    view |> element("#earlier-outstanding " <> checkbox(deposit)) |> render_click()
    assert has_element?(view, "span", "1 of 1 journal entry cleared")

    view |> element("button[phx-click='complete_reconciliation']") |> render_click()
    assert render(view) =~ "Reconciliation completed successfully!"

    [february, _january] =
      Banking.list_gl_reconciliations_for_account!(ctx.cash.id, tenant: ctx.tenant.id)

    assert february.reconciled_transaction_ids == [deposit.id]
    assert is_nil(february.adjustment_je_id)

    assert {:ok, report} =
             ReconciliationReport.read(ctx.tenant.id, ctx.conn.assigns.actor, february.id)

    assert report.balanced?
    assert Enum.map(report.cleared_transactions, & &1.entry_id) == [deposit.id]
    assert report.outstanding_transactions == []
  end

  test "clear a cross-period reversal and an earlier outstanding entry on its second page", ctx do
    %{cash: cash, tenant: tenant, conn: conn} = ctx

    outstanding =
      for day <- 1..11 do
        deposit!(ctx, Date.new!(2025, 1, day), 1)
      end

    original = deposit!(ctx, ~D[2025-01-15], 50)
    opts = [tenant: tenant.id]

    reversal =
      original
      |> Ash.load!(:lines, opts)
      |> JournalEntryReversal.build_reversal_attrs(tenant.id, entry_date: ~D[2025-02-14])
      |> Ledger.create_journal_entry!(opts)

    Ledger.mark_reversed_journal_entry!(original, opts)

    {:ok, view, _} = live(conn, ~p"/ledger/accounts/#{cash.id}")
    begin_statement(view, "2025-01-01", "2025-01-31", "50")

    view |> element(checkbox(original)) |> render_click()
    view |> element("button[phx-click='complete_reconciliation']") |> render_click()
    assert render(view) =~ "Reconciliation completed successfully!"

    begin_statement(view, "2025-02-01", "2025-02-28", "1")
    view |> element(checkbox(reversal)) |> render_click()
    assert has_element?(view, "#earlier-outstanding nav", "Page 1")
    view |> element("#earlier-outstanding button[phx-value-direction='next']") |> render_click()
    assert has_element?(view, "#earlier-outstanding nav", "Page 2")

    [entry] =
      Enum.filter(outstanding, &has_element?(view, "#earlier-outstanding " <> checkbox(&1)))

    view |> element("#earlier-outstanding " <> checkbox(entry)) |> render_click()
    assert has_element?(view, "span", "2 of 12 journal entries cleared")

    render_patch(view, ~p"/ledger/accounts/#{cash.id}?start_date=2025-01-01&end_date=2025-02-28")
    assert has_element?(view, "table " <> checkbox(original) <> "[disabled]")
    assert has_element?(view, "table " <> checkbox(reversal) <> "[checked]")
    assert has_element?(view, "#earlier-outstanding " <> checkbox(entry) <> "[checked]")
    refute has_element?(view, "table " <> checkbox(entry))

    view |> element("button[phx-click='complete_reconciliation']") |> render_click()
    [february, _january] = Banking.list_gl_reconciliations_for_account!(cash.id, opts)
    assert february.status == "completed"
    assert is_nil(february.adjustment_je_id)
    assert {:ok, report} = ReconciliationReport.read(tenant.id, conn.assigns.actor, february.id)
    assert report.balanced?
    assert Decimal.equal?(report.difference, 0)
    assert Enum.map(report.cleared_transactions, & &1.entry_id) == [entry.id, reversal.id]
    assert length(report.outstanding_transactions) == 10
    assert MapSet.new(february.reconciled_transaction_ids) == MapSet.new([entry.id, reversal.id])

    assert has_element?(view, "#rev-detail-#{original.id} [title=Reconciled]")
    assert has_element?(view, "tr:has(+ #rev-detail-#{original.id}) [title=Reconciled]")
  end

  defp checkbox(entry), do: "input[phx-click='toggle_cleared'][phx-value-id='#{entry.id}']"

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
        memo: "Deposit #{date}",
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

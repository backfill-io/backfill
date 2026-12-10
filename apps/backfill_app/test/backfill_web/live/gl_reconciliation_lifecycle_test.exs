# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.GLReconciliationLifecycleTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.AccountsFixtures
  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Domains.{Banking, Ledger, Platform}
  alias Backfill.Ledger.{Explorer, JournalEntryReversal}
  alias Backfill.Tenants

  setup context, do: register_and_log_in_user(context, native_session: true)

  setup %{tenant: tenant, conn: conn} do
    Backfill.Repo.put_tenant(tenant.id)
    %{cash: gl_account!(tenant), opts: [tenant: tenant.id, actor: conn.assigns.actor]}
  end

  test "starting the same completed January again leaves a single adjustment", ctx do
    view = open_register(ctx)
    start(view)
    submit_period(view, ~D[2026-01-01], ~D[2026-01-31], "10")
    post_adjustment(view)

    start(view)
    submit_period(view, ~D[2026-01-01], ~D[2026-01-31], "10")

    assert has_element?(view, "#flash-error")
    refute has_element?(view, "button[phx-click='show_adjustment']")
    assert [%{status: "completed", adjustment_je_id: id}] = statements(ctx)
    assert [%{id: ^id}] = Ledger.list_journal_entries!(ctx.opts)
    assert Decimal.equal?(book_balance(ctx, ~D[2026-01-31]), 10)
  end

  test "Begin validates the submitted ending balance and lets the user correct it", ctx do
    view = open_register(ctx)
    start(view)
    dates = %{statement_start_date: "2026-01-01", statement_end_date: "2026-01-31"}

    for {amount, message} <- [
          {"100O.00", "Enter a valid amount"},
          {"1.004", "USD amounts can have at most 2 decimal places"},
          {"1,00.00", "Enter a valid amount"},
          {"1$00.00", "Enter a valid amount"}
        ] do
      view
      |> form("#reconcile-form", Map.put(dates, :statement_ending_balance, amount))
      |> render_submit()

      assert has_element?(view, "#flash-error", message)

      assert has_element?(
               view,
               "#reconcile-form input[name=statement_ending_balance][value='#{amount}']"
             )

      assert [] = statements(ctx)
    end

    view
    |> form("#reconcile-form", Map.put(dates, :statement_ending_balance, "-$1,234.50"))
    |> render_submit()

    assert [%{status: "in_progress", statement_currency: "USD"} = statement] = statements(ctx)
    assert Decimal.equal?(statement.statement_ending_balance, "-1234.50")
    assert Decimal.equal?(statement.functional_statement_ending_balance, "-1234.50")
    assert [] == Ledger.list_journal_entries!(ctx.opts)
  end

  test "completing after an external clearing refreshes eligible rows and earlier outstanding items",
       ctx do
    view = open_register(ctx)
    start(view)
    submit_period(view, ~D[2026-01-01], ~D[2026-01-31], "0")
    complete = "button[phx-click='complete_reconciliation']:not([disabled])"
    assert has_element?(view, complete)
    [statement] = statements(ctx)

    offset = gl_account!(ctx.tenant, %{name: "Offset"})
    earlier = post_deposit!(ctx, offset, ~D[2025-12-31])
    current = post_deposit!(ctx, offset, ~D[2026-01-15])
    Banking.add_reconciled_transaction!(statement, earlier.id, ctx.opts)

    row = "tr[phx-value-entry-id='#{current.id}']"
    refute has_element?(view, row)
    refute has_element?(view, "#earlier-outstanding")
    view |> element(complete) |> render_click()

    assert has_element?(
             view,
             "#flash-error",
             "The cleared balance changed. Review the statement again."
           )

    assert has_element?(
             view,
             "#{row} input[phx-click='toggle_cleared']:not([disabled]):not([checked])"
           )

    assert has_element?(view, "#earlier-outstanding input[phx-value-id='#{earlier.id}'][checked]")
  end

  test "confirming a stale adjustment shows the entry cleared since the preview", ctx do
    view = open_register(ctx)
    preview_january_adjustment(view)
    [statement] = statements(ctx)

    offset = gl_account!(ctx.tenant, %{name: "Offset"})
    current = post_deposit!(ctx, offset, ~D[2026-01-15])
    Banking.add_reconciled_transaction!(statement, current.id, ctx.opts)
    view |> form("#reconciliation-adjustment-form") |> render_submit()

    assert has_element?(
             view,
             "#flash-error",
             "The cleared balance changed. Review the adjustment again."
           )

    assert has_element?(
             view,
             "tr[phx-value-entry-id='#{current.id}'] input[phx-click='toggle_cleared'][checked]"
           )
  end

  test "completion asks for review when another tab swaps equal-value selections", ctx do
    {view, first, second} = register_with_selected_deposit(ctx, "10")
    swap_in_another_tab(ctx, first, second)
    complete = "button[phx-click='complete_reconciliation']:not([disabled])"
    view |> element(complete) |> render_click()

    assert has_element?(view, "#flash-error", "The cleared selections changed.")
    assert has_element?(view, checkbox(second) <> "[checked]")
    assert has_element?(view, checkbox(first) <> ":not([checked])")
    assert [%{status: "in_progress"}] = statements(ctx)

    view |> element(complete) |> render_click()
    assert [%{status: "completed", reconciled_transaction_ids: ids}] = statements(ctx)
    assert ids == [second.id]
  end

  test "an equal-value swap requires a fresh adjustment preview before posting", ctx do
    {view, first, second} = register_with_selected_deposit(ctx, "20")
    view |> element("button[phx-click='show_adjustment']") |> render_click()
    swap_in_another_tab(ctx, first, second)
    view |> form("#reconciliation-adjustment-form") |> render_submit()

    assert has_element?(view, "#flash-error", "The cleared selections changed.")
    assert has_element?(view, checkbox(second) <> "[checked]")
    assert [%{status: "in_progress", adjustment_je_id: nil}] = statements(ctx)
    assert length(Ledger.list_journal_entries!(ctx.opts)) == 2

    post_adjustment(view)
    assert [%{status: "completed", reconciled_transaction_ids: ids}] = statements(ctx)
    assert ids == [second.id]
    assert length(Ledger.list_journal_entries!(ctx.opts)) == 3
  end

  test "a reversed selection is removed for review before the remaining selection can complete",
       ctx do
    {view, reversed, kept} = register_with_selected_deposit(ctx, "10")
    view |> element(checkbox(kept)) |> render_click()
    [draft] = statements(ctx)

    reversed
    |> Ash.load!(:lines, ctx.opts)
    |> JournalEntryReversal.build_reversal_attrs(ctx.tenant.id)
    |> Ledger.create_journal_entry!(ctx.opts)

    Ledger.mark_reversed_journal_entry!(reversed, ctx.opts)
    assert {:error, error} = Banking.complete_bank_reconciliation(draft, %{}, ctx.opts)
    assert Exception.message(error) =~ "no longer eligible"

    resumed = open_register(ctx)
    start(resumed)
    complete = "button[phx-click='complete_reconciliation']:not([disabled])"
    resumed |> element(complete) |> render_click()

    assert has_element?(resumed, "#flash-error", "The cleared selections changed.")

    assert [%{status: "in_progress", reconciled_transaction_ids: ids, transaction_count: 1}] =
             statements(ctx)

    assert ids == [kept.id]
    resumed |> element(complete) |> render_click()
    assert has_element?(resumed, "tr[phx-value-entry-id='#{kept.id}'] [title=Reconciled]")
    refute has_element?(resumed, "tr[phx-click*='rev-detail-#{reversed.id}'] [title=Reconciled]")
    [completed] = statements(ctx)

    assert {:ok, report} =
             ReconciliationReport.read(ctx.tenant.id, ctx.opts[:actor], completed.id)

    assert Enum.map(report.cleared_transactions, & &1.entry_id) == [kept.id]
  end

  test "confirming a USD adjustment after the ledger switches to EUR leaves the draft open",
       ctx do
    view = open_register(ctx)
    start(view)
    submit_period(view, ~D[2026-01-01], ~D[2026-01-31], "10")
    assert [%{id: id, statement_currency: "USD", functional_currency: "USD"}] = statements(ctx)
    view |> element("button[phx-click='show_adjustment']") |> render_click()

    assert {:ok, %{functional_currency: "EUR"}} =
             Platform.update_tenant_functional_currency(
               ctx.tenant,
               %{functional_currency: "EUR"},
               ctx.opts
             )

    view |> form("#reconciliation-adjustment-form") |> render_submit()
    assert has_element?(view, "#flash-error", "USD")
    assert has_element?(view, "#flash-error", "EUR")
    assert [%{id: ^id, status: "in_progress", adjustment_je_id: nil}] = statements(ctx)
    assert Ledger.list_journal_entries!(ctx.opts) == []
    assert Decimal.equal?(book_balance(ctx, ~D[2026-01-31]), 0)

    assert {:ok, %{statement_currency: "USD", balanced?: false} = report} =
             ReconciliationReport.read(ctx.tenant.id, ctx.conn.assigns.actor, id)

    assert Decimal.equal?(report.cleared_total, 0)
    assert Decimal.equal?(report.difference, 10)
  end

  test "a password-protected adjustment previews both lines and posts only with the closing password",
       ctx do
    password = "january-close"
    tenant = close_january!(ctx, :password)
    {:ok, _tenant} = Tenants.set_closing_date_password(tenant, password, ctx.opts)
    view = open_register(ctx)
    preview_january_adjustment(view)

    assert has_element?(view, "#reconciliation-adjustment-form", "Debit: #{ctx.cash.name}")
    assert has_element?(view, "#reconciliation-adjustment-form", "Credit: Opening Balance Equity")
    assert has_element?(view, "#reconciliation-adjustment-form", "$10.00")

    assert has_element?(
             view,
             "#reconciliation-adjustment-form input[type=password][name=period_unlock_password]"
           )

    view
    |> form("#reconciliation-adjustment-form", %{period_unlock_password: "incorrect"})
    |> render_submit()

    assert has_element?(view, "#flash-error", "Invalid closing-date password")
    assert [%{status: "in_progress", adjustment_je_id: nil}] = statements(ctx)
    assert [] = Ledger.list_journal_entries!(ctx.opts)

    view |> element("button[phx-click='show_adjustment']") |> render_click()

    view
    |> form("#reconciliation-adjustment-form", %{period_unlock_password: password})
    |> render_submit()

    assert has_element?(view, "#flash-success", "Reconciliation completed with adjustment entry")
    assert [%{status: "completed", adjustment_je_id: id}] = statements(ctx)

    assert [%{id: ^id, status: :posted, entry_date: ~D[2026-01-31]}] =
             Ledger.list_journal_entries!(ctx.opts)

    assert Decimal.equal?(book_balance(ctx, ~D[2026-01-31]), 10)
  end

  test "a hard block takes effect even if the password prompt is already open", ctx do
    tenant = close_january!(ctx, :password)
    {:ok, _tenant} = Tenants.set_closing_date_password(tenant, "january-close", ctx.opts)
    view = open_register(ctx)
    preview_january_adjustment(view)
    close_january!(ctx, :hard_block)

    view
    |> form("#reconciliation-adjustment-form", %{period_unlock_password: "january-close"})
    |> render_submit()

    assert has_element?(view, "#flash-error", "Overrides are not allowed")
    view |> element("button[phx-click='show_adjustment']") |> render_click()
    assert has_element?(view, "#reconciliation-adjustment-form", "Hard block")
    assert has_element?(view, "#reconciliation-adjustment-form", "$10.00")

    refute has_element?(
             view,
             "#reconciliation-adjustment-form input[name=period_unlock_password]"
           )

    refute has_element?(view, "button[form=reconciliation-adjustment-form]:not([disabled])")

    assert [%{status: "in_progress", adjustment_je_id: nil}] = statements(ctx)
    assert [] = Ledger.list_journal_entries!(ctx.opts)
    assert Decimal.equal?(book_balance(ctx, ~D[2026-01-31]), 0)
  end

  test "a member can review a password-protected adjustment but cannot override it", ctx do
    password = "january-close"
    tenant = close_january!(ctx, :password)
    {:ok, tenant} = Tenants.set_closing_date_password(tenant, password, ctx.opts)
    {user, membership} = AccountsFixtures.add_user_to_tenant(tenant, role: :member)
    conn = log_in_user(build_conn(), user, tenant, membership, native_session: true)

    view = open_register(%{ctx | conn: conn})
    preview_january_adjustment(view)
    assert has_element?(view, "#reconciliation-adjustment-form", "Only an administrator")

    refute has_element?(
             view,
             "#reconciliation-adjustment-form input[name=period_unlock_password]"
           )

    refute has_element?(view, "button[form=reconciliation-adjustment-form]:not([disabled])")

    view
    |> form("#reconciliation-adjustment-form")
    |> render_submit(%{period_unlock_password: password})

    assert has_element?(view, "button[phx-click='show_adjustment']")
    assert [%{status: "in_progress", adjustment_je_id: nil}] = statements(ctx)
    assert [] = Ledger.list_journal_entries!(ctx.opts)
  end

  test "February waits for January and uses January's completed ending balance", ctx do
    january_tab = open_register(ctx)
    february_tab = open_register(ctx)
    start(january_tab)
    start(february_tab)
    submit_period(january_tab, ~D[2026-01-01], ~D[2026-01-31], "10")
    submit_period(february_tab, ~D[2026-02-01], ~D[2026-02-28], "10")

    assert has_element?(february_tab, "#flash-error", "open reconciliation")
    assert has_element?(february_tab, "#reconcile-form")
    february_tab |> element("button[phx-click='cancel_reconciliation']") |> render_click()
    assert [%{statement_end_date: ~D[2026-01-31], status: "in_progress"}] = statements(ctx)
    assert Ledger.list_journal_entries!(ctx.opts) == []

    post_adjustment(january_tab)
    start(january_tab)
    submit_period(january_tab, ~D[2026-02-01], ~D[2026-02-28], "10")
    january_tab |> element("button[phx-click='complete_reconciliation']") |> render_click()
    assert render(january_tab) =~ "Reconciliation completed successfully"

    assert [january, february] = Enum.sort_by(statements(ctx), & &1.statement_end_date, Date)
    assert january.status == "completed"
    assert february.status == "completed"
    assert Decimal.equal?(february.beginning_balance, 10)
    assert is_nil(february.adjustment_je_id)
    assert [%{id: id}] = Ledger.list_journal_entries!(ctx.opts)
    assert january.adjustment_je_id == id
    assert Decimal.equal?(book_balance(ctx, ~D[2026-02-28]), 10)
  end

  test "a fresh tab resumes the saved January draft and can explicitly discard it", ctx do
    first_tab = open_register(ctx)
    start(first_tab)
    submit_period(first_tab, ~D[2026-01-01], ~D[2026-01-31], "10")
    assert [%{id: draft_id}] = statements(ctx)

    next_tab = open_register(ctx)
    start(next_tab)
    refute has_element?(next_tab, "#reconcile-form")
    assert has_element?(next_tab, "button[phx-click='show_adjustment']")
    assert [%{id: ^draft_id, status: "in_progress"}] = statements(ctx)

    next_tab
    |> element("button[phx-click='discard_reconciliation'][data-confirm]")
    |> render_click()

    refute Enum.any?(statements(ctx), &(&1.status == "in_progress"))
    start(next_tab)
    submit_period(next_tab, ~D[2026-02-01], ~D[2026-02-28], "0")

    assert Enum.any?(
             statements(ctx),
             &(&1.statement_end_date == ~D[2026-02-28] and &1.status == "in_progress")
           )

    assert Ledger.list_journal_entries!(ctx.opts) == []
  end

  defp post_deposit!(ctx, offset, date) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: ctx.tenant.id,
        status: :posted,
        entry_date: date,
        lines: [
          %{line_number: 1, account_id: ctx.cash.id, debit_amount: 10},
          %{line_number: 2, account_id: offset.id, credit_amount: 10}
        ]
      },
      ctx.opts
    )
  end

  defp register_with_selected_deposit(ctx, ending) do
    offset = gl_account!(ctx.tenant, %{name: "Offset"})
    first = post_deposit!(ctx, offset, ~D[2026-01-15])
    second = post_deposit!(ctx, offset, ~D[2026-01-16])
    view = open_register(ctx)
    start(view)
    submit_period(view, ~D[2026-01-01], ~D[2026-01-31], ending)
    view |> element(checkbox(first)) |> render_click()
    {view, first, second}
  end

  defp swap_in_another_tab(ctx, first, second) do
    view = open_register(ctx)
    start(view)
    view |> element(checkbox(first) <> "[checked]") |> render_click()
    view |> element(checkbox(second)) |> render_click()
  end

  defp checkbox(entry), do: "input[phx-click='toggle_cleared'][phx-value-id='#{entry.id}']"

  defp close_january!(ctx, mode) do
    {:ok, tenant} =
      Tenants.set_closing_date(
        ctx.tenant,
        %{books_closed_through: ~D[2026-01-31], closing_date_enforcement: mode},
        ctx.opts
      )

    tenant
  end

  defp preview_january_adjustment(view) do
    start(view)
    submit_period(view, ~D[2026-01-01], ~D[2026-01-31], "10")
    view |> element("button[phx-click='show_adjustment']") |> render_click()
  end

  defp open_register(ctx) do
    {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts/#{ctx.cash.id}")
    view
  end

  defp start(view) do
    view |> element("button[phx-click='start_reconciliation']") |> render_click()
    render(view)
  end

  defp submit_period(view, first, last, ending_balance) do
    form =
      form(view, "#reconcile-form", %{
        statement_start_date: Date.to_iso8601(first),
        statement_end_date: Date.to_iso8601(last),
        statement_ending_balance: ending_balance
      })

    render_change(form)
    render_submit(form)
  end

  defp post_adjustment(view) do
    view |> element("button[phx-click='show_adjustment']") |> render_click()
    view |> form("#reconciliation-adjustment-form") |> render_submit()
    assert render(view) =~ "Reconciliation completed with adjustment entry"
  end

  defp statements(ctx), do: Banking.list_gl_reconciliations_for_account!(ctx.cash.id, ctx.opts)

  defp book_balance(ctx, date) do
    Explorer.balance(ctx.tenant.id, ctx.conn.assigns.actor, ctx.cash.id, date).balance
  end
end

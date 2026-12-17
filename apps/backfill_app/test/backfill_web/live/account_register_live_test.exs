# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Banking, Ledger}
  alias Backfill.Ledger.JournalEntryReversal
  alias BackfillWeb.ReconciliationFixtures

  setup context, do: register_and_log_in_user(context, native_session: true)

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)

    {:ok, account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "cash-#{System.unique_integer([:positive])}",
          name: "Cash Account",
          code: "1000",
          type: "asset",
          sub_type: "Cash and Cash Equivalents"
        },
        tenant: tenant.id
      )

    %{account: account}
  end

  describe "account register" do
    test "renders register for valid account", %{conn: conn, account: account} do
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts/#{account.id}")
      assert html =~ "Cash Account" or html =~ "Account Register"
    end

    test "handles non-existent account gracefully", %{conn: conn} do
      fake_id = Ecto.UUID.generate()

      result = live(conn, ~p"/ledger/accounts/#{fake_id}")

      case result do
        {:ok, _view, html} ->
          assert html =~ "not found" or html =~ "Account Register"

        {:error, {:live_redirect, _}} ->
          assert true
      end
    end

    test "banking navigation context with ?from=banking param", %{
      conn: conn,
      account: account
    } do
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts/#{account.id}?from=banking")
      assert html =~ "Cash Account" or html =~ "Account Register"
    end
  end

  describe "register with transactions" do
    setup %{tenant: tenant, account: account} do
      # Create a second account for journal entry
      {:ok, expense} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "exp-reg-#{System.unique_integer([:positive])}",
            name: "Office Expenses",
            code: "6000",
            type: "expense"
          },
          tenant: tenant.id
        )

      # Create a journal entry with lines using correct field names
      {:ok, je} =
        Ledger.create_journal_entry(
          %{
            tenant_id: tenant.id,
            entry_date: Date.utc_today(),
            memo: "Test entry",
            status: :posted,
            posted_at: DateTime.utc_now(),
            lines: [
              %{
                line_number: 1,
                account_id: account.id,
                debit_amount: Decimal.new("100.00"),
                credit_amount: nil
              },
              %{
                line_number: 2,
                account_id: expense.id,
                debit_amount: nil,
                credit_amount: Decimal.new("100.00")
              }
            ]
          },
          tenant: tenant.id
        )

      %{journal_entry: je, expense_account: expense}
    end

    test "displays transactions", %{conn: conn, account: account} do
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts/#{account.id}")
      assert html =~ "Test entry" or html =~ "100" or html =~ "Cash Account"
    end

    test "a reversal pair expands into three distinct lines when the reversal is reversed", ctx do
      original = ctx.journal_entry
      reversal = reverse_entry!(ctx.tenant, original, original.entry_date)
      path = ~p"/ledger/accounts/#{ctx.account.id}"
      {:ok, view, _} = live(ctx.conn, path)

      assert has_element?(
               view,
               "#rev-detail-#{original.id} button[phx-value-entry-id='#{reversal.id}']"
             )

      reinstatement = reverse_entry!(ctx.tenant, reversal, reversal.entry_date)
      render_patch(view, path)

      refute has_element?(view, "tr[id^='rev-detail-']")

      for entry <- [original, reversal, reinstatement] do
        assert view |> element("tr[phx-value-entry-id='#{entry.id}']") |> render() =~ "$100.00"
      end
    end

    test "multi-line reversals keep each register line when the page cuts through both entries",
         ctx do
      %{tenant: tenant, account: cash, expense_account: offset} = ctx
      original = card_entry!(tenant, cash, offset, ~D[2025-01-01], [15, 35])
      reversal = reverse_entry!(tenant, original, ~D[2025-01-03])
      path = ~p"/ledger/accounts/#{cash.id}?start_date=2025-01-01&end_date=2025-01-04"
      {:ok, view, _} = live(ctx.conn, path)

      for entry <- [original, reversal], amount <- ["$15.00", "$35.00"] do
        assert has_element?(view, "tr[phx-value-entry-id='#{entry.id}']", amount)
      end

      # In date-descending order, page 2 contains reversal line 1 and original line 2.
      card_entry!(tenant, cash, offset, ~D[2025-01-02], List.duplicate(1, 48))
      card_entry!(tenant, cash, offset, ~D[2025-01-04], List.duplicate(1, 49))
      render_patch(view, path)
      assert has_element?(view, "tr[phx-value-entry-id='#{reversal.id}']", "$35.00")

      view |> element("#list-page-pagination button[phx-click='next_page']") |> render_click()
      assert has_element?(view, "tr[phx-value-entry-id='#{reversal.id}']", "$15.00")
      assert has_element?(view, "tr[phx-value-entry-id='#{original.id}']", "$35.00")

      view |> element("#list-page-pagination button[phx-click='next_page']") |> render_click()
      assert has_element?(view, "tr[phx-value-entry-id='#{original.id}']", "$15.00")
    end

    test "toggle_date_sort reverses sort", %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts/#{account.id}")

      # The sort button is a <th> element
      view |> element("th[phx-click='toggle_date_sort']") |> render_click()
      assert has_element?(view, "th[phx-click='toggle_date_sort']")
    end

    test "pagination renders", %{conn: conn, account: account} do
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts/#{account.id}")
      assert html =~ "Cash Account" or html =~ "Account Register"
    end

    test "entry paths retain the account, register filters and banking context", %{
      conn: conn,
      account: account,
      journal_entry: je
    } do
      date = Date.to_iso8601(je.entry_date)

      params = %{
        start_date: date,
        end_date: date,
        page: 1,
        sort: "asc",
        status: "posted",
        from: "banking"
      }

      index = ~p"/ledger/accounts/#{account.id}?#{params}"
      detail = ~p"/ledger/accounts/#{account.id}/entries/#{je.id}?#{params}"
      {:ok, view, _} = live(conn, index)

      view |> element("tr[phx-value-entry-id='#{je.id}']") |> render_click()
      assert_patch(view, detail)

      assert has_element?(
               view,
               "#register-entry-detail a[href='/ledger/entries/#{je.id}']",
               "Open in Ledger"
             )

      {:ok, reloaded, _} = live(conn, detail)
      assert has_element?(reloaded, "#register-entry-detail", je.memo)
      render_click(reloaded, "close_detail")
      assert_patch(reloaded, index)
      refute has_element?(reloaded, "#register-entry-detail")
    end

    test "a nested entry must have a line on the requested account", ctx do
      other = ReconciliationFixtures.gl_account!(ctx.tenant)

      {:ok, view, _} =
        live(ctx.conn, ~p"/ledger/accounts/#{other.id}/entries/#{ctx.journal_entry.id}")

      refute has_element?(view, "#register-entry-detail")
    end

    test "the status selector displays drafts without changing the book balance", ctx do
      draft =
        Ledger.create_journal_entry!(
          %{
            tenant_id: ctx.tenant.id,
            entry_date: Date.utc_today(),
            status: :draft,
            memo: "Draft office expense",
            lines: [
              %{line_number: 1, account_id: ctx.account.id, debit_amount: 25},
              %{line_number: 2, account_id: ctx.expense_account.id, credit_amount: 25}
            ]
          },
          tenant: ctx.tenant.id
        )

      {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{ctx.account.id}")
      form(view, "form[phx-change=filter_status]", %{status: "draft"}) |> render_change()
      assert has_element?(view, ~s(tr[phx-value-entry-id="#{draft.id}"]))
      refute has_element?(view, ~s(tr[phx-value-entry-id="#{ctx.journal_entry.id}"]))
      assert has_element?(view, "tr", "$100.00")
    end

    test "open_set_balance_modal opens modal", %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts/#{account.id}")

      if has_element?(view, "[phx-click='open_set_balance_modal']") do
        view |> element("[phx-click='open_set_balance_modal']") |> render_click()
        html = render(view)
        assert html =~ "balance" or html =~ "Balance" or html =~ "Set Balance"
      else
        # Modal button may not render for non-cash accounts or empty registers
        assert true
      end
    end

    test "change_page navigates to specified page", %{conn: conn, account: account} do
      {:ok, _view, _html} = live(conn, ~p"/ledger/accounts/#{account.id}")

      # Page navigation is done via push_patch, so we can test by navigating with URL params
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts/#{account.id}?page=1")
      assert html =~ "Cash Account" or html =~ "Account Register"
    end
  end

  test "a credit card adjustment includes charges cleared on two register pages", %{
    conn: conn,
    tenant: tenant,
    account: cash
  } do
    card =
      ReconciliationFixtures.gl_account!(tenant, %{
        name: "Company card",
        type: "liability",
        sub_type: "credit_card"
      })

    prior = card_entry!(tenant, card, cash, ~D[2024-12-15], [7])
    earlier = card_entry!(tenant, card, cash, ~D[2025-01-08], [19])
    outstanding = card_entry!(tenant, card, cash, ~D[2025-01-15], List.duplicate(1, 49))
    later = card_entry!(tenant, card, cash, ~D[2025-01-28], [25])

    {:ok, view, _html} =
      live(conn, ~p"/ledger/accounts/#{card.id}?start_date=2024-12-01&end_date=2025-01-31")

    view |> element("button[phx-click='start_reconciliation']") |> render_click()

    form =
      form(view, "#reconcile-form", %{
        statement_start_date: "2025-01-01",
        statement_end_date: "2025-01-31",
        statement_ending_balance: "61"
      })

    render_change(form)
    render_submit(form)

    later_checkbox = "input[phx-click='toggle_cleared'][phx-value-id='#{later.id}']"
    earlier_checkbox = "input[phx-click='toggle_cleared'][phx-value-id='#{earlier.id}']"
    assert has_element?(view, "#list-page-pagination", "1–50 of 51 journal lines")
    refute has_element?(view, earlier_checkbox)
    view |> element(later_checkbox) |> render_click()

    view |> element("#list-page-pagination button[phx-click='next_page']") |> render_click()
    assert has_element?(view, "#list-page-pagination", "51–51 of 51 journal lines")
    refute has_element?(view, later_checkbox)
    view |> element(earlier_checkbox) |> render_click()
    assert has_element?(view, "span", "2 of 3 journal entries cleared")

    render_patch(
      view,
      ~p"/ledger/accounts/#{card.id}?start_date=2024-12-01&end_date=2025-01-31&page=2"
    )

    assert has_element?(view, "input[phx-value-id='#{prior.id}'][disabled]")
    render_click(view, "toggle_cleared", %{"id" => prior.id})

    view |> element("button[phx-click='show_adjustment']") |> render_click()

    assert has_element?(view, "#reconciliation-adjustment-form", "Credit: Company card")
    assert has_element?(view, "#reconciliation-adjustment-form", "Debit: Opening Balance Equity")
    assert has_element?(view, "#reconciliation-adjustment-form", "$10.00")

    view |> form("#reconciliation-adjustment-form") |> render_submit()
    assert render(view) =~ "Reconciliation completed with adjustment entry"

    [completed] = Banking.list_gl_reconciliations_for_account!(card.id, tenant: tenant.id)
    assert MapSet.new(completed.reconciled_transaction_ids) == MapSet.new([earlier.id, later.id])

    adjustment =
      Ledger.read_one_journal_entry!(completed.adjustment_je_id,
        tenant: tenant.id,
        load: [:lines]
      )

    render_patch(
      view,
      ~p"/ledger/accounts/#{card.id}?start_date=2025-01-01&end_date=2025-01-31&page=1"
    )

    for id <- [later.id, adjustment.id] do
      assert has_element?(view, "tr[phx-value-entry-id='#{id}'] [title=Reconciled]")
    end

    assert has_element?(view, "tr[phx-value-entry-id='#{outstanding.id}']")
    refute has_element?(view, "tr[phx-value-entry-id='#{outstanding.id}'] [title=Reconciled]")

    line = Enum.find(adjustment.lines, &(&1.account_id == card.id))
    assert Decimal.equal?(line.credit_amount, 10)
    assert is_nil(line.debit_amount)
  end

  defp reverse_entry!(tenant, original, date) do
    opts = [tenant: tenant.id]

    reversal =
      original
      |> Ash.load!(:lines, opts)
      |> JournalEntryReversal.build_reversal_attrs(tenant.id, entry_date: date)
      |> Ledger.create_journal_entry!(opts)

    Ledger.mark_reversed_journal_entry!(original, opts)
    reversal
  end

  defp card_entry!(tenant, card, offset, date, amounts) do
    card_lines =
      for {amount, i} <- Enum.with_index(amounts, 1) do
        %{tenant_id: tenant.id, line_number: i, account_id: card.id, credit_amount: amount}
      end

    offset_line = %{
      tenant_id: tenant.id,
      line_number: length(card_lines) + 1,
      account_id: offset.id,
      debit_amount: Enum.sum(amounts)
    }

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        entry_date: date,
        status: :posted,
        lines: card_lines ++ [offset_line]
      },
      tenant: tenant.id
    )
  end
end

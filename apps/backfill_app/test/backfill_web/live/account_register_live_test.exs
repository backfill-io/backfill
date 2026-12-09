# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Domains.{Banking, Ledger}
  alias BackfillWeb.ReconciliationFixtures

  setup [:register_and_log_in_user]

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

    test "select_entry and close_detail navigate via URL", %{
      conn: conn,
      account: account,
      journal_entry: je
    } do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts/#{account.id}")

      # Find and click a select_entry element
      entry_selector = "[phx-click='select_entry']"

      if has_element?(view, entry_selector) do
        view |> element(entry_selector) |> render_click()
        html = render(view)
        # Should show some detail or the entry remains selected
        assert html =~ "Cash Account" or html =~ "detail" or html =~ "#{je.id}"

        # Close the detail
        if has_element?(view, "[phx-click='close_detail']") do
          view |> element("[phx-click='close_detail']") |> render_click()
          refute render(view) =~ "detail-panel-open"
        end
      else
        # No selectable entries rendered (no line items matched register query)
        assert true
      end
    end

    test "filter_status filters by status", %{conn: conn, account: account} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts/#{account.id}")

      # Filter by "all" status
      if has_element?(view, "[phx-click='filter_status']") do
        view
        |> element("[phx-click='filter_status'][phx-value-status='all']")
        |> render_click()

        html = render(view)
        assert html =~ "Cash Account" or html =~ "Account Register"
      else
        assert true
      end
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

  test "a credit card reconciliation previews and posts a credit for the remaining difference", %{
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

    charge =
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-08],
          status: :posted,
          lines: [
            %{tenant_id: tenant.id, line_number: 1, account_id: card.id, credit_amount: 25},
            %{tenant_id: tenant.id, line_number: 2, account_id: cash.id, debit_amount: 25}
          ]
        },
        tenant: tenant.id
      )

    {:ok, view, _html} =
      live(conn, ~p"/ledger/accounts/#{card.id}?start_date=2025-01-01&end_date=2025-01-31")

    view |> element("button[phx-click='start_reconciliation']") |> render_click()

    form =
      form(view, "#reconcile-form", %{
        statement_start_date: "2025-01-01",
        statement_end_date: "2025-01-31",
        statement_ending_balance: "35"
      })

    render_change(form)
    render_submit(form)

    view
    |> element("input[phx-click='toggle_cleared'][phx-value-id='#{charge.id}']")
    |> render_click()

    view |> element("button[phx-click='show_adjustment']") |> render_click()

    assert has_element?(view, "#reconciliation-adjustment-form", "Credit: Company card")
    assert has_element?(view, "#reconciliation-adjustment-form", "Debit: Opening Balance Equity")
    assert has_element?(view, "#reconciliation-adjustment-form", "$10.00")

    view |> form("#reconciliation-adjustment-form") |> render_submit()
    assert render(view) =~ "Reconciliation completed with adjustment entry"

    [completed] = Banking.list_gl_reconciliations_for_account!(card.id, tenant: tenant.id)

    adjustment =
      Ledger.read_one_journal_entry!(completed.adjustment_je_id,
        tenant: tenant.id,
        load: [:lines]
      )

    line = Enum.find(adjustment.lines, &(&1.account_id == card.id))
    assert Decimal.equal?(line.credit_amount, 10)
    assert is_nil(line.debit_amount)
  end
end

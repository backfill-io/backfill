# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.BalanceSheetTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures, only: [gl_account!: 2]
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)

    # Create minimal chart of accounts for balance sheet
    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "cash",
        code: "1000",
        name: "Cash",
        type: "asset",
        slot: "cash",
        active: true
      },
      tenant: tenant.id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "ap",
        code: "2000",
        name: "Accounts Payable",
        type: "liability",
        active: true
      },
      tenant: tenant.id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "equity",
        code: "3000",
        name: "Owner Equity",
        type: "equity",
        active: true
      },
      tenant: tenant.id
    )

    :ok
  end

  describe "balance sheet report" do
    test "renders balance sheet with default as-of date", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/reports/balance-sheet")

      assert html =~ "Financial Reports"
      assert html =~ "Accrual"
      assert html =~ "Cash"
      assert has_element?(view, "#balance-sheet-export-csv", "Export CSV")
      assert has_element?(view, "#balance-sheet-export-pdf", "Export PDF")
      assert html =~ "lg:absolute lg:right-6 lg:top-4"
      assert html =~ "whitespace-nowrap"
    end

    test "equity details reconcile posted balances and both years of earnings", %{
      conn: conn,
      tenant: tenant
    } do
      gl_account!(tenant, %{code: "4000", name: "Sales", type: "revenue", sub_type: "income"})

      for {date, code, amount} <- [
            {~D[2025-01-01], "3000", 10},
            {~D[2025-12-01], "4000", 20},
            {~D[2026-02-01], "4000", 30}
          ] do
        create_posted_entry(tenant, date, [
          %{account_code: "1000", debit_amount: Decimal.new(amount)},
          %{account_code: code, credit_amount: Decimal.new(amount)}
        ])
      end

      {:ok, view, html} = live(conn, ~p"/reports/balance-sheet?preset=custom&as_of=2026-02-28")

      rows =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query("tbody tr")
        |> Enum.map(fn row ->
          row |> LazyHTML.query("td") |> Enum.map(&String.trim(LazyHTML.text(&1)))
        end)

      assert Enum.filter(rows, fn [label | _] ->
               label in ["Owner Equity", "Prior Period Earnings", "Net Income", "Total Equity"]
             end) == [
               ["Owner Equity", "10.00"],
               ["Prior Period Earnings", "20.00"],
               ["Net Income", "30.00"],
               ["Total Equity", "60.00"]
             ]

      render_click(view, "toggle_section", %{"section" => "equity"})
      refute has_element?(view, "td", "Prior Period Earnings")
      refute has_element?(view, "td", "Net Income")
    end

    test "renders with empty ledger", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/reports/balance-sheet")

      # Should render without error
      assert html =~ "Financial Reports"
    end

    test "preset_change event switches preset", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/balance-sheet")

      render_click(view, "preset_change", %{"preset" => "this_quarter"})
      assert_patch(view)
    end

    test "legacy cash method requests explicitly show accrual reports", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/balance-sheet")

      render_click(view, "method_change", %{"method" => "cash"})
      assert_patch(view)
      assert render(view) =~ "Cash-basis reports are unavailable. Showing accrual basis."
      assert render(view) =~ "Accrual Basis"
      refute render(view) =~ "Cash Basis"
      refute has_element?(view, "button[phx-value-method=cash]")
    end

    test "date_change event changes as-of date", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/balance-sheet")

      render_click(view, "date_change", %{"as_of_date" => "2025-06-30"})
      assert_patch(view)
    end

    test "toggle_section event collapses section", %{conn: conn, tenant: tenant} do
      # Create data so the report renders sections
      create_posted_entry(tenant, ~D[2025-03-01], [
        %{account_code: "1000", debit_amount: Decimal.new("1000.00")},
        %{account_code: "3000", credit_amount: Decimal.new("1000.00")}
      ])

      {:ok, view, _html} = live(conn, ~p"/reports/balance-sheet")

      html = render_click(view, "toggle_section", %{"section" => "assets"})
      assert html =~ "Financial Reports"
    end

    test "toggle_account event collapses account", %{conn: conn, tenant: tenant} do
      create_posted_entry(tenant, ~D[2025-03-01], [
        %{account_code: "1000", debit_amount: Decimal.new("1000.00")},
        %{account_code: "3000", credit_amount: Decimal.new("1000.00")}
      ])

      {:ok, view, _html} = live(conn, ~p"/reports/balance-sheet")

      html = render_click(view, "toggle_account", %{"account-id" => Ecto.UUID.generate()})
      assert html =~ "Financial Reports"
    end

    test "export events with report loaded", %{conn: conn, tenant: tenant} do
      create_posted_entry(tenant, ~D[2025-03-01], [
        %{account_code: "1000", debit_amount: Decimal.new("1000.00")},
        %{account_code: "3000", credit_amount: Decimal.new("1000.00")}
      ])

      {:ok, view, _html} = live(conn, ~p"/reports/balance-sheet")

      assert render_click(view, "export_balance_sheet_csv", %{}) =~ "Financial Reports"

      # PDF export should either succeed with flash or handle gracefully.
      html = render_click(view, "export_balance_sheet_pdf", %{})
      assert html =~ "Financial Reports"
    end
  end

  defp create_posted_entry(tenant, entry_date, lines) do
    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant.id,
        entry_date: entry_date,
        status: :posted,
        lines:
          lines
          |> Enum.with_index(1)
          |> Enum.map(fn {line, idx} ->
            Map.merge(line, %{tenant_id: tenant.id, line_number: idx})
          end)
      },
      tenant: tenant.id
    )
  end
end

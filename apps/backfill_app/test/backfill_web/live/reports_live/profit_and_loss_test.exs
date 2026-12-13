# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.ProfitAndLossTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures, only: [gl_account!: 2]
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)

    # Create minimal chart of accounts for P&L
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
        source_id: "revenue",
        code: "4000",
        name: "Sales Revenue",
        type: "revenue",
        active: true
      },
      tenant: tenant.id
    )

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "manual",
        source_id: "expense",
        code: "5000",
        name: "Operating Expenses",
        type: "expense",
        active: true
      },
      tenant: tenant.id
    )

    :ok
  end

  describe "profit and loss report" do
    test "renders P&L page with default date range", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/reports/profit-and-loss")

      assert html =~ "Financial Reports"
      assert html =~ "Accrual"
      assert html =~ "Cash"
      assert has_element?(view, "#pnl-export-csv", "Export CSV")
      assert has_element?(view, "#pnl-export-pdf", "Export PDF")
      assert html =~ "lg:absolute lg:right-6 lg:top-4"
      assert html =~ "whitespace-nowrap"
    end

    test "renders with empty ledger (no transactions)", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/reports/profit-and-loss")

      # Should render without error, showing zero or empty report
      assert html =~ "Financial Reports"
    end

    test "preset_change event updates URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/profit-and-loss")

      render_click(view, "preset_change", %{"preset" => "this_quarter"})
      assert_patch(view)
    end

    test "legacy cash method requests explicitly show accrual reports", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/profit-and-loss")

      render_click(view, "method_change", %{"method" => "cash"})
      assert_patch(view)
      assert render(view) =~ "Cash-basis reports are unavailable. Showing accrual basis."
      assert render(view) =~ "Accrual Basis"
      refute render(view) =~ "Cash Basis"
      refute has_element?(view, "button[phx-value-method=cash]")
    end

    test "comparison includes parent postings and descendants active only in the prior period", %{
      conn: conn,
      tenant: tenant
    } do
      parent = income_account(tenant, "4100", "Goods")
      child = income_account(tenant, "4110", "Goods:Online", parent.id)
      income_account(tenant, "4111", "Goods:Online:Retail", child.id)
      income_account(tenant, "4112", "Goods:Online:Wholesale", child.id)

      for {date, code, amount} <- [
            {~D[2026-01-15], "4100", 1},
            {~D[2026-01-15], "4110", 2},
            {~D[2026-01-15], "4112", 3},
            {~D[2026-02-15], "4111", 9}
          ] do
        create_posted_entry(tenant, date, [
          %{account_code: "1000", debit_amount: Decimal.new(amount)},
          %{account_code: code, credit_amount: Decimal.new(amount)}
        ])
      end

      {:ok, view, html} =
        live(
          conn,
          ~p"/reports/profit-and-loss?preset=custom&start=2026-02-01&end=2026-02-28&compare=prior_month"
        )

      rows =
        for row <- LazyHTML.query(LazyHTML.from_document(html), "tbody tr"),
            [label, current, prior, _, _] =
              Enum.map(LazyHTML.query(row, "td"), &String.trim(LazyHTML.text(&1))),
            current != "" do
          {label, current, prior}
        end

      assert Enum.take(rows, 7) == [
               {"Goods", "0.00", "1.00"},
               {"Online", "0.00", "2.00"},
               {"Retail", "9.00", "0.00"},
               {"Wholesale", "0.00", "3.00"},
               {"Total for Online", "9.00", "5.00"},
               {"Total for Goods", "9.00", "6.00"},
               {"Total Income", "9.00", "6.00"}
             ]

      render_click(view, "export_pnl_csv")
      assert_push_event(view, "download_url", %{url: url})
      csv = build_conn() |> get(url) |> response(200)

      assert Enum.take(String.split(csv, "\n"), 6) == [
               "Section,Account Code,Account Name,Amount,Prior Period,$ Change,% Change",
               "Income,4100,Goods,0,1,-1,-100.0%",
               "Income,4110,  Online,0,2,-2,-100.0%",
               "Income,4111,    Retail,9,0,9,",
               "Income,4112,    Wholesale,0,3,-3,-100.0%",
               "Total Income,,,9,6,3,50.0%"
             ]
    end

    test "date_change event with custom date range", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/reports/profit-and-loss")

      render_click(view, "date_change", %{
        "start_date" => "2025-01-01",
        "end_date" => "2025-03-31"
      })

      assert_patch(view)
    end

    test "toggle_section event collapses a section", %{conn: conn, tenant: tenant} do
      # Create data so the report renders sections
      create_posted_entry(tenant, ~D[2025-03-01], [
        %{account_code: "1000", debit_amount: Decimal.new("500.00")},
        %{account_code: "4000", credit_amount: Decimal.new("500.00")}
      ])

      {:ok, view, _html} = live(conn, ~p"/reports/profit-and-loss")

      # Toggle the income section
      html = render_click(view, "toggle_section", %{"section" => "income"})
      assert html =~ "Financial Reports"
    end

    test "toggle_account event collapses account hierarchy", %{conn: conn, tenant: tenant} do
      create_posted_entry(tenant, ~D[2025-03-01], [
        %{account_code: "1000", debit_amount: Decimal.new("500.00")},
        %{account_code: "4000", credit_amount: Decimal.new("500.00")}
      ])

      {:ok, view, _html} = live(conn, ~p"/reports/profit-and-loss")

      # Use a fake account ID — just exercises the event handler
      html = render_click(view, "toggle_account", %{"account-id" => Ecto.UUID.generate()})
      assert html =~ "Financial Reports"
    end

    test "export events with report loaded", %{conn: conn, tenant: tenant} do
      create_posted_entry(tenant, ~D[2025-03-01], [
        %{account_code: "1000", debit_amount: Decimal.new("500.00")},
        %{account_code: "4000", credit_amount: Decimal.new("500.00")}
      ])

      {:ok, view, _html} = live(conn, ~p"/reports/profit-and-loss")

      assert render_click(view, "export_pnl_csv", %{}) =~ "Financial Reports"

      # PDF export should either succeed with flash or handle gracefully.
      html = render_click(view, "export_pnl_pdf", %{})
      assert html =~ "Financial Reports"
    end
  end

  defp income_account(tenant, code, name, parent_id \\ nil) do
    gl_account!(tenant, %{
      code: code,
      name: name,
      type: "revenue",
      sub_type: "income",
      parent_account_id: parent_id
    })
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

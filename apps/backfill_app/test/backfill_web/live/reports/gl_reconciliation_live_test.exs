# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.GLReconciliationLiveTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Accounts.Authentication
  alias Backfill.Actor
  alias Backfill.Domains.{Banking, Ledger, Platform}
  alias Backfill.Ledger.BalanceAdjustment
  alias BackfillWeb.ReportsLive.Reconciliation
  alias Phoenix.LiveView.{Socket, Utils}

  setup [:register_and_log_in_user]

  setup %{conn: conn, user: user, tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)

    conn =
      conn
      |> delete_session(:current_user_id)
      |> put_session(:user_token, Authentication.generate_session_token(user))

    %{conn: conn, cash: gl_account!(tenant)}
  end

  setup :isolate_pdf_exports

  defp isolate_pdf_exports(%{tmp_dir: tmp_dir}) do
    previous_dir = Application.fetch_env(:backfill_core, :csv_export_base_dir)
    Application.put_env(:backfill_core, :csv_export_base_dir, tmp_dir)

    on_exit(fn ->
      case previous_dir do
        {:ok, dir} -> Application.put_env(:backfill_core, :csv_export_base_dir, dir)
        :error -> Application.delete_env(:backfill_core, :csv_export_base_dir)
      end
    end)

    :ok
  end

  defp isolate_pdf_exports(_context), do: :ok

  @tag :tmp_dir
  test "a draft and its completed report use the GL statement tolerances", ctx do
    statement =
      reconciliation!(ctx.tenant, ctx.cash, %{
        statement_ending_balance: "0.01",
        functional_statement_ending_balance: "0.01",
        functional_ending_book_balance: 0,
        statement_tolerance: "0.01",
        functional_tolerance: "0.01"
      })

    {:ok, view, _} = live(ctx.conn, ~p"/reports/reconciliation/#{statement.id}")
    assert has_element?(view, "h2", "Draft Reconciliation Report")
    assert has_element?(view, ".text-success", "$0.01")
    view |> element("button[phx-click='export_pdf']") |> render_click()
    assert_push_event(view, "download_url", %{url: url})
    assert "%PDF-" <> _ = ctx.conn |> recycle() |> get(url) |> response(200)

    assert {:ok, _} =
             BalanceAdjustment.complete_reconciliation(
               ctx.tenant,
               ctx.cash,
               statement.id,
               :without_adjustment,
               actor: ctx.conn.assigns.actor
             )

    {:ok, completed, _} = live(ctx.conn, ~p"/reports/reconciliation/#{statement.id}")
    refute has_element?(completed, "h2", "Draft")
    assert has_element?(completed, ".text-success", "$0.01")
  end

  @tag :tmp_dir
  test "shows and exports the cleared item beyond the first 200 lines", %{
    conn: conn,
    tenant: tenant,
    cash: cash
  } do
    offset = gl_account!(tenant, %{name: "Offset account"})

    early_lines =
      for i <- 1..200, do: %{account_id: cash.id, debit_amount: 1, memo: "Outstanding line #{i}"}

    entry!(tenant, ~D[2026-01-01], early_lines ++ [%{account_id: offset.id, credit_amount: 200}])

    late =
      entry!(tenant, ~D[2026-01-31], [
        %{account_id: cash.id, debit_amount: 73, memo: "Late cleared deposit"},
        %{account_id: offset.id, credit_amount: 73}
      ])

    reconciliation =
      tenant
      |> reconciliation!(cash, %{
        beginning_balance: 10,
        statement_ending_balance: 83,
        functional_statement_ending_balance: 83,
        functional_ending_book_balance: 83
      })
      |> Banking.update_bank_reconciliation!(%{reconciled_transaction_ids: [late.id]},
        tenant: tenant.id
      )
      |> Banking.complete_bank_reconciliation!(tenant: tenant.id, actor: conn.assigns.actor)

    {:ok, history, _} = live(conn, ~p"/reports/reconciliation")
    assert has_element?(history, "th", "Saved selections")
    assert has_element?(history, ~s|tr[phx-click*="#{reconciliation.id}"] td:nth-child(4)|, "1")

    {:ok, view, _html} = live(conn, ~p"/reports/reconciliation/#{reconciliation.id}")
    assert has_element?(view, "h3", "Cleared Journal Lines (1)")
    assert has_element?(view, "h3", "Outstanding Journal Lines (200)")
    assert has_element?(view, "tbody tr", "Late cleared deposit")
    assert has_element?(view, "tbody tr", "Outstanding line 200")
    assert has_element?(view, "tfoot tr", "$73.00")

    text =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#reconciliation-report")
      |> LazyHTML.text(separator: " ")
      |> String.split()
      |> Enum.join(" ")

    assert text =~ "Opening Balance $10.00"
    assert text =~ "= Cleared Balance $83.00"
    assert text =~ "Statement Balance $83.00"
    assert text =~ "Difference $0.00"

    view |> element("button[phx-click='export_pdf']") |> render_click()
    assert_push_event(view, "download_url", %{url: url})
    download = conn |> recycle() |> get(url)
    assert response_content_type(download, :pdf) =~ "application/pdf"
    assert [disposition] = get_resp_header(download, "content-disposition")
    assert disposition =~ "attachment"
    assert disposition =~ "reconciliation_"
    pdf = response(download, 200)
    assert String.starts_with?(pdf, "%PDF-")
    assert length(Regex.scan(~r{/Type\s*/Page\b}, pdf)) > 1
  end

  @tag :tmp_dir
  test "a completed credit-card statement includes charges, payments and its posted adjustment",
       %{
         conn: conn,
         tenant: tenant,
         cash: cash
       } do
    card =
      gl_account!(tenant, %{name: "Company card", type: "liability", sub_type: "credit_card"})

    charge =
      entry!(tenant, ~D[2026-01-07], [
        %{account_id: card.id, credit_amount: 25, memo: "Card charge"},
        %{account_id: cash.id, debit_amount: 25}
      ])

    payment =
      entry!(tenant, ~D[2026-01-15], [
        %{account_id: card.id, debit_amount: 5, memo: "Card payment"},
        %{account_id: cash.id, credit_amount: 5}
      ])

    {:ok, adjustment} =
      BalanceAdjustment.create_balance_adjustment(tenant, card, Decimal.new(10), ~D[2026-01-31],
        actor: conn.assigns.actor
      )

    statement =
      tenant
      |> reconciliation!(card, %{
        beginning_balance: 100,
        statement_ending_balance: 130,
        functional_statement_ending_balance: 130,
        functional_ending_book_balance: 130
      })
      |> Banking.add_reconciled_transaction!(charge.id, tenant: tenant.id)
      |> Banking.add_reconciled_transaction!(payment.id, tenant: tenant.id)
      |> Banking.complete_bank_reconciliation!(%{adjustment_je_id: adjustment.id},
        tenant: tenant.id,
        actor: conn.assigns.actor
      )

    {:ok, view, _html} = live(conn, ~p"/reports/reconciliation/#{statement.id}")
    assert has_element?(view, "h3", "Cleared Journal Lines (3)")
    assert has_element?(view, "h3", "Outstanding Journal Lines (0)")

    text =
      view
      |> element("#reconciliation-report")
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.text(separator: " ")
      |> String.split()
      |> Enum.join(" ")

    assert text =~ "Card charge $25.00"
    assert text =~ "Card payment -$5.00"
    assert text =~ "Balance adjustment $10.00"
    assert text =~ "= Cleared Balance $130.00"
    assert text =~ "Difference $0.00"

    view |> element("button[phx-click='export_pdf']") |> render_click()
    assert_push_event(view, "download_url", %{url: url})
    assert "%PDF-" <> _ = conn |> recycle() |> get(url) |> response(200)
  end

  test "a missing, foreign, or finance-denied actor loses the loaded report and its export", %{
    tenant: tenant,
    cash: cash,
    conn: conn
  } do
    reconciliation = completed_reconciliation!(tenant, cash)
    params = %{"id" => reconciliation.id}

    socket = %Socket{
      assigns: %{__changed__: %{}, flash: %{}, selected_tenant: tenant, actor: conn.assigns.actor}
    }

    {:ok, socket} = Reconciliation.mount(%{}, %{}, socket)
    {:noreply, loaded} = Reconciliation.handle_params(params, "", socket)
    assert loaded.assigns.report.id == reconciliation.id

    for actor <- [
          nil,
          Actor.for_api_client(%{id: Ecto.UUID.generate()}, scopes: ["finance:read"]),
          Actor.for_api_client(tenant, scopes: ["banking:read"])
        ] do
      stale = Phoenix.Component.assign(loaded, :actor, actor)
      {:noreply, denied} = Reconciliation.handle_params(params, "", stale)
      assert denied.assigns.report == nil
      assert {:live, :redirect, %{to: "/reports/reconciliation"}} = denied.redirected
      assert Phoenix.Flash.get(denied.assigns.flash, :error) == "Reconciliation not found"

      {:noreply, empty_export} = Reconciliation.handle_event("export_pdf", %{}, denied)
      assert Phoenix.Flash.get(empty_export.assigns.flash, :error) == "No report to export"
      assert Utils.get_push_events(empty_export) == []

      {:noreply, denied_export} = Reconciliation.handle_event("export_pdf", %{}, stale)
      assert denied_export.assigns.report == nil
      assert Phoenix.Flash.get(denied_export.assigns.flash, :error) == "Reconciliation not found"
      assert Utils.get_push_events(denied_export) == []
    end
  end

  @tag :tmp_dir
  test "PDF export rechecks a USD report after a EUR journal is cleared", ctx do
    %{conn: conn, tenant: tenant, cash: cash} = ctx
    opts = [tenant: tenant.id, actor: conn.assigns.actor]

    statement =
      reconciliation!(tenant, cash, %{
        statement_ending_balance: 10,
        functional_statement_ending_balance: 10
      })

    {:ok, view, _} = live(conn, ~p"/reports/reconciliation/#{statement.id}")
    assert has_element?(view, "#reconciliation-report", "$10.00")

    Platform.update_tenant_functional_currency!(tenant, %{functional_currency: "EUR"}, opts)
    offset = gl_account!(tenant, %{name: "Offset"})

    entry =
      entry!(tenant, ~D[2026-01-31], [
        %{account_id: cash.id, debit_amount: 10},
        %{account_id: offset.id, credit_amount: 10}
      ])

    assert entry.functional_currency == "EUR"
    Banking.add_reconciled_transaction!(statement, entry.id, opts)

    view |> element("button[phx-click='export_pdf']") |> render_click()
    flash = assert_redirect(view, ~p"/reports/reconciliation")
    assert flash["error"] =~ "currency is unresolved"
    refute_push_event(view, "download_url", _)
  end

  defp entry!(tenant, date, lines) do
    lines =
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, i} -> Map.merge(line, %{tenant_id: tenant.id, line_number: i}) end)

    Ledger.create_journal_entry!(
      %{tenant_id: tenant.id, status: :posted, entry_date: date, lines: lines},
      tenant: tenant.id
    )
  end
end

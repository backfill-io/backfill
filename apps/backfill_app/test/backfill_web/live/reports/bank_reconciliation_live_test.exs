# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.BankReconciliationLiveTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Accounts.Authentication
  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Ledger.Reports.Export
  alias BackfillWeb.ReportsLive.Reconciliation
  alias Phoenix.LiveView.{Socket, Utils}

  setup [:register_and_log_in_user]

  setup %{conn: conn, user: user, tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)

    conn =
      conn
      |> delete_session(:current_user_id)
      |> put_session(:user_token, Authentication.generate_session_token(user))

    %{conn: conn, bank: bank_account!(tenant, %{name: "Café / Checking"})}
  end

  test "a feed statement without a GL account shows saved balances, selected rows and a downloadable PDF",
       %{conn: conn, tenant: tenant, bank: bank} do
    assert is_nil(bank.gl_account_id)
    deposit = transaction!(bank, "Card settlement", "83.42", "USD")
    charge = transaction!(bank, "International purchase", "-17.60", "EUR")
    transaction!(bank, "Unselected purchase", "-10", "USD")

    statement =
      tenant
      |> reconciliation!(bank, %{
        statement_ending_balance: "120.50",
        functional_statement_ending_balance: "120.50",
        ending_book_balance: "115.00",
        functional_ending_book_balance: "115.00",
        fee_amount: "1.50",
        difference: "4.00"
      })
      |> Banking.add_reconciled_transaction!(deposit.id, tenant: tenant.id)
      |> Banking.add_reconciled_transaction!(charge.id, tenant: tenant.id)
      |> complete_legacy_feed_statement!()

    {:ok, view, html} = live(conn, ~p"/reports/reconciliation/#{statement.id}")
    assert html =~ bank.name
    assert has_element?(view, "tbody tr", "Card settlement")
    assert has_element?(view, "tbody td", "$83.42")
    assert has_element?(view, "tbody tr", "International purchase")
    assert has_element?(view, "tbody td", "-€17.60")
    refute html =~ "Unselected purchase"
    refute html =~ "Cleared Total"
    assert html =~ "Outstanding items were not recorded"

    text =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#reconciliation-report")
      |> LazyHTML.text()

    assert text =~ ~r/Statement Ending Balance\s*\$120\.50/
    assert text =~ ~r/Book Balance\s*\$115\.00/
    assert text =~ ~r/Fees\s*\$1\.50/
    assert text =~ ~r/Difference\s*\$4\.00/

    render_click(element(view, "button[phx-click=export_pdf]"))
    assert_push_event(view, "download_url", %{url: url})
    export_id = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    path = Export.pdf_file_path_for_export(tenant.id, export_id)
    on_exit(fn -> File.rm(path) end)
    download = get(conn, url)
    assert "%PDF-" <> _ = response(download, 200)
    assert [header] = get_resp_header(download, "content-disposition")

    assert header =~
             ~s(attachment; filename="2026-01-31 - #{tenant.name} - Caf_ Checking - Reconciliation.pdf")

    assert header =~ "filename*=UTF-8''"
    assert header =~ "%20-%20Caf%C3%A9%20Checking%20-%20Reconciliation.pdf"
  end

  test "functional difference and FX residual explain an unbalanced feed statement", ctx do
    statement =
      completed_reconciliation!(ctx.tenant, ctx.bank, %{
        ending_book_balance: "100",
        difference: "0",
        functional_currency: "EUR",
        fx_rate: "0.9",
        functional_statement_ending_balance: "90.01",
        functional_ending_book_balance: "90",
        functional_difference: "0.01",
        fx_residual: "0.01"
      })

    {:ok, view, html} = live(ctx.conn, ~p"/reports/reconciliation/#{statement.id}")

    text =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#reconciliation-report")
      |> LazyHTML.text()

    assert text =~ ~r/Functional Difference \(EUR\)\s*€0\.01/
    assert text =~ ~r/FX Residual \(EUR\)\s*€0\.01/

    view |> element("button[phx-click=export_pdf]") |> render_click()
    assert_push_event(view, "download_url", %{url: url})
    export_id = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    path = Export.pdf_file_path_for_export(ctx.tenant.id, export_id)
    on_exit(fn -> File.rm(path) end)
    assert "%PDF-" <> _ = File.read!(path)
  end

  @tag :tmp_dir
  test "legacy selected rows without a recognized currency keep their memo in the report and PDF",
       %{conn: conn, tenant: tenant, bank: bank, tmp_dir: tmp_dir} do
    invalid = transaction!(bank, "Invalid denomination", "37.14", "USD")
    missing = transaction!(bank, "Missing denomination", "42.59", "USD")
    opts = [tenant: tenant.id, actor: conn.assigns.actor]

    statement =
      tenant
      |> reconciliation!(bank)
      |> Banking.add_reconciled_transaction!(invalid.id, opts)
      |> Banking.add_reconciled_transaction!(missing.id, opts)

    Backfill.Repo.with_tenant(tenant.id, fn ->
      invalid |> Ecto.Changeset.change(currency: "BAD") |> Backfill.Repo.update!()
      missing |> Ecto.Changeset.change(currency: nil) |> Backfill.Repo.update!()
    end)

    {:ok, view, _} = live(conn, ~p"/reports/reconciliation/#{statement.id}")

    for memo <- ["Invalid denomination", "Missing denomination"] do
      assert has_element?(view, "tbody tr", ~r/#{memo}.*Amount unavailable/s)
    end

    refute has_element?(view, "tfoot", "Cleared Total")
    view |> element("button[phx-click=export_pdf]") |> render_click()
    assert_push_event(view, "download_url", %{url: url})
    export_id = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    on_exit(fn -> File.rm(Export.pdf_file_path_for_export(tenant.id, export_id)) end)
    assert "%PDF-" <> _ = pdf = conn |> get(url) |> response(200)

    if pdftotext = System.find_executable("pdftotext") do
      path = Path.join(tmp_dir, "statement.pdf")
      File.write!(path, pdf)
      assert {text, 0} = System.cmd(pdftotext, ["-layout", path, "-"])
      assert text =~ ~r/Invalid denomination\s+Amount unavailable/
      assert text =~ ~r/Missing denomination\s+Amount unavailable/
    end
  end

  test "missing feed currency makes both the detail and an already-open export unavailable",
       ctx do
    statement = completed_reconciliation!(ctx.tenant, ctx.bank)
    {:ok, view, _} = live(ctx.conn, ~p"/reports/reconciliation/#{statement.id}")

    # The old table allowed missing currency metadata before Ash required it on creation.
    Backfill.Repo.with_tenant(ctx.tenant.id, fn ->
      statement |> Ecto.Changeset.change(statement_currency: nil) |> Backfill.Repo.update!()
    end)

    render_click(element(view, "button[phx-click=export_pdf]"))

    assert %{"error" => "Valuation is unavailable for this bank statement"} =
             assert_redirect(view, ~p"/reports/reconciliation")

    refute_push_event(view, "download_url", _)

    assert {:error, {:live_redirect, %{flash: %{"error" => message}}}} =
             live(ctx.conn, ~p"/reports/reconciliation/#{statement.id}")

    assert message == "Valuation is unavailable for this bank statement"
  end

  test "finance and banking access are both required to open a feed report and export a previously loaded one",
       %{tenant: tenant, bank: bank} do
    statement = completed_reconciliation!(tenant, bank)
    params = %{"id" => statement.id}
    actor = Actor.for_api_client(tenant, scopes: ["banking:read", "finance:read"])
    socket = %Socket{assigns: %{__changed__: %{}, flash: %{}, tenant: tenant, actor: actor}}
    {:noreply, loaded} = Reconciliation.handle_params(params, "", socket)
    assert loaded.assigns.report.account_name == bank.name

    for scope <- ["finance:read", "banking:read"] do
      actor = Actor.for_api_client(tenant, scopes: [scope])
      restricted = Phoenix.Component.assign(socket, :actor, actor)
      cached = Phoenix.Component.assign(loaded, :actor, actor)

      for result <- [
            Reconciliation.handle_params(params, "", restricted),
            Reconciliation.handle_event("export_pdf", %{}, cached)
          ] do
        assert {:noreply, denied} = result
        assert denied.assigns.report == nil
        assert denied.assigns.flash["error"] == "Reconciliation not found"
        assert {:live, :redirect, %{to: "/reports/reconciliation"}} = denied.redirected
        assert Utils.get_push_events(denied) == []
      end
    end
  end

  defp transaction!(bank, description, amount, currency) do
    Banking.ingest_bank_transaction!(
      %{
        tenant_id: bank.tenant_id,
        bank_account_id: bank.id,
        canonical: %{
          "source_system" => "test",
          "source_id" => Ecto.UUID.generate(),
          "description" => description,
          "amount" => amount,
          "currency" => currency,
          "posted_at" => ~U[2026-01-10 12:00:00Z],
          "status" => "posted"
        }
      },
      tenant: bank.tenant_id
    )
  end
end

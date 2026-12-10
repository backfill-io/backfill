# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankFeedReconciliationLifecycleTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Banking.ReconciliationReport
  alias Backfill.Domains.Banking
  alias BackfillWeb.Api.BankTransactions.Controller

  setup context, do: register_and_log_in_user(context, native_session: true)

  setup %{tenant: tenant, conn: conn} do
    Backfill.Repo.put_tenant(tenant.id)
    %{account: bank_account!(tenant), opts: [tenant: tenant.id, actor: conn.assigns.actor]}
  end

  test "API undo updates the open statement and requires a fresh review before completion", ctx do
    tx = post!(ctx)
    {:ok, view, _} = live(ctx.conn, ~p"/banking/#{ctx.account.id}")
    begin_statement(view)
    view |> element("#transactions-table-row-#{tx.id} input[type=checkbox]") |> render_click()
    assert [%{reconciled_transaction_ids: [_]}] = Banking.list_bank_reconciliations!(ctx.opts)

    conn =
      ctx.conn
      |> put_resp_header("x-request-id", "feed-undo")
      |> assign(:current_tenant, ctx.tenant)

    assert Controller.unreconcile(conn, %{"id" => tx.id}).status == 200

    view |> element("button[phx-click=complete_reconciliation]") |> render_click()
    assert has_element?(view, "#flash-info", "Review the refreshed balance and selections")

    assert [%{status: "in_progress", transaction_count: 0, reconciled_transaction_ids: []}] =
             Banking.list_bank_reconciliations!(ctx.opts)

    view |> element("button[phx-click=complete_reconciliation]") |> render_click()
    assert [%{status: "completed", id: id}] = Banking.list_bank_reconciliations!(ctx.opts)

    assert {:ok, %{cleared_transactions: []}} =
             ReconciliationReport.read(ctx.tenant.id, ctx.opts[:actor], id)
  end

  defp post!(ctx) do
    Banking.ingest_bank_transaction!(
      %{
        tenant_id: ctx.tenant.id,
        bank_account_id: ctx.account.id,
        canonical: %{
          "source_system" => "test",
          "source_id" => Ash.UUID.generate(),
          "posted_at" => ~U[2026-01-05 12:00:00Z],
          "currency" => "USD",
          "amount" => "100",
          "status" => "posted"
        }
      },
      ctx.opts
    )
  end

  defp begin_statement(view) do
    view |> element("[phx-click=start_reconciliation]") |> render_click()

    view
    |> form("#reconcile-form", %{
      "statement_start_date" => "2026-01-01",
      "statement_end_date" => "2026-01-31",
      "statement_ending_balance" => "100"
    })
    |> render_submit()
  end
end

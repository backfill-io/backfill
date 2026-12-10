# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankFeedReconciliationLifecycleTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Banking.{CurrencyReconciliation, ReconciliationReport}
  alias Backfill.Domains.{Banking, Finance}
  alias BackfillWeb.Api.BankTransactions.Controller

  setup context, do: register_and_log_in_user(context, native_session: true)

  setup %{tenant: tenant, conn: conn} = ctx do
    Backfill.Repo.put_tenant(tenant.id)
    account = bank_account!(tenant, %{currency: Map.get(ctx, :account_currency, "USD")})
    %{account: account, opts: [tenant: tenant.id, actor: conn.assigns.actor]}
  end

  @tag account_currency: "EUR"
  test "resuming and completing a foreign-currency draft retain its valuation and selection",
       ctx do
    Finance.create_exchange_rate!(
      %{
        tenant_id: ctx.tenant.id,
        rate_date: ~D[2026-01-31],
        from_currency: "EUR",
        to_currency: "USD",
        rate: Decimal.new("1.10"),
        source: "provider",
        observed_at: ~U[2026-01-31 12:00:00Z]
      },
      ctx.opts
    )

    tx = post!(ctx)
    {:ok, view, _} = live(ctx.conn, ~p"/banking/#{ctx.account.id}")
    begin_statement(view)
    assert [draft] = Banking.list_bank_reconciliations!(ctx.opts)
    assert draft.status == "in_progress"
    assert {draft.statement_currency, draft.functional_currency} == {"EUR", "USD"}
    assert Decimal.equal?(draft.functional_ending_book_balance, 110)

    checkbox = "#transactions-table-row-#{tx.id} input[type=checkbox]"
    view |> element(checkbox) |> render_click()
    assert has_element?(view, checkbox <> "[checked]")
    view |> element("button[phx-click=cancel_reconciliation]") |> render_click()
    refute has_element?(view, "button[phx-click=complete_reconciliation]")
    view |> element("[phx-click=start_reconciliation]") |> render_click()
    assert has_element?(view, "button[phx-click=complete_reconciliation]")
    assert has_element?(view, checkbox <> "[checked]:not([disabled])")
    refute has_element?(view, "#reconcile-form")

    {:ok, resumed, _} = live(ctx.conn, ~p"/banking/#{ctx.account.id}")
    assert has_element?(resumed, checkbox <> "[checked]")
    refute has_element?(resumed, "button[phx-click=discard_reconciliation]")
    assert [_] = Banking.list_bank_reconciliations!(ctx.opts)
    assert {:error, error} = start(ctx, "100")
    assert Exception.message(error) =~ "already has a reconciliation"
    resumed |> element("button[phx-click=complete_reconciliation]") |> render_click()

    assert [%{status: "completed", reconciled_transaction_ids: [id]} = completed] =
             Banking.list_bank_reconciliations!(ctx.opts)

    assert id == tx.id
    assert completed.id == draft.id
    assert Decimal.equal?(completed.ending_book_balance, 100)
    assert Decimal.equal?(completed.functional_ending_book_balance, 110)
    assert Decimal.equal?(completed.functional_statement_ending_balance, 110)
    assert {:error, _} = start(ctx, "100")
  end

  test "an empty resumed draft can be discarded before correcting the statement", ctx do
    {:ok, draft} = start(ctx, "10")
    {:ok, view, _} = live(ctx.conn, ~p"/banking/#{ctx.account.id}")
    view |> element("button[phx-click=discard_reconciliation][data-confirm]") |> render_click()
    assert has_element?(view, "#flash-info", "Reconciliation draft discarded.")
    assert [] = Banking.list_bank_reconciliations!(ctx.opts)
    {:ok, replacement} = start(ctx, "0")
    refute replacement.id == draft.id
  end

  test "two existing overlapping drafts cannot both become completed reports", ctx do
    {:ok, january} = start(ctx, "0")

    {:ok, february} =
      CurrencyReconciliation.start_statement(
        ctx.account.id,
        ctx.tenant,
        ~D[2026-02-01],
        ~D[2026-02-28],
        Decimal.new(0),
        ctx.opts[:actor]
      )

    # Older releases allowed multiple drafts for the same account and dates.
    duplicate =
      Backfill.Repo.with_tenant(ctx.tenant.id, fn ->
        february
        |> Ecto.Changeset.change(
          statement_start_date: january.statement_start_date,
          statement_end_date: january.statement_end_date
        )
        |> Backfill.Repo.update!()
      end)

    assert {:ok, _completed} = Banking.complete_bank_reconciliation(january, ctx.opts)
    assert {:error, error} = Banking.complete_bank_reconciliation(duplicate, ctx.opts)
    assert Exception.message(error) =~ "already has a reconciliation"
    assert :ok = Banking.destroy_bank_reconciliation(duplicate, ctx.opts)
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

  test "direct feed completion checks the live books, differences and selection status", ctx do
    assert {:ok, draft} = start(ctx, "100")
    assert {:error, _} = Banking.complete_bank_reconciliation(draft, ctx.opts)

    forged =
      Banking.update_bank_reconciliation!(
        draft,
        %{difference: 0, functional_difference: 0},
        ctx.opts
      )

    assert {:error, _} = Banking.complete_bank_reconciliation(forged, ctx.opts)

    tx = post!(ctx)

    assert {:ok, {:review, refreshed}} =
             CurrencyReconciliation.complete_statement(forged, ctx.account.id, ctx.opts[:actor])

    selected = Banking.add_reconciled_transaction!(refreshed, tx.id, ctx.opts)
    assert {:error, error} = Banking.complete_bank_reconciliation(selected, ctx.opts)
    assert Exception.message(error) =~ "selected transactions"

    corrected = Banking.remove_reconciled_transaction!(selected, tx.id, ctx.opts)
    assert {:error, _} = Banking.complete_bank_reconciliation(refreshed, ctx.opts)
    assert {:ok, completed} = Banking.complete_bank_reconciliation(corrected, ctx.opts)

    assert {:error, _} =
             Banking.update_bank_reconciliation(
               completed,
               %{statement_ending_balance: 500},
               ctx.opts
             )

    assert {:error, _} = Banking.add_reconciled_transaction(completed, tx.id, ctx.opts)
    assert {:error, _} = Banking.complete_bank_reconciliation(completed, ctx.opts)
    assert {:error, _} = Banking.destroy_bank_reconciliation(completed, ctx.opts)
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
          "currency" => ctx.account.currency,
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

  defp start(ctx, amount) do
    CurrencyReconciliation.start_statement(
      ctx.account.id,
      ctx.tenant,
      ~D[2026-01-01],
      ~D[2026-01-31],
      Decimal.new(amount),
      ctx.opts[:actor]
    )
  end
end

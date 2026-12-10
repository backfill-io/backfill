# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterSetBalanceTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.Explorer
  alias Backfill.Tenants

  setup context, do: register_and_log_in_user(context, native_session: true)

  for {type, sub_type} <- [{"revenue", "income"}, {"equity", "owner_equity"}] do
    test "Set Balance increases and decreases #{type} to the requested amounts", ctx do
      Backfill.Repo.put_tenant(ctx.tenant.id)
      account = gl_account!(ctx.tenant, %{type: unquote(type), sub_type: unquote(sub_type)})

      offset = opening_balance_equity!(ctx.tenant)

      {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{account.id}")
      actor = ctx.conn.assigns.actor

      set_balance(view, ~D[2026-01-01], "12.50")
      assert has_element?(view, "#flash-success", "Balance adjusted successfully")

      assert Decimal.equal?(
               Explorer.balance(ctx.tenant.id, actor, account.id, ~D[2026-01-01]).balance,
               "12.50"
             )

      set_balance(view, ~D[2026-01-02], "-2.75")
      assert has_element?(view, "#flash-success", "Balance adjusted successfully")

      assert Decimal.equal?(
               Explorer.balance(ctx.tenant.id, actor, account.id, ~D[2026-01-02]).balance,
               "-2.75"
             )

      entries = Ledger.list_journal_entries!(tenant: ctx.tenant.id, actor: actor, load: [:lines])
      [increase, decrease] = Enum.sort_by(entries, & &1.entry_date, Date)
      assert_journal(increase, offset.id, account.id, "12.50")
      assert_journal(decrease, account.id, offset.id, "15.25")
    end
  end

  test "a second tab submitting the same preview closes the modal and refreshes its register",
       ctx do
    Backfill.Repo.put_tenant(ctx.tenant.id)
    account = gl_account!(ctx.tenant)
    url = ~p"/ledger/accounts/#{account.id}?start_date=2026-01-01&end_date=2026-01-31"
    {:ok, first, _} = live(ctx.conn, url)
    {:ok, second, _} = live(ctx.conn, url)
    params = %{"as_of_date" => "2026-01-31", "balance" => "100"}
    selector = "form[phx-submit=save_set_balance]"

    for tab <- [first, second] do
      tab |> element("button[phx-click=open_set_balance_modal]") |> render_click()
      tab |> element("input[name=balance]") |> render_change(params)
      assert has_element?(tab, selector <> " .font-mono", "+$100.00")
    end

    first |> form(selector, params) |> render_submit()
    assert has_element?(first, "#flash-success", "Balance adjusted successfully")
    opts = [tenant: ctx.tenant.id, actor: ctx.conn.assigns.actor]
    assert [posted] = Ledger.list_journal_entries!(opts)
    row = ~s(tr[phx-value-entry-id="#{posted.id}"])
    refute has_element?(second, row)

    second |> form(selector, params) |> render_submit()
    assert has_element?(second, "#flash-info", "No adjustment needed - balance already matches")
    refute has_element?(second, selector)
    assert has_element?(second, row, "$100.00")
    assert [^posted] = Ledger.list_journal_entries!(opts)
  end

  test "invalid targets keep the form open without previewing or posting a rounded adjustment",
       ctx do
    Backfill.Repo.put_tenant(ctx.tenant.id)
    account = gl_account!(ctx.tenant)
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{account.id}")
    set_balance(view, ~D[2026-01-31], "12.50")
    opts = [tenant: ctx.tenant.id, actor: ctx.conn.assigns.actor]
    assert [original_entry] = Ledger.list_journal_entries!(opts)
    view |> element("button[phx-click='open_set_balance_modal']") |> render_click()

    for {amount, error} <- [
          {"12.50junk", "Enter a valid target balance"},
          {"1e-", "Enter a valid target balance"},
          {"0.001", "USD amounts can have at most 2 decimal places"},
          {"1e40", "The adjustment cannot be represented exactly"}
        ] do
      params = %{"as_of_date" => "2026-01-31", "balance" => amount}
      view |> element("input[name=balance]") |> render_change(params)
      assert has_element?(view, "form[phx-submit=save_set_balance] .font-mono", "—")
      view |> form("form[phx-submit=save_set_balance]", params) |> render_submit()
      assert has_element?(view, "#flash-error", error)
      assert has_element?(view, "form[phx-submit=save_set_balance]")
    end

    assert [^original_entry] = Ledger.list_journal_entries!(opts)
  end

  test "a closed period rolls back the offset and accepts an authorized password on retry", ctx do
    Backfill.Repo.put_tenant(ctx.tenant.id)
    account = gl_account!(ctx.tenant)
    actor = ctx.conn.assigns.actor
    opts = [tenant: ctx.tenant.id, actor: actor]
    date = ~D[2026-01-31]

    assert {:ok, tenant} =
             Tenants.set_closing_date(
               ctx.tenant,
               %{books_closed_through: date, closing_date_enforcement: :password},
               opts
             )

    assert {:ok, _} = Tenants.set_closing_date_password(tenant, "test-close", opts)
    {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{account.id}")
    view |> element("button[phx-click='open_set_balance_modal']") |> render_click()
    params = %{"as_of_date" => Date.to_iso8601(date), "balance" => "12.50"}
    view |> element("input[name=as_of_date]") |> render_change(params)

    view
    |> form(
      "form[phx-submit=save_set_balance]",
      Map.put(params, "period_unlock_password", "incorrect")
    )
    |> render_submit()

    assert has_element?(view, "#flash-error", "Invalid closing-date password")
    assert [] = Ledger.list_journal_entries!(opts)
    assert [remaining] = Ledger.list_canonical_accounts!(opts)
    assert remaining.id == account.id

    view
    |> form(
      "form[phx-submit=save_set_balance]",
      Map.put(params, "period_unlock_password", "test-close")
    )
    |> render_submit()

    assert has_element?(view, "#flash-success", "Balance adjusted successfully")
    assert [%{entry_date: ^date, status: :posted}] = Ledger.list_journal_entries!(opts)
    assert Decimal.equal?(Explorer.balance(tenant.id, actor, account.id, date).balance, "12.50")
  end

  test "Set Balance explains why an equity account cannot offset itself", %{
    tenant: tenant,
    conn: conn
  } do
    Backfill.Repo.put_tenant(tenant.id)

    offset = opening_balance_equity!(tenant)

    {:ok, view, _} = live(conn, ~p"/ledger/accounts/#{offset.id}")
    set_balance(view, ~D[2026-01-01], "12.50")

    assert has_element?(
             view,
             "#flash-error",
             "An account cannot offset itself. Choose a different Opening Balance Equity account."
           )

    assert has_element?(view, "form[phx-submit='save_set_balance']")
    assert [] == Ledger.list_journal_entries!(tenant: tenant.id, actor: conn.assigns.actor)
  end

  defp opening_balance_equity!(tenant) do
    gl_account!(tenant, %{
      name: "Opening Balance Equity",
      type: "equity",
      sub_type: "opening_balance",
      slot: "opening_balance_equity"
    })
  end

  defp set_balance(view, date, amount) do
    view |> element("button[phx-click='open_set_balance_modal']") |> render_click()

    view
    |> form("form[phx-submit='save_set_balance']", %{
      as_of_date: Date.to_iso8601(date),
      balance: amount
    })
    |> render_submit()
  end

  defp assert_journal(entry, debit_id, credit_id, amount) do
    assert entry.status == :posted
    assert length(entry.lines) == 2
    debit = Enum.find(entry.lines, &(&1.account_id == debit_id))
    credit = Enum.find(entry.lines, &(&1.account_id == credit_id))
    assert Decimal.equal?(debit.debit_amount, amount)
    assert is_nil(debit.credit_amount)
    assert Decimal.equal?(credit.credit_amount, amount)
    assert is_nil(credit.debit_amount)
  end
end

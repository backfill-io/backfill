# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterSetBalanceTest do
  use BackfillWeb.ConnCase

  import BackfillWeb.ReconciliationFixtures
  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.Explorer

  setup [:register_and_log_in_user]

  for {type, sub_type} <- [{"revenue", "income"}, {"equity", "owner_equity"}] do
    test "Set Balance increases and decreases #{type} to the requested amounts", ctx do
      Backfill.Repo.put_tenant(ctx.tenant.id)
      account = gl_account!(ctx.tenant, %{type: unquote(type), sub_type: unquote(sub_type)})

      offset =
        gl_account!(ctx.tenant, %{
          name: "Opening Balance Equity",
          type: "equity",
          sub_type: "opening_balance",
          slot: "opening_balance_equity"
        })

      {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts/#{account.id}")
      actor = ctx.conn.assigns.actor

      set_balance(view, ~D[2026-01-01], "12.50")

      assert Decimal.equal?(
               Explorer.balance(ctx.tenant.id, actor, account.id, ~D[2026-01-01]).balance,
               "12.50"
             )

      set_balance(view, ~D[2026-01-02], "-2.75")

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

  defp set_balance(view, date, amount) do
    view |> element("button[phx-click='open_set_balance_modal']") |> render_click()

    view
    |> form("form[phx-submit='save_set_balance']", %{
      as_of_date: Date.to_iso8601(date),
      balance: amount
    })
    |> render_submit()

    assert has_element?(view, "#flash-success", "Balance adjusted successfully")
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

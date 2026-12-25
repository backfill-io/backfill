# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.LedgerExplorerCurrencyReviewTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.{AccountsFixtures, Repo, TenantsFixtures}
  alias Backfill.Domains.{Ledger, Platform}
  alias Backfill.Ledger.CurrencyConfirmation

  setup %{conn: conn} do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    actor = Backfill.Actor.new(user, tenant, membership)
    accounts = Ledger.list_canonical_accounts!(tenant: tenant.id, authorize?: false)
    cash = Enum.find(accounts, &(&1.slot == "cash"))
    revenue = Enum.find(accounts, &(&1.type == "revenue"))

    {:ok,
     conn: log_in_user(conn, user, tenant, membership, native_session: true),
     tenant: tenant,
     membership: membership,
     actor: actor,
     cash: cash,
     revenue: revenue}
  end

  test "a held report leads to the entry, and confirming it releases the report", ctx do
    entry = legacy_entry!(ctx, "Opening deposit", "125.50")
    report = "/reports/balance-sheet?preset=custom&as_of=2026-01-31"

    {:ok, view, _} = live(ctx.conn, report)
    assert has_element?(view, "#report-currency-notice", "1 journal entry has no currency")
    link = "#currency-entry-#{entry.id}"
    assert has_element?(view, link, "Opening deposit")
    assert has_element?(view, link, "125.50")
    assert has_element?(view, "#review-currency-entries[href*='/ledger/entries/#{entry.id}']")

    path = href(view, link)
    {:ok, view, _} = live(ctx.conn, path)
    assert has_element?(view, "#entry-currency-notice", "This entry has no currency")
    # Its saved amounts are visible, without claiming a currency.
    assert has_element?(view, "#ledger-detail-pane", "125.50")
    refute has_element?(view, "#ledger-detail-pane", "$125.50")

    view |> element("#confirm-currency", "Confirm it’s in USD") |> render_click()
    assert render(view) =~ "Recorded 1 entry in USD."
    refute has_element?(view, "#entry-currency-notice")
    assert has_element?(view, "#ledger-detail-pane", "$125.50")
    {:ok, list, _} = live(ctx.conn, "/ledger?currency_status=unresolved")
    assert has_element?(list, "#currency-review", "Every entry here has a currency")

    {:ok, view, _} = live(ctx.conn, report)
    refute has_element?(view, "#report-currency-notice")

    saved = Ledger.read_one_journal_entry!(entry.id, tenant: ctx.tenant.id)
    assert saved.rate_provenance["attestation_ref"] == "user:#{ctx.actor.user.id}"
  end

  test "the list confirms what it can and explains the rest", ctx do
    entries = for n <- 1..4, do: legacy_entry!(ctx, "Batch #{n}", "10.00")
    foreign = legacy_entry!(ctx, "Paris hotel", "80.00", "EUR")

    {:ok, view, _} = live(ctx.conn, "/reports/balance-sheet?preset=custom&as_of=2026-01-31")

    assert has_element?(view, "#review-currency-entries", "Review all 5 entries")
    path = href(view, "#review-currency-entries")

    {:ok, view, _} = live(ctx.conn, path)
    assert has_element?(view, "#currency-review", "5 entries without a currency")
    assert has_element?(view, "#currency-review", "1 can’t be confirmed here")
    view |> element("#confirm-currency", "Confirm all 4 are in USD") |> render_click()

    assert has_element?(view, "#currency-review", "1 entry without a currency")
    for entry <- entries, do: assert(status(ctx, entry) == :not_required)
    assert status(ctx, foreign) == nil

    {:ok, view, _} = live(ctx.conn, "/ledger/entries/#{foreign.id}")
    assert has_element?(view, "#entry-currency-notice", "are in EUR")
    refute has_element?(view, "#confirm-currency")
  end

  test "every saved digit is visible before anyone confirms a currency", ctx do
    entry = legacy_entry!(ctx, "Old import", "1250.125")
    {:ok, view, _} = live(ctx.conn, "/reports/balance-sheet?preset=custom&as_of=2026-01-31")
    assert has_element?(view, "#currency-entry-#{entry.id}", "1,250.125")
    {:ok, view, _} = live(ctx.conn, "/ledger?currency_status=unresolved")
    assert has_element?(view, "tr[phx-value-id='#{entry.id}']", "1,250.125")
    {:ok, view, _} = live(ctx.conn, "/ledger/entries/#{entry.id}")
    assert has_element?(view, "#ledger-detail-pane", "1,250.125")
  end

  test "the trial balance explains the hold instead of failing", ctx do
    entry = legacy_entry!(ctx, "Opening deposit", "125.50")

    for path <- ["/ledger/trial-balance", "/ledger/trial-balance/#{ctx.cash.id}"] do
      {:ok, view, _} = live(ctx.conn, path)
      assert has_element?(view, "#report-currency-notice", "The trial balance is on hold")
      assert has_element?(view, "#currency-entry-#{entry.id}")
    end
  end

  test "an account register shows only its own held entries, and other dates still work", ctx do
    entry = legacy_entry!(ctx, "Opening deposit", "125.50")
    register = "/ledger/accounts/#{ctx.cash.id}"

    {:ok, view, _} = live(ctx.conn, register)
    assert has_element?(view, "#report-currency-notice", "This register is on hold")

    assert has_element?(
             view,
             "#currency-entry-#{entry.id}[href*='account=#{ctx.cash.id}']",
             "Opening deposit"
           )

    refute render(view) =~ "Account not found"

    {:ok, view, _} = live(ctx.conn, "#{register}?start_date=2025-12-01&end_date=2025-12-31")
    refute has_element?(view, "#report-currency-notice")

    accounts = Ledger.list_canonical_accounts!(tenant: ctx.tenant.id, authorize?: false)
    other = Enum.find(accounts, &(&1.type == "expense"))
    {:ok, view, _} = live(ctx.conn, "/ledger/accounts/#{other.id}")
    refute has_element?(view, "#report-currency-notice")
  end

  test "only a current administrator can confirm", ctx do
    entry = legacy_entry!(ctx, "Opening deposit", "125.50")
    path = "/ledger/entries/#{entry.id}"
    {:ok, view, _} = live(ctx.conn, path)
    review = CurrencyConfirmation.review(ctx.tenant.id, ctx.actor, [entry.id])

    Platform.update_tenant_user!(ctx.membership, %{role: :viewer},
      tenant: ctx.tenant.id,
      authorize?: false
    )

    view |> element("#confirm-currency") |> render_click()
    assert status(ctx, entry) == nil
    assert {:error, :forbidden} = CurrencyConfirmation.confirm(ctx.tenant.id, ctx.actor, review)

    {:ok, view, _} = live(ctx.conn, path)
    assert has_element?(view, "#entry-currency-notice", "A company administrator can confirm")
    refute has_element?(view, "#confirm-currency")
  end

  test "an entry that changed after review is not confirmed", ctx do
    entry = legacy_entry!(ctx, "Opening deposit", "125.50")
    {:ok, view, _} = live(ctx.conn, "/ledger/entries/#{entry.id}")
    sql!(ctx, "UPDATE finance_journal_entries SET currency = 'EUR' WHERE id = $1", entry)

    view |> element("#confirm-currency") |> render_click()
    assert render(view) =~ "These entries changed after you opened them."
    assert status(ctx, entry) == nil
    assert has_element?(view, "#entry-currency-notice", "are in EUR")
  end

  test "entries that already have a currency are never listed or offered", ctx do
    legacy = legacy_entry!(ctx, "Old import", "10.00")
    current = entry!(ctx, "Current entry", "20.00")

    {:ok, view, _} = live(ctx.conn, "/ledger?currency_status=unresolved")
    assert has_element?(view, "tr[phx-value-id='#{legacy.id}']")
    refute has_element?(view, "tr[phx-value-id='#{current.id}']")

    {:ok, view, _} = live(ctx.conn, "/ledger/entries/#{current.id}")
    refute has_element?(view, "#entry-currency-notice")
  end

  defp href(view, selector) do
    [href] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("href")

    href
  end

  defp status(ctx, entry),
    do: Ledger.read_one_journal_entry!(entry.id, tenant: ctx.tenant.id).currency_conversion_status

  defp entry!(ctx, memo, amount) do
    line = &Map.merge(%{tenant_id: ctx.tenant.id}, &1)

    Ledger.create_journal_entry!(
      %{
        tenant_id: ctx.tenant.id,
        entry_date: ~D[2026-01-15],
        status: :posted,
        memo: memo,
        lines: [
          line.(%{line_number: 1, account_id: ctx.cash.id, debit_amount: Decimal.new(amount)}),
          line.(%{line_number: 2, account_id: ctx.revenue.id, credit_amount: Decimal.new(amount)})
        ]
      },
      tenant: ctx.tenant.id
    )
  end

  # Entries saved before currencies were recorded have none of these values.
  defp legacy_entry!(ctx, memo, amount, currency \\ nil) do
    entry = entry!(ctx, memo, amount)

    sql!(
      ctx,
      """
      UPDATE finance_journal_entries
      SET currency = NULL, functional_currency = NULL, primary_transaction_currency = NULL,
          rate_date = NULL, rate_provenance = NULL, currency_schema_version = 0,
          currency_conversion_status = NULL
      WHERE id = $1
      """,
      entry
    )

    sql!(
      ctx,
      """
      UPDATE finance_journal_entry_lines
      SET transaction_currency = NULL, transaction_debit_amount = NULL,
          transaction_credit_amount = NULL, functional_currency = NULL,
          functional_debit_amount = NULL, functional_credit_amount = NULL, exchange_rate = NULL,
          exchange_rate_date = NULL, exchange_rate_source = NULL, exchange_rate_metadata = NULL,
          valuation_basis = NULL
      WHERE journal_entry_id = $1
      """,
      entry
    )

    if currency == "EUR",
      do: sql!(ctx, "UPDATE finance_journal_entries SET currency = 'EUR' WHERE id = $1", entry)

    entry
  end

  defp sql!(ctx, sql, entry) do
    Repo.with_tenant(ctx.tenant.id, fn -> Repo.query!(sql, [Ecto.UUID.dump!(entry.id)]) end)
  end
end

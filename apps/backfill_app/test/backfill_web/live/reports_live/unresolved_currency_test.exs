# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ReportsLive.UnresolvedCurrencyTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.{AccountsFixtures, Repo, TenantsFixtures}
  alias Backfill.Domains.Ledger

  test "report pages explain entries without a resolved currency", %{conn: conn} do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})
    conn = log_in_user(conn, user, tenant, membership)
    accounts = Ledger.list_canonical_accounts!(tenant: tenant.id, authorize?: false)
    cash = Enum.find(accounts, &(&1.slot == "cash"))
    revenue = Enum.find(accounts, &(&1.type == "revenue"))

    entry =
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2026-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_id: cash.id,
              debit_amount: Decimal.new("100")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_id: revenue.id,
              credit_amount: Decimal.new("100")
            }
          ]
        },
        tenant: tenant.id
      )

    %{num_rows: 1} =
      Repo.with_tenant(tenant.id, fn ->
        Repo.query!(
          "UPDATE finance_journal_entries SET currency_conversion_status = 'legacy_unresolved' WHERE id = $1",
          [Ecto.UUID.dump!(entry.id)]
        )
      end)

    blocked = "preset=custom&start=2026-01-01&end=2026-01-31&as_of=2026-01-31"
    clear = "preset=custom&start=2025-01-01&end=2025-01-31&as_of=2025-01-31"

    for report <- ~w(balance-sheet profit-and-loss profit-and-loss-by-class
                     profit-and-loss-by-location cash-flow sales-tax-liability) do
      path = "/reports/#{report}?"
      {:ok, view, _} = live(conn, path <> blocked)
      assert has_element?(view, "#report-currency-notice", "1 journal entry has"), report
      refute render(view) =~ "Select a date"

      {:ok, view, _} = live(conn, path <> clear)
      refute has_element?(view, "#report-currency-notice"), report
    end
  end
end

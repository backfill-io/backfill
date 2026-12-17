# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.SettingsExchangeRatesTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.AccountsFixtures
  alias Backfill.Domains.Finance
  alias Backfill.Domains.Platform
  alias Backfill.Money.CurrencyCapability

  test "single-currency tenants do not see exchange-rate controls", %{conn: conn} do
    {user, tenant, tenant_user, _actor} = AccountsFixtures.admin_fixture()
    conn = log_in_user(conn, user, tenant, tenant_user)

    {:ok, view, _html} = live(conn, ~p"/settings/accounting")

    refute has_element?(view, "#accounting-exchange-rates")
    refute has_element?(view, "a[href='/settings/currency-operations']")
  end

  test "tenant admins create, correct, and deactivate immutable manual rates", %{conn: conn} do
    {user, tenant, tenant_user, _actor} = AccountsFixtures.admin_fixture()
    {:ok, tenant} = CurrencyCapability.transition(tenant.id, :foreign_documents)
    conn = log_in_user(conn, user, tenant, tenant_user)

    {:ok, view, _html} = live(conn, ~p"/settings/accounting")

    view
    |> form("#exchange-rate-form", %{
      rate: %{
        rate_date: "2026-07-14",
        from_currency: "EUR",
        to_currency: "USD",
        rate: "1.10",
        rate_type: "spot",
        supersedes_rate_id: ""
      }
    })
    |> render_submit()

    assert has_element?(view, "#exchange-rates td", "1.10")

    [first] =
      Finance.list_exchange_rates!(
        tenant: tenant.id,
        authorize?: false,
        query: [filter: [active: true]]
      )

    view
    |> form("#exchange-rate-form", %{
      rate: %{
        rate_date: "2026-07-14",
        from_currency: "EUR",
        to_currency: "USD",
        rate: "1.11",
        rate_type: "spot",
        supersedes_rate_id: first.id
      }
    })
    |> render_submit()

    assert has_element?(view, "#exchange-rates td", "1.11")
    refute has_element?(view, "#exchange-rates td", "1.10")

    [corrected] =
      Finance.list_exchange_rates!(
        tenant: tenant.id,
        authorize?: false,
        query: [filter: [active: true]]
      )

    view
    |> element("button[phx-click='deactivate_rate'][phx-value-id='#{corrected.id}']")
    |> render_click()

    refute has_element?(view, "#exchange-rates button")
  end

  test "rate defaults use the tenant currency and validation errors are visible", %{conn: conn} do
    {user, tenant, tenant_user, actor} = AccountsFixtures.admin_fixture()

    {:ok, tenant} =
      Platform.update_tenant_functional_currency(
        tenant,
        %{functional_currency: "GBP"},
        tenant: tenant.id,
        actor: actor
      )

    {:ok, tenant} = CurrencyCapability.transition(tenant.id, :foreign_documents)
    conn = log_in_user(conn, user, tenant, tenant_user)

    {:ok, view, _html} = live(conn, ~p"/settings/accounting")

    assert has_element?(
             view,
             "#exchange-rate-form select[name='rate[to_currency]'] option[value='GBP'][selected]"
           )

    view
    |> form("#exchange-rate-form", %{
      rate: %{from_currency: "GBP", to_currency: "GBP", rate: "1"}
    })
    |> render_submit()

    assert has_element?(
             view,
             "[role='alert']",
             "transaction and functional currencies must differ"
           )

    assert Finance.list_exchange_rates!(tenant: tenant.id, authorize?: false) == []
  end

  test "tenant members are redirected", %{conn: conn} do
    {user, tenant, tenant_user} =
      AccountsFixtures.user_with_tenant_fixture(%{role: :member})

    conn = log_in_user(conn, user, tenant, tenant_user)

    assert {:error, {:live_redirect, %{to: "/"}}} =
             live(conn, ~p"/settings/accounting")
  end
end

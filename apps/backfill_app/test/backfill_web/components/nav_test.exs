# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.NavTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias BackfillWeb.Components.Nav

  describe "nav/1" do
    test "renders a tenant-scoped scroll persistence key" do
      html =
        render_component(&Nav.nav/1,
          current_page: :dashboard,
          current_user: %{id: "user-123", email: "owner@example.com"},
          company: %{id: "tenant-456", name: "Acme"},
          user_tenants: [],
          bank_accounts: [],
          unlinked_gl_accounts: []
        )

      assert html =~ ~s(href="/invoices")
      assert html =~ ~s(href="/credit-memos")
      assert html =~ ~s(href="/connectors")
      refute html =~ ~s(href="/extensions")
      assert html =~ ~s(phx-hook="NavScroll")
      assert html =~ ~s(data-nav-scroll-key="user:user-123:company:tenant-456")
    end

    test "links the version below the scrolling menu for a regular user" do
      version = to_string(Application.spec(:backfill_app, :vsn))
      url = "https://github.com/backfill-io/backfill/releases/tag/v#{version}"

      link =
        render_component(&Nav.nav/1, current_user: %{id: "user-123", email: "member@example.com"})
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#main-nav > #nav-scroll + div a[href='#{url}']")

      assert link |> LazyHTML.text() |> String.trim() == "Backfill v#{version}"
      assert LazyHTML.attribute(link, "target") == ["_blank"]
    end

    test "falls back to anonymous and no-company when ids are unavailable" do
      html =
        render_component(&Nav.nav/1,
          current_page: nil,
          current_user: nil,
          company: nil,
          user_tenants: [],
          bank_accounts: [],
          unlinked_gl_accounts: []
        )

      assert html =~ ~s(data-nav-scroll-key="user:anonymous:company:no-company")
    end

    test "renders linked and manual accounts under Banking accounts" do
      bank_account_id = Ash.UUID.generate()
      gl_account_id = Ash.UUID.generate()

      html =
        render_component(&Nav.nav/1,
          current_page: :banking,
          current_user: %{id: "user-123", email: "owner@example.com"},
          company: %{id: "tenant-456", name: "Acme"},
          user_tenants: [],
          bank_accounts: [
            %{
              id: bank_account_id,
              name: "Example Bank Checking",
              institution_name: "Example Bank",
              mask: "1234",
              account_type: "checking"
            }
          ],
          unlinked_gl_accounts: [
            %{
              id: gl_account_id,
              name: "Cash",
              slot: "bank",
              sub_type: nil
            }
          ]
        )

      assert html =~ "Example Bank Checking ...1234"
      assert html =~ "Cash"
      assert html =~ ~s(href="/banking/#{bank_account_id}")
      assert html =~ ~s(href="/ledger/accounts/#{gl_account_id}?from=banking")
    end

    test "renders mobile and collapsed navigation without structural transitions" do
      html =
        render_component(&Nav.nav/1,
          current_page: :banking,
          current_user: %{id: "user-123", email: "owner@example.com"},
          company: %{id: "tenant-456", name: "Acme"},
          user_tenants: [],
          bank_accounts: [],
          unlinked_gl_accounts: []
        )

      assert html =~ ~s(id="main-nav")
      refute html =~ "x-transition"
      refute html =~ "transition-transform"
      refute html =~ "duration-200"
      refute html =~ "ease-in-out"
    end
  end
end

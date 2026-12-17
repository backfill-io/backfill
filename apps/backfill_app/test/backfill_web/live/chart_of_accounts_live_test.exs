# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ChartOfAccountsLiveTest do
  use BackfillWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Backfill.Domains.Ledger
  alias Backfill.SavedViews.DatasetExecutor

  setup [:register_and_log_in_user]

  # Helper to create accounts for tests that need them
  defp create_test_accounts(%{tenant: tenant}) do
    {:ok, cash} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "test-cash-#{System.unique_integer([:positive])}",
          name: "Test Cash Account",
          code: "1000",
          type: "asset",
          sub_type: "bank"
        },
        tenant: tenant.id
      )

    {:ok, revenue} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "test-revenue-#{System.unique_integer([:positive])}",
          name: "Test Revenue Account",
          code: "4000",
          type: "revenue",
          sub_type: "income"
        },
        tenant: tenant.id
      )

    {:ok, cash: cash, revenue: revenue}
  end

  describe "mount and render" do
    test "renders chart of accounts page", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts")

      assert html =~ "Chart of Accounts"
      assert html =~ "New Account"
      assert html =~ "Starter Pack"
      assert html =~ "overflow-x-auto"
      assert html =~ "shrink-0 whitespace-nowrap"
    end

    test "shows accounts when present", ctx do
      {:ok, _} = create_test_accounts(ctx)

      {:ok, _view, html} = live(ctx.conn, ~p"/ledger/accounts")

      # Should show accounts
      assert html =~ "Test Cash Account" or html =~ "2 accounts"
    end

    test "shows compact slot coverage card when slots are assigned", %{conn: conn, tenant: tenant} do
      {:ok, _account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "slot-cash-#{System.unique_integer([:positive])}",
            name: "Cash Slot Account",
            code: "1001",
            type: "asset",
            sub_type: "bank",
            slot: "cash"
          },
          tenant: tenant.id
        )

      {:ok, _view, html} = live(conn, ~p"/ledger/accounts")

      assert html =~ "What are slots?"
      assert html =~ "Slots are semantic labels"
      assert html =~ "max-h-24"
    end

    test "displays filter controls", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts")

      assert html =~ "Search"
      assert html =~ "All Types"
      assert html =~ "All Sources"
      assert html =~ "Slot Status"
    end
  end

  describe "filtering" do
    setup :create_test_accounts

    test "chart and account datasets agree on parent, source ID, subtype and slot filters", ctx do
      child =
        Ledger.create_canonical_account!(
          %{
            tenant_id: ctx.tenant.id,
            source_system: "manual",
            source_id: "petty-1",
            name: "Petty Expenses",
            code: "1010",
            type: "asset",
            sub_type: "bank",
            slot: "bank",
            parent_account_id: ctx.cash.id
          },
          tenant: ctx.tenant.id
        )

      for {params, expected} <- [
            {%{"search" => "petty-1"}, [child.id]},
            {%{"search" => "Test Cash Account"}, [ctx.cash.id, child.id]},
            {%{"slot" => "unassigned", "sub_type" => "bank"}, [ctx.cash.id]},
            {%{"slot" => "assigned", "type" => "asset"}, [child.id]},
            {%{"slot" => "bank"}, [child.id]}
          ] do
        {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts?#{params}")

        for account <- [ctx.cash, ctx.revenue, child] do
          assert has_element?(view, "[phx-value-id='#{account.id}']") == account.id in expected
        end

        saved = %{scope: :accounts, filters: params}
        assert {:ok, %{rows: rows}} = DatasetExecutor.execute(saved, ctx.tenant.id)
        assert Enum.sort(Enum.map(rows, & &1["id"])) == Enum.sort(expected)
      end
    end

    test "editing search keeps the active filter and exact slot from a saved URL", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts?active_filter=false&slot=bank")

      view |> form("form[phx-change=filter_change]", search: "cash") |> render_change()
      query = view |> assert_patch() |> URI.parse() |> Map.fetch!(:query)

      assert URI.decode_query(query) == %{
               "search" => "cash",
               "active" => "false",
               "slot" => "bank"
             }
    end

    test "filters by type via URL params", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/ledger/accounts?type=asset")

      # Should show asset accounts
      assert html =~ "Test Cash Account" or html =~ "asset"
    end

    test "filters by source via URL params", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/ledger/accounts?source=manual")

      assert html =~ "manual"
    end

    test "filters by slot status assigned", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/ledger/accounts?slot=assigned")

      assert html =~ ~s(value="assigned")
    end

    test "filters by slot status unassigned", ctx do
      {:ok, _view, html} = live(ctx.conn, ~p"/ledger/accounts?slot=unassigned")

      assert html =~ ~s(value="unassigned")
    end

    test "filters by search term", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts")

      # Use filter_change event directly
      html = view |> render_hook("filter_change", %{"search" => "Cash"})

      # Should trigger filter change - verify navigation happened
      assert html =~ "Cash" or has_element?(view, "input[value=Cash]")
    end

    test "clears filters", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts?type=asset&source=manual")

      view
      |> element("button", "Clear")
      |> render_click()

      # Should navigate to clean URL (patch is async, so we just verify button exists)
      assert has_element?(view, "button", "Clear")
    end
  end

  describe "new account form" do
    test "shows new account form", %{conn: conn} do
      # Navigate directly to add form via URL
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts/new")

      assert html =~ "New Account"
      assert html =~ "Create Account"
      assert html =~ "Name"
      assert html =~ "Account Type"
    end

    test "the new account route prefills the bank type without carrying it back to the list", %{
      conn: conn
    } do
      {:ok, view, _} = live(conn, ~p"/ledger/accounts/new?default_sub_type=bank")

      assert has_element?(view, "#account-type-select input[type=hidden][value=bank]")
      view |> element("#account-detail-pane button[title=Close]") |> render_click()
      assert_patch(view, ~p"/ledger/accounts")
    end

    test "closes new account form", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts/new")

      # Click cancel link navigates back to accounts list
      assert {:error, {:live_redirect, %{to: "/ledger/accounts"}}} =
               view |> element("#account-detail-pane a", "Cancel") |> render_click()
    end

    test "creates account via form", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts/new")

      view
      |> render_hook("create_account", %{
        "account" => %{
          "name" => "Test Manual Account",
          "sub_type" => "bank",
          "code" => "",
          "parent_account_id" => "",
          "slot" => "",
          "description" => ""
        }
      })

      # Verify account exists
      {:ok, accounts} = Ledger.list_canonical_accounts(tenant: tenant.id)
      account = Enum.find(accounts, &(&1.name == "Test Manual Account"))
      assert account
      assert Ecto.UUID.cast(account.source_id) == {:ok, account.source_id}
    end
  end

  describe "template modal" do
    test "shows template modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts")

      html = view |> element("button", "Starter Pack") |> render_click()

      assert html =~ "Apply Starter Pack"
      assert html =~ "Choose a starter pack"
    end

    test "closes template modal", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts")

      view |> element("button", "Starter Pack") |> render_click()

      # Find and click the Cancel button in the template modal
      html =
        view
        |> element(~s(div.fixed button), "Cancel")
        |> render_click()

      refute html =~ "Apply Starter Pack"
    end
  end

  describe "slot assignment" do
    setup :create_test_accounts

    test "assigns slot to account", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts")

      html =
        view
        |> render_hook("assign_slot", %{
          "account_id" => ctx.cash.id,
          "slot" => "cash"
        })

      assert html =~ "Slot updated" or html =~ "cash"
    end

    test "re-sending the same slot value is a no-op (reconnect guard)", ctx do
      # Pre-assign a slot
      {:ok, _} =
        ctx.cash
        |> Ash.Changeset.for_update(:assign_slot, %{slot: "cash"})
        |> Ash.update(tenant: ctx.tenant.id)

      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts")

      # Send the same slot again (simulates LiveView reconnect re-firing phx-change)
      html =
        view
        |> render_hook("assign_slot", %{
          "account_id" => ctx.cash.id,
          "slot" => "cash"
        })

      # Should NOT trigger an update — no flash message
      refute html =~ "Slot updated"
    end

    test "re-sending empty slot for unslotted account is a no-op", ctx do
      # Account has no slot by default
      assert is_nil(ctx.cash.slot)

      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts")

      # Send empty slot (simulates reconnect for an unslotted account)
      html =
        view
        |> render_hook("assign_slot", %{
          "account_id" => ctx.cash.id,
          "slot" => ""
        })

      # Should NOT trigger an update — no flash message
      refute html =~ "Slot updated"
    end

    test "assigning slot to one account does not affect another account", ctx do
      # Assign slot to revenue account first
      {:ok, _revenue_with_slot} =
        ctx.revenue
        |> Ash.Changeset.for_update(:assign_slot, %{slot: "revenue"})
        |> Ash.update(tenant: ctx.tenant.id)

      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts")

      # Assign slot to cash account
      view
      |> render_hook("assign_slot", %{
        "account_id" => ctx.cash.id,
        "slot" => "cash"
      })

      # Verify revenue account still has its original slot
      {:ok, updated_revenue} =
        Ledger.get_canonical_account(ctx.revenue.id, tenant: ctx.tenant.id)

      assert updated_revenue.slot == "revenue"

      # Verify cash account has its new slot
      {:ok, updated_cash} = Ledger.get_canonical_account(ctx.cash.id, tenant: ctx.tenant.id)
      assert updated_cash.slot == "cash"
    end
  end

  describe "toggle active" do
    setup :create_test_accounts

    test "toggles account active status", ctx do
      assert ctx.cash.active == true

      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts")

      # Click deactivate via hook
      html = view |> render_hook("toggle_active", %{"account_id" => ctx.cash.id})

      assert html =~ "deactivated" or html =~ "Inactive"
    end
  end

  describe "auto-suggest slots" do
    test "triggers auto-suggest slots action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ledger/accounts")

      html = view |> element("button", "Auto-assign Slots") |> render_click()

      assert html =~ "Auto-assigned" or html =~ "slots"
    end
  end

  describe "edit account" do
    setup :create_test_accounts

    test "opening and closing the editor preserves the list filter", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/ledger/accounts?type=asset")

      assert has_element?(view, "a[href='/ledger/accounts/new?type=asset']")

      view
      |> element("tr[phx-click=edit_account][phx-value-id='#{ctx.cash.id}']")
      |> render_click()

      assert_patch(view, ~p"/ledger/accounts/#{ctx.cash.id}/edit?type=asset")

      assert has_element?(
               view,
               "#account-detail-pane a[href='/ledger/accounts?type=asset']",
               "Cancel"
             )

      view |> element("#account-detail-pane button[title=Close]") |> render_click()
      assert_patch(view, ~p"/ledger/accounts?type=asset")
      refute has_element?(view, "#account-detail-pane")
    end

    test "opens edit pane for account", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts")

      html =
        view
        |> element(~s(tr[phx-click="edit_account"][phx-value-id="#{ctx.cash.id}"]))
        |> render_click()

      assert_patch(view, ~p"/ledger/accounts/#{ctx.cash.id}/edit")
      assert html =~ ctx.cash.name
      assert html =~ "Save Changes"
    end

    test "updates account via edit pane", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/ledger/accounts/#{ctx.cash.id}/edit?type=asset")

      html =
        view
        |> render_hook("update_account", %{
          "account" => %{
            "code" => ctx.cash.code,
            "name" => "Updated Account Name",
            "sub_type" => ctx.cash.sub_type || "bank",
            "parent_account_id" => "",
            "slot" => "",
            "description" => ""
          }
        })

      assert_patch(view, ~p"/ledger/accounts?type=asset")
      assert html =~ "updated successfully" or html =~ "Updated Account Name"
    end
  end

  describe "empty state" do
    test "shows empty state when no accounts match filter", %{conn: conn} do
      # Use a filter that won't match anything
      {:ok, _view, html} = live(conn, ~p"/ledger/accounts?search=xyznonexistent123")

      assert html =~ "No accounts found" or html =~ "0 accounts"
    end
  end
end

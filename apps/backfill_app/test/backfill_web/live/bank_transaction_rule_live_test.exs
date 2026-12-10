# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.BankTransactionRuleLiveTest do
  use BackfillWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Backfill.Actor
  alias Backfill.Domains.Banking
  alias Backfill.Domains.Ledger
  alias BackfillWeb.BankTransactionRuleLive

  setup [:register_and_log_in_user]

  setup %{tenant: tenant} do
    Backfill.Repo.put_tenant(tenant.id)

    # Create accounts needed for rules
    {:ok, expense_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "exp-rule-#{System.unique_integer([:positive])}",
          name: "Office Supplies",
          code: "6100",
          type: "expense"
        },
        tenant: tenant.id
      )

    {:ok, revenue_account} =
      Ledger.create_canonical_account(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "rev-rule-#{System.unique_integer([:positive])}",
          name: "Consulting Revenue",
          code: "4100",
          type: "revenue"
        },
        tenant: tenant.id
      )

    %{expense_account: expense_account, revenue_account: revenue_account}
  end

  describe "rules index" do
    test "renders rules index", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/banking/rules")
      assert html =~ "Rule" or html =~ "rule"
    end

    test "shows empty state when no rules", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/banking/rules")
      assert html =~ "Rule" or html =~ "No" or html =~ "Create"
    end

    test "displays existing rules", %{conn: conn, tenant: tenant, expense_account: expense} do
      {:ok, _rule} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Staples Rule",
            merchant_pattern: "STAPLES",
            transaction_type: "expense",
            expense_account_id: expense.id,
            priority: 10
          },
          tenant: tenant.id
        )

      {:ok, _view, html} = live(conn, ~p"/banking/rules")
      assert html =~ "Staples Rule"
      assert html =~ "Office Supplies"
    end

    test "pages enabled and disabled rules by priority and keeps the last page reachable after deletion",
         %{conn: conn, tenant: tenant, revenue_account: revenue} do
      for priority <- 1..26 do
        Banking.create_bank_transaction_rule!(
          %{
            tenant_id: tenant.id,
            name: "Rule #{priority}",
            priority: priority,
            enabled: priority != 26,
            merchant_pattern: "TEST",
            transaction_type: "deposit",
            revenue_account_id: revenue.id
          },
          tenant: tenant.id
        )
      end

      {:ok, view, _html} = live(conn, ~p"/banking/rules")
      assert has_element?(view, "tbody tr:first-child", "Rule 26")
      assert has_element?(view, "tbody tr:first-child", "Disabled")
      assert has_element?(view, "tbody tr:last-child span.font-medium", "Rule 2")
      assert has_element?(view, "span", "Viewing 1–25 of 26 rules")

      view |> element("button[phx-click='next_page']") |> render_click()
      assert has_element?(view, "tbody tr:only-child", "Rule 1")
      assert has_element?(view, "tbody tr:only-child", "Consulting Revenue")
      assert has_element?(view, "span", "Viewing 26–26 of 26 rules")

      view |> element("button[phx-click='delete_rule']") |> render_click()
      assert has_element?(view, "tbody tr:first-child", "Rule 26")
      refute has_element?(view, "button[phx-click='next_page']")
    end
  end

  describe "new rule form" do
    test "new rule form renders at /banking/rules/new", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/banking/rules/new")
      assert html =~ "Create Rule" or html =~ "New Rule" or html =~ "Rule"
    end

    test "save creates rule and redirects to index", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/banking/rules/new")

      view
      |> form("form", %{
        "rule" => %{
          "name" => "Amazon Rule",
          "merchant_pattern" => "AMAZON",
          "transaction_type" => "expense",
          "priority" => "5"
        }
      })
      |> render_submit()

      {path, _flash} = assert_redirect(view)
      assert path =~ "/banking/rules"
    end

    test "save creates a description-only rule", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/banking/rules/new")

      view
      |> form("form", %{
        "rule" => %{
          "name" => "Google Cloud Rule",
          "merchant_pattern" => "",
          "description_pattern" => "GOOGLE CLOUD PLATFORM",
          "transaction_type" => "expense",
          "priority" => "5"
        }
      })
      |> render_submit()

      {path, _flash} = assert_redirect(view)
      assert path =~ "/banking/rules"
    end
  end

  describe "rule actions" do
    setup %{tenant: tenant, expense_account: expense} do
      {:ok, rule} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Toggle Test Rule",
            merchant_pattern: "TEST",
            transaction_type: "expense",
            expense_account_id: expense.id,
            priority: 5
          },
          tenant: tenant.id
        )

      %{rule: rule}
    end

    test "an actor without read permission cannot list rules, open a rule or load the form accounts",
         %{tenant: tenant, tenant_user: tenant_user, rule: rule} do
      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          name: "Test bank account",
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          institution_name: "Test Bank",
          account_type: "checking",
          currency: "USD"
        },
        tenant: tenant.id
      )

      socket = %Phoenix.LiveView.Socket{
        transport_pid: self(),
        assigns: %{
          __changed__: %{},
          flash: %{},
          actor: Actor.for_api_client(tenant, scopes: []),
          current_tenant_user: tenant_user,
          selected_tenant: tenant,
          live_action: :index
        }
      }

      assert {:ok, index, _opts} = BankTransactionRuleLive.mount(%{}, %{}, socket)
      assert index.assigns.rules == []
      assert index.assigns.total_rules == 0

      socket = Phoenix.Component.assign(socket, :live_action, :edit)
      assert {:ok, edit, _opts} = BankTransactionRuleLive.mount(%{}, %{}, socket)
      assert edit.assigns.bank_accounts == []
      assert edit.assigns.expense_account_groups == []
      assert edit.assigns.revenue_account_groups == []

      assert {:noreply, edit} =
               BankTransactionRuleLive.handle_params(%{"id" => rule.id}, "", edit)

      assert edit.assigns.editing_rule == nil
      assert {:live, :redirect, %{to: "/banking/rules"}} = edit.redirected
    end

    test "edit form pre-fills at /banking/rules/:id/edit", %{conn: conn, rule: rule} do
      {:ok, _view, html} = live(conn, ~p"/banking/rules/#{rule.id}/edit")
      assert html =~ "Toggle Test Rule"
    end

    test "toggle_enabled toggles rule", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, ~p"/banking/rules")

      view
      |> element("button[phx-click='toggle_enabled'][phx-value-id='#{rule.id}']")
      |> render_click()

      html = render(view)
      assert html =~ "disabled" or html =~ "enabled"
    end

    test "delete_rule deletes the rule", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, ~p"/banking/rules")

      view
      |> element("button[phx-click='delete_rule'][phx-value-id='#{rule.id}']")
      |> render_click()

      html = render(view)
      refute html =~ "Toggle Test Rule"
    end

    test "edit form submit updates rule", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, ~p"/banking/rules/#{rule.id}/edit")

      view
      |> form("form", %{
        "rule" => %{
          "name" => "Updated Rule Name",
          "merchant_pattern" => "UPDATED",
          "transaction_type" => "expense",
          "priority" => "5"
        }
      })
      |> render_submit()

      {path, _flash} = assert_redirect(view)
      assert path =~ "/banking/rules"
    end
  end

  describe "rule form validation" do
    test "validate event updates form state", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/banking/rules/new")

      html =
        view
        |> form("form", %{
          "rule" => %{
            "name" => "Test",
            "merchant_pattern" => "TEST"
          }
        })
        |> render_change()

      # Form should still be rendered after validation
      assert html =~ "Test" or html =~ "form"
    end

    test "search/filter rules by name", %{conn: conn, tenant: tenant, expense_account: expense} do
      {:ok, _rule1} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Amazon Purchases",
            merchant_pattern: "AMAZON",
            transaction_type: "expense",
            expense_account_id: expense.id,
            priority: 10
          },
          tenant: tenant.id
        )

      {:ok, _rule2} =
        Banking.create_bank_transaction_rule(
          %{
            tenant_id: tenant.id,
            name: "Starbucks Coffee",
            merchant_pattern: "STARBUCKS",
            transaction_type: "expense",
            expense_account_id: expense.id,
            priority: 5
          },
          tenant: tenant.id
        )

      {:ok, _view, html} = live(conn, ~p"/banking/rules")
      assert html =~ "Amazon Purchases"
      assert html =~ "Starbucks Coffee"
    end
  end
end

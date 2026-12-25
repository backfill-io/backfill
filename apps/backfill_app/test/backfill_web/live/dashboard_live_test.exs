# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.DashboardLiveTest do
  use BackfillWeb.ConnCase

  @moduletag sandbox_isolation: "REPEATABLE READ"

  import Phoenix.LiveViewTest

  alias Backfill.Dashboard.SetupChecklist
  alias Backfill.Domains.{Banking, Inbox, Ledger}
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Provenance.BankTransactionMutationAttempt
  alias Backfill.Repo
  alias Backfill.Resources.Finance.Account
  alias Backfill.Resources.Finance.BankAccount
  alias Backfill.Resources.Finance.BankTransaction

  # Browser memberships use fixed roles. Mount the same dashboard with a scoped
  # actor to exercise combinations that those roles grant together.
  defmodule ScopedDashboard do
    use Phoenix.LiveView
    alias BackfillWeb.DashboardLive

    @impl true
    def mount(_params, %{"actor" => actor}, socket) do
      socket = assign(socket, actor: actor, selected_tenant: actor.tenant, current_user: nil)
      DashboardLive.mount(%{}, %{}, socket)
    end

    @impl true
    defdelegate render(assigns), to: DashboardLive

    @impl true
    defdelegate handle_event(event, params, socket), to: DashboardLive
  end

  setup [:register_and_log_in_user]

  describe "mount" do
    test "recent payments and bills share the activity loader's tenant transaction", context do
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:backfill, :repo, :query],
        &__MODULE__.track_recent_query/4,
        {self(), context.tenant.id}
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      {:ok, view, _html} = live(context.conn, ~p"/dashboard")
      render_async(view, 5_000)

      assert_receive {:recent_query, "finance_payments", loader, true}
      assert_receive {:recent_query, "finance_vendor_bills", ^loader, true}
    end

    test "renders the shell and resolves async cards", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/dashboard")

      assert html =~ "Welcome"

      html = render_async(view, 1_000)

      # KPI strip
      assert html =~ "Cash"
      assert html =~ "Net income"
      assert html =~ "Receivables"
      assert html =~ "Payables"
      assert html =~ "Needs review"

      # Cards
      assert html =~ "To Approve"
      assert html =~ "Top Vendors"
      assert html =~ "Recent Activity"
      assert html =~ "Bank Accounts"
      assert html =~ "Inbox"
      assert html =~ "Cash Flow"
    end

    test "shows quick action buttons", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard")

      assert html =~ "Scan Document"
      assert html =~ "New Invoice"
      assert html =~ "New Expense"
      assert html =~ "Review Inbox"
    end

    test "shows empty states when the tenant has no data", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      html = render_async(view, 1_000)

      assert html =~ "All transactions reviewed"
      assert html =~ "No vendor spend in this period."
      assert html =~ "No invoices yet."
      assert html =~ "No bank accounts yet."
    end

    test "keeps nonfinancial widgets available when historical currency is unresolved", %{
      conn: conn,
      tenant: tenant
    } do
      Backfill.TenantsFixtures.create_default_chart(tenant.id)
      accounts = Ledger.list_canonical_accounts!(tenant: tenant.id)
      cash = Enum.find(accounts, &(&1.slot == "cash"))
      equity = Enum.find(accounts, &(&1.slot == "owner_equity"))

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          currency: "EUR",
          currency_schema_version: 0,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_id: cash.id,
              debit_amount: Decimal.new("100.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_id: equity.id,
              credit_amount: Decimal.new("100.00")
            }
          ]
        },
        tenant: tenant.id
      )

      bank = Enum.find(accounts, &(&1.slot == "bank"))

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_id: bank.id,
              debit_amount: Decimal.new("52.25")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_id: equity.id,
              credit_amount: Decimal.new("52.25")
            }
          ]
        },
        tenant: tenant.id
      )

      Banking.create_bank_account!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "feed",
          institution_name: "Test Bank",
          name: "Feed Checking",
          gl_account_id: cash.id,
          currency: "EUR",
          current_balance: Decimal.new("35.50"),
          account_type: "checking"
        },
        tenant: tenant.id
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard")
      html = render_async(view, 1_000)

      assert has_element?(view, "#dashboard-bank-accounts li", ~r/Feed Checking.*€35\.50/s)

      assert has_element?(
               view,
               "#dashboard-bank-accounts li",
               ~r/Feed Checking.*Currency unresolved/s
             )

      assert has_element?(
               view,
               "#dashboard-bank-accounts li",
               ~r/#{Regex.escape(bank.name)}.*\$52\.25/s
             )

      assert has_element?(view, "#currency-unavailable-banner")
      assert html =~ "1 journal entry needs a currency"

      assert has_element?(
               view,
               "#currency-unavailable-banner a[href*='currency_status=unresolved']",
               "Review entries"
             )

      assert html =~ "Receivables"
      assert html =~ "Payables"
      assert html =~ "Needs review"
      assert html =~ "To Approve"
      assert html =~ "Recent Activity"
      refute html =~ "Couldn't load"
      refute has_element?(view, "#cash-trend-chart")

      {:ok, banking, _html} = live(conn, ~p"/banking")
      assert has_element?(banking, "tr", ~r/Feed Checking.*€35\.50.*Currency unresolved/s)
      assert has_element?(banking, "tr", ~r/#{Regex.escape(bank.name)}.*\$52\.25/s)
    end
  end

  describe "navigation links" do
    test "links to the pages behind each widget", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      html = render_async(view, 1_000)

      for href <- ~w(/invoices /vendor-bills /banking /inbox /reports) do
        assert html =~ ~s(href="#{href}")
      end
    end

    test "needs review tile links to the inbox", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      assert view
             |> element(~s(a[href="/inbox"]), "Needs review")
             |> has_element?()
    end
  end

  describe "audit log" do
    test "admins see the audit log tab with recent entries", %{conn: conn, tenant: tenant} do
      # Audit.log/2 enqueues through Oban; create the entry directly so it is
      # visible to the dashboard read within the test transaction.
      Ash.create!(
        Backfill.Resources.AuditLog,
        %{
          tenant_id: tenant.id,
          actor_type: "user",
          action: "test.widget_updated",
          resource_type: "tenant",
          resource_id: tenant.id,
          summary: "Updated the test widget"
        },
        tenant: tenant.id,
        authorize?: false
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      # The tab button carries phx-value-tab="audit" — the nav sidebar also
      # contains an "Audit Log" link, so element checks need a specific marker.
      assert has_element?(view, ~s(button[phx-value-tab="audit"]))

      view |> element(~s(button[phx-value-tab="audit"])) |> render_click()
      html = render(view)

      assert html =~ "Updated the test widget"
      assert html =~ "View full audit log"
    end

    test "non-admin members do not see the audit log tab", %{tenant: _tenant} do
      {user, tenant, tenant_user} =
        Backfill.AccountsFixtures.user_with_tenant_fixture(%{role: :member})

      conn = log_in_user(Phoenix.ConnTest.build_conn(), user, tenant, tenant_user)

      # A direct link to the audit tab must fall back to the default tab.
      {:ok, view, _html} = live(conn, ~p"/dashboard?activity_tab=audit")
      html = render_async(view, 1_000)

      refute has_element?(view, ~s(button[phx-value-tab="audit"]))
      refute html =~ "No activity recorded yet."
      assert html =~ "No invoices yet."
    end

    test "audit log tab can be hidden by config", %{conn: conn, tenant: tenant} do
      {:ok, _tenant} =
        Backfill.Tenants.update_tenant(
          tenant,
          %{dashboard_config: %{"audit_log" => false}},
          authorize?: false
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      refute has_element?(view, ~s(button[phx-value-tab="audit"]))
    end
  end

  describe "cash period switching" do
    test "patches the URL with the selected period", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      view |> element("button", "6m") |> render_click()
      assert assert_patch(view) =~ "cash_period=180"

      view |> element("button", "1y") |> render_click()
      assert assert_patch(view) =~ "cash_period=365"
    end
  end

  describe "recent activity tabs" do
    test "switches tabs via patch params", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      view |> element("button", "Payments") |> render_click()
      assert assert_patch(view) =~ "activity_tab=payments"
      assert render_async(view, 1_000) =~ "No payments yet."

      view |> element("button", "Bills") |> render_click()
      assert assert_patch(view) =~ "activity_tab=bills"
      assert render_async(view, 1_000) =~ "No bills yet."
    end
  end

  describe "top vendors window" do
    test "patches the URL with the selected window", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      view |> element("button", "YTD") |> render_click()
      assert assert_patch(view) =~ "vendor_window=ytd"
    end
  end

  describe "to approve queue" do
    setup %{tenant: tenant}, do: create_banking_accounts(tenant, "USD")

    test "lists pending transactions with suggestion chips", %{
      conn: conn,
      tenant: tenant,
      bank_account: bank_account,
      expense_gl_account: expense_gl_account
    } do
      _suggested =
        create_pending_transaction!(tenant, bank_account, "COFFEE ROASTERS",
          expense_account_id: expense_gl_account.id
        )

      unsuggested = create_pending_transaction!(tenant, bank_account, "MYSTERY CHARGE")

      {:ok, view, _html} = live(conn, ~p"/dashboard")
      html = render_async(view, 1_000)

      assert html =~ "COFFEE ROASTERS"
      assert html =~ "MYSTERY CHARGE"
      assert_review_count(view, 1)
      assert has_element?(view, "#dashboard-inbox a[href='/inbox']", "View all")

      assert has_element?(
               view,
               "#dashboard-inbox a[href='/inbox/#{unsuggested.id}']",
               "MYSTERY CHARGE"
             )

      refute has_element?(view, "#dashboard-inbox", "COFFEE ROASTERS")
      refute has_element?(view, "#dashboard-inbox", "all caught up")
      assert html =~ expense_gl_account.name
      assert html =~ "Post"
      assert html =~ "Review"
    end

    test "posts a fully-suggested transaction in one click", %{
      conn: conn,
      tenant: tenant,
      bank_account: bank_account,
      expense_gl_account: expense_gl_account,
      user: user
    } do
      txn =
        create_pending_transaction!(tenant, bank_account, "SAAS SUBSCRIPTION",
          expense_account_id: expense_gl_account.id
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      view
      |> element(~s(button[phx-value-id="#{txn.id}"]), "Post")
      |> render_click()

      assert render(view) =~ "Transaction posted"

      posted = Ash.get!(BankTransaction, txn.id, tenant: tenant.id, authorize?: false)
      assert posted.status == :posted
      assert posted.canonical_document_version_id != nil

      attempt =
        Repo.with_tenant(tenant.id, fn ->
          Repo.get_by!(BankTransactionMutationAttempt,
            tenant_id: tenant.id,
            bank_transaction_id: txn.id,
            action: :post
          )
        end)

      assert attempt.group_kind == :ui
      assert get_in(attempt.authority, ["state", "group", "actor_id"]) == user.id

      assert get_in(attempt.authority, ["state", "group", "executor_id"]) ==
               "BackfillWeb.DashboardLive/quick_post"

      refute render_async(view, 1_000) =~ "SAAS SUBSCRIPTION"
    end
  end

  describe "banking widget permissions" do
    setup %{tenant: tenant} do
      accounts = create_banking_accounts(tenant, "EUR")

      linked =
        Ash.update!(accounts.bank_gl_account, %{name: "Ledger Checking", sub_type: "bank"},
          tenant: tenant.id
        )

      card =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "manual-card",
            name: "Ledger Card",
            type: "liability",
            sub_type: "credit_card"
          },
          tenant: tenant.id
        )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_id: linked.id,
              debit_amount: Decimal.new("321.45")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_id: card.id,
              credit_amount: Decimal.new("321.45")
            }
          ]
        },
        tenant: tenant.id
      )

      txn =
        create_pending_transaction!(tenant, accounts.bank_account, "Coffee roaster",
          expense_account_id: accounts.expense_gl_account.id
        )

      Inbox.create_task!(
        %{
          tenant_id: tenant.id,
          task_type: :document_review,
          title: "Review receipt",
          description: "One open task"
        },
        tenant: tenant.id
      )

      %{txn: txn}
    end

    test "full access shows the transaction, feed name and ledger balances", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard")
      render_async(view, 1_000)

      assert_review_count(view, 1)
      assert has_element?(view, "#dashboard-inbox li", "Review receipt")
      assert has_element?(view, "#dashboard-to-approve li", "Coffee roaster")
      assert has_element?(view, "#dashboard-to-approve li", "Test Checking")
      assert has_element?(view, "#dashboard-to-approve li", "Expense")
      assert has_element?(view, "#dashboard-to-approve button", "Post")

      assert has_element?(
               view,
               "#dashboard-bank-accounts li",
               ~r/Test Checking.*6789.*\$321\.45/s
             )

      assert has_element?(view, "#dashboard-bank-accounts li", ~r/Ledger Card.*\$321\.45/s)
      refute has_element?(view, "#dashboard-bank-accounts li", "Ledger Checking")

      assert has_element?(
               view,
               "#dashboard-bank-accounts li",
               ~r/Bank balance as of Mar 31, 2026.*€654\.32/s
             )

      assert has_element?(
               view,
               "#dashboard-bank-accounts li",
               "Book balance as of #{Calendar.strftime(Date.utc_today(), "%b %d, %Y")}"
             )

      {:ok, banking, _html} = live(conn, ~p"/banking")

      assert has_element?(
               banking,
               "tr",
               ~r/Test Checking.*Bank balance as of Mar 31, 2026.*€654\.32/s
             )

      assert has_element?(banking, "tr", ~r/Test Checking.*Book.*\$321\.45/s)
    end

    test "finance readers see transactions, suggestions and GL accounts", ctx do
      view = scoped_dashboard(ctx, ["finance:read"])

      assert_review_count(view, 1)
      assert has_element?(view, "#dashboard-inbox li", "Review receipt")
      assert has_element?(view, "#dashboard-to-approve li", "Coffee roaster")
      assert has_element?(view, "#dashboard-to-approve li", "-€42.00")
      assert has_element?(view, "#dashboard-to-approve li", "Expense")
      refute has_element?(view, "#dashboard-to-approve li", "Test Checking")
      refute has_element?(view, "#dashboard-to-approve button", "Post")
      assert has_element?(view, "#dashboard-bank-accounts li", ~r/Ledger Checking.*\$321\.45/s)
      assert has_element?(view, "#dashboard-bank-accounts li", ~r/Ledger Card.*\$321\.45/s)
      refute has_element?(view, "#dashboard-bank-accounts li", "Test Checking")
      refute has_element?(view, "#dashboard-bank-accounts", "6789")

      render_click(view, "post_transaction", %{"id" => ctx.txn.id})
      assert Ash.get!(BankTransaction, ctx.txn.id, tenant: ctx.tenant.id).status == :pending
    end

    test "banking readers see the feed balance in the provider currency", ctx do
      view = scoped_dashboard(ctx, ["banking:read"])

      refute has_element?(view, "#dashboard-inbox")
      assert has_element?(view, "#dashboard-to-approve", "All transactions reviewed")
      refute has_element?(view, "#dashboard-to-approve li")
      assert has_element?(view, "#dashboard-bank-accounts li", ~r/Test Checking.*6789.*€654\.32/s)
      refute has_element?(view, "#dashboard-bank-accounts", "$321.45")
      refute has_element?(view, "#dashboard-bank-accounts li", "Ledger Card")
    end

    test "checklist totals and links use only the actor's readable data sources", ctx do
      finance = scoped_dashboard(ctx, ["finance:read"])
      assert has_element?(finance, "#setup-checklist", "of 8 complete")

      assert has_element?(
               finance,
               "#setup-checklist a[href='/ledger/accounts']",
               "Connect a credit card"
             )

      assert has_element?(finance, "#setup-checklist", "Import or create customers")

      banking = scoped_dashboard(ctx, ["banking:read"])
      assert has_element?(banking, "#setup-checklist", "1 of 2 complete")
      assert has_element?(banking, "#setup-checklist a[href='/banking']", "Connect a credit card")
      refute has_element?(banking, "#setup-checklist", "Import or create customers")

      refute has_element?(scoped_dashboard(ctx, []), "#setup-checklist")

      actor =
        Backfill.Actor.for_api_client(%{id: Ash.UUID.generate()},
          scopes: ["banking:read", "finance:read"]
        )

      assert %{items: [], total_count: 0} =
               SetupChecklist.compute(ctx.tenant, actor)
    end

    test "a caller without finance access cannot read inbox tasks", ctx do
      for scopes <- [[], ["ledger:read"]] do
        view = scoped_dashboard(ctx, scopes)

        refute has_element?(view, "#dashboard-inbox")
        assert has_element?(view, "#dashboard-to-approve", "All transactions reviewed")
        refute has_element?(view, "#dashboard-to-approve li")
        assert has_element?(view, "#dashboard-bank-accounts", "0 accounts")
        refute has_element?(view, "#dashboard-bank-accounts li")
      end
    end
  end

  describe "widget configurability" do
    test "hidden widgets do not render", %{conn: conn, tenant: tenant} do
      {:ok, _tenant} =
        Backfill.Tenants.update_tenant(
          tenant,
          %{dashboard_config: %{"top_vendors" => false, "recent_activity" => false}},
          authorize?: false
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard")
      html = render_async(view, 1_000)

      refute html =~ "Top Vendors"
      refute html =~ "Recent Activity"
      assert html =~ "To Approve"
    end

    test "configured default activity tab is respected", %{conn: conn, tenant: tenant} do
      {:ok, _tenant} =
        Backfill.Tenants.update_tenant(
          tenant,
          %{dashboard_config: %{"recent_activity_default_tab" => "payments"}},
          authorize?: false
        )

      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert render_async(view, 1_000) =~ "No payments yet."
    end
  end

  defp scoped_dashboard(%{conn: conn, tenant: tenant}, scopes) do
    actor = Backfill.Actor.for_api_client(tenant, scopes: scopes)
    {:ok, view, _html} = live_isolated(conn, ScopedDashboard, session: %{"actor" => actor})
    render_async(view, 1_000)
    view
  end

  defp assert_review_count(view, total) do
    assert has_element?(view, "#dashboard-inbox", "#{total} open")

    assert has_element?(
             view,
             "a[href='/inbox']",
             ~r/Needs review\s*#{total}\s*Open in Finance Inbox/
           )
  end

  defp create_banking_accounts(tenant, currency) do
    Backfill.TenantsFixtures.create_default_chart(tenant.id)
    _api_connection_id = ConnectionDefaults.ensure_api_connection_id!(tenant)

    [bank_gl_account] =
      Account
      |> Ash.Query.for_read(:by_slot, %{slot: "bank"})
      |> Ash.read!(tenant: tenant.id)

    [expense_gl_account] =
      Account
      |> Ash.Query.for_read(:by_slot, %{slot: "expense"})
      |> Ash.read!(tenant: tenant.id)

    bank_account =
      Ash.create!(
        BankAccount,
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: "acc_#{System.unique_integer([:positive])}",
          institution_name: "Test Bank",
          name: "Test Checking",
          account_type: "checking",
          currency: currency,
          mask: "6789",
          current_balance: Decimal.new("654.32"),
          balance_as_of: ~U[2026-03-31 18:00:00.000000Z],
          gl_account_id: bank_gl_account.id
        },
        tenant: tenant.id
      )

    %{
      bank_account: bank_account,
      bank_gl_account: bank_gl_account,
      expense_gl_account: expense_gl_account
    }
  end

  defp create_pending_transaction!(tenant, bank_account, description, opts \\ []) do
    txn =
      Ash.create!(
        BankTransaction,
        %{
          tenant_id: tenant.id,
          bank_account_id: bank_account.id,
          source_system: "test",
          source_id: "txn_#{System.unique_integer([:positive])}",
          amount: Decimal.new("-42.00"),
          currency: bank_account.currency,
          posted_at: DateTime.utc_now(),
          description: description,
          transaction_type: "expense"
        },
        tenant: tenant.id
      )

    case Keyword.get(opts, :expense_account_id) do
      nil ->
        txn

      expense_account_id ->
        {:ok, categorized} =
          Banking.categorize_bank_transaction(
            txn,
            %{transaction_type: "expense", expense_account_id: expense_account_id},
            tenant: tenant.id,
            authorize?: false
          )

        categorized
    end
  end

  def track_recent_query(_, _, %{source: table, query: query}, {owner, tenant_id})
      when table in ["finance_payments", "finance_vendor_bills"] do
    if Backfill.TenantContext.current() == tenant_id and String.contains?(query, "LIMIT") do
      send(owner, {:recent_query, table, self(), Repo.in_transaction?()})
    end
  end

  def track_recent_query(_, _, _, _), do: :ok
end

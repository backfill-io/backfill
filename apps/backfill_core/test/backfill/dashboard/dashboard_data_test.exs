# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Dashboard.DashboardDataTest do
  use Backfill.DataCase, async: false

  alias Backfill.Actor
  alias Backfill.Dashboard.DashboardData
  alias Backfill.Domains.Import
  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Platform
  alias Backfill.Ledger.Reports.ArAging
  alias Backfill.NavCounts
  alias Backfill.Repo
  alias Backfill.TenantsFixtures
  alias Backfill.Test.TenantRecords

  alias Backfill.Resources.{CanonicalVersion, ImportJob, TenantConnection}

  alias Backfill.Resources.Finance.Invoice

  describe "total_cash_balance/1" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Dashboard Test Tenant",
          slug: "dashboard-test-#{System.unique_integer([:positive])}"
        })

      # Create cash account with slot
      cash =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "cash",
            code: "1000",
            name: "Cash",
            type: "asset",
            slot: "cash",
            active: true
          },
          tenant: tenant.id
        )

      # Create bank account with slot
      bank =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "bank",
            code: "1100",
            name: "Bank Account",
            type: "asset",
            slot: "bank",
            active: true
          },
          tenant: tenant.id
        )

      # Create AR account (not cash)
      ar =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "ar",
            code: "1200",
            name: "Accounts Receivable",
            type: "asset",
            slot: "ar",
            active: true
          },
          tenant: tenant.id
        )

      # Create revenue account
      revenue =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "revenue",
            code: "4000",
            name: "Sales Revenue",
            type: "revenue",
            active: true
          },
          tenant: tenant.id
        )

      # Create expense account
      expense =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "expense",
            code: "5000",
            name: "Office Supplies",
            type: "expense",
            active: true
          },
          tenant: tenant.id
        )

      %{tenant: tenant, cash: cash, bank: bank, ar: ar, revenue: revenue, expense: expense}
    end

    test "returns zero when no journal entries exist", %{tenant: tenant} do
      balance = dashboard(tenant, &DashboardData.total_cash_balance/1)
      assert Decimal.equal?(balance, Decimal.new("0.00"))
    end

    test "calculates balance from journal entries on cash accounts", %{
      tenant: tenant,
      cash: cash,
      ar: ar
    } do
      # Create a posted journal entry: Debit Cash $500, Credit AR $500
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: cash.code,
              debit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: ar.code,
              credit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      balance = dashboard(tenant, &DashboardData.total_cash_balance/1)
      assert Decimal.equal?(balance, Decimal.new("500.00"))
    end

    test "includes both cash and bank slot accounts", %{
      tenant: tenant,
      cash: cash,
      bank: bank,
      ar: ar
    } do
      # Credit to cash account
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: cash.code,
              debit_amount: Decimal.new("300.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: ar.code,
              credit_amount: Decimal.new("300.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Credit to bank account
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: bank.code,
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: ar.code,
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      balance = dashboard(tenant, &DashboardData.total_cash_balance/1)
      # Cash: 300 + Bank: 200 = 500
      assert Decimal.equal?(balance, Decimal.new("500.00"))
    end

    test "excludes non-cash asset accounts", %{tenant: tenant, ar: ar, revenue: revenue} do
      # Create an invoice (Debit AR, Credit Revenue) - should not affect cash balance
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: ar.code,
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: revenue.code,
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      balance = dashboard(tenant, &DashboardData.total_cash_balance/1)
      # AR is not a cash account, so balance should be 0
      assert Decimal.equal?(balance, Decimal.new("0.00"))
    end
  end

  describe "cash_flow_by_period/2" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Cash Flow Test Tenant",
          slug: "cf-test-#{System.unique_integer([:positive])}"
        })

      cash =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "cash",
            code: "1000",
            name: "Cash",
            type: "asset",
            slot: "cash",
            active: true
          },
          tenant: tenant.id
        )

      ar =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "ar",
            code: "1200",
            name: "Accounts Receivable",
            type: "asset",
            slot: "ar",
            active: true
          },
          tenant: tenant.id
        )

      expense =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "expense",
            code: "5000",
            name: "Office Supplies",
            type: "expense",
            active: true
          },
          tenant: tenant.id
        )

      %{tenant: tenant, cash: cash, ar: ar, expense: expense}
    end

    test "returns empty list when no journal entries exist", %{tenant: tenant} do
      cash_flow = dashboard(tenant, &DashboardData.cash_flow_by_period(&1, 6))
      assert cash_flow == []
    end

    test "calculates inflow and outflow from cash account entries", %{
      tenant: tenant,
      cash: cash,
      ar: ar,
      expense: expense
    } do
      today = Date.utc_today()

      # Inflow: Debit Cash (receive payment)
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: today,
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: cash.code,
              debit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: ar.code,
              credit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Outflow: Credit Cash (pay expense)
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: today,
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: expense.code,
              debit_amount: Decimal.new("100.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: cash.code,
              credit_amount: Decimal.new("100.00")
            }
          ]
        },
        tenant: tenant.id
      )

      cash_flow = dashboard(tenant, &DashboardData.cash_flow_by_period(&1, 6))

      assert length(cash_flow) == 1
      [period] = cash_flow
      assert Decimal.equal?(period.inflow, Decimal.new("500.00"))
      assert Decimal.equal?(period.outflow, Decimal.new("100.00"))
      assert Decimal.equal?(period.net, Decimal.new("400.00"))
    end
  end

  describe "expenses_by_category/2" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Expenses Test Tenant",
          slug: "exp-test-#{System.unique_integer([:positive])}"
        })

      cash =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "cash",
            code: "1000",
            name: "Cash",
            type: "asset",
            slot: "cash",
            active: true
          },
          tenant: tenant.id
        )

      office_supplies =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "office",
            code: "5100",
            name: "Office Supplies",
            type: "expense",
            active: true
          },
          tenant: tenant.id
        )

      travel =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "travel",
            code: "5200",
            name: "Travel",
            type: "expense",
            active: true
          },
          tenant: tenant.id
        )

      %{tenant: tenant, cash: cash, office_supplies: office_supplies, travel: travel}
    end

    test "returns empty list when no expense entries", %{tenant: tenant} do
      expenses = dashboard(tenant, &DashboardData.expenses_by_category(&1, 1))
      assert expenses == []
    end

    test "groups expenses by account name", %{
      tenant: tenant,
      cash: cash,
      office_supplies: office_supplies,
      travel: travel
    } do
      today = Date.utc_today()

      # Office supplies expense
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: today,
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: office_supplies.code,
              debit_amount: Decimal.new("150.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: cash.code,
              credit_amount: Decimal.new("150.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Travel expense
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: today,
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: travel.code,
              debit_amount: Decimal.new("300.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: cash.code,
              credit_amount: Decimal.new("300.00")
            }
          ]
        },
        tenant: tenant.id
      )

      expenses = dashboard(tenant, &DashboardData.expenses_by_category(&1, 1))

      assert length(expenses) == 2

      # Expenses should be sorted by amount descending
      [first, second] = expenses
      assert first.category == "Travel"
      assert Decimal.equal?(first.amount, Decimal.new("300.00"))
      assert second.category == "Office Supplies"
      assert Decimal.equal?(second.amount, Decimal.new("150.00"))
    end
  end

  describe "balance_sheet_summary/1" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "BS Summary Test Tenant",
          slug: "bs-sum-test-#{System.unique_integer([:positive])}"
        })

      cash =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "cash",
            code: "1000",
            name: "Cash",
            type: "asset",
            slot: "cash",
            active: true
          },
          tenant: tenant.id
        )

      equity =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "equity",
            code: "3000",
            name: "Owner's Equity",
            type: "equity",
            active: true
          },
          tenant: tenant.id
        )

      %{tenant: tenant, cash: cash, equity: equity}
    end

    test "returns balance sheet summary with correct keys", %{tenant: tenant} do
      summary = dashboard(tenant, &DashboardData.balance_sheet_summary/1)

      assert Map.has_key?(summary, :as_of_date)
      assert Map.has_key?(summary, :total_assets)
      assert Map.has_key?(summary, :total_liabilities)
      assert Map.has_key?(summary, :total_equity)
      assert Map.has_key?(summary, :is_balanced)
    end

    test "returns totals from journal entries", %{tenant: tenant, cash: cash, equity: equity} do
      # Owner investment: Debit Cash, Credit Owner's Equity
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: Date.utc_today(),
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: cash.code,
              debit_amount: Decimal.new("10000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: equity.code,
              credit_amount: Decimal.new("10000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      summary = dashboard(tenant, &DashboardData.balance_sheet_summary/1)

      assert Decimal.equal?(summary.total_assets, Decimal.new("10000.00"))
      assert Decimal.equal?(summary.total_equity, Decimal.new("10000.00"))
      assert summary.is_balanced == true
    end

    test "propagates unresolved currency history", %{tenant: tenant, cash: cash, equity: equity} do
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

      assert_raise Backfill.Ledger.UnresolvedCurrencyError, fn ->
        dashboard(tenant, &DashboardData.balance_sheet_summary/1)
      end
    end
  end

  describe "cash_balance_trend/2" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Trend Test Tenant",
          slug: "trend-test-#{System.unique_integer([:positive])}"
        })

      cash =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "cash",
            code: "1000",
            name: "Cash",
            type: "asset",
            slot: "cash",
            active: true
          },
          tenant: tenant.id
        )

      ar =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "ar",
            code: "1200",
            name: "Accounts Receivable",
            type: "asset",
            slot: "ar",
            active: true
          },
          tenant: tenant.id
        )

      %{tenant: tenant, cash: cash, ar: ar}
    end

    test "returns trend data for N days", %{tenant: tenant, cash: cash, ar: ar} do
      today = Date.utc_today()

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: today,
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: cash.code,
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: ar.code,
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      trend = dashboard(tenant, &DashboardData.cash_balance_trend(&1, 7))

      assert is_list(trend)
      assert length(trend) == 8
      # Each entry should have date and balance
      first = List.first(trend)
      assert Map.has_key?(first, :date)
      assert Map.has_key?(first, :balance)
      # Last entry (today) should have balance of 1000
      last = List.last(trend)
      assert Decimal.equal?(last.balance, Decimal.new("1000.00"))
    end
  end

  describe "bank_accounts_with_balances/2" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Bank Accounts Test Tenant",
          slug: "ba-test-#{System.unique_integer([:positive])}"
        })

      %{tenant: tenant}
    end

    test "includes active bank and credit-card slots as manual accounts", %{tenant: tenant} do
      for {slot, type, active} <- [
            {"bank", "asset", false},
            {"bank", "asset", true},
            {"credit_card", "liability", true},
            {"cash", "asset", true}
          ] do
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "#{slot}-#{active}",
            name: "#{slot}-#{active}",
            type: type,
            slot: slot,
            active: active
          },
          tenant: tenant.id
        )
      end

      accounts = banking_dashboard(tenant, &DashboardData.bank_accounts_with_balances/2)

      assert Enum.map(accounts, &{&1.name, &1.account_type, &1.source}) == [
               {"bank-true", "checking", "gl_account"},
               {"credit_card-true", "credit_card", "gl_account"}
             ]
    end

    test "returns empty list when no bank accounts", %{tenant: tenant} do
      accounts =
        banking_dashboard(tenant, &DashboardData.bank_accounts_with_balances/2)

      assert accounts == []
    end
  end

  describe "connectors_with_status/1" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Connector Test Tenant",
          slug: "conn-test-#{System.unique_integer([:positive])}"
        })

      %{tenant: tenant}
    end

    test "returns empty list when no connectors", %{tenant: tenant} do
      connectors = dashboard(tenant, &DashboardData.connectors_with_status/1)
      assert connectors == []
    end

    test "returns connector with status", %{tenant: tenant} do
      Backfill.Resources.TenantConnection
      |> Ash.Changeset.for_create(:create, %{
        connector: "quickbooks",
        connection_id: "conn_#{System.unique_integer([:positive])}",
        label: "QuickBooks Online"
      })
      |> Ash.create!(tenant: tenant.id)

      connectors = dashboard(tenant, &DashboardData.connectors_with_status/1)
      assert length(connectors) == 1
      [conn] = connectors
      assert conn.connector == "quickbooks"
      assert conn.label == "QuickBooks Online"
      assert conn.enabled == true
      assert conn.inserted_at
      assert conn.last_import_completed_at == nil
      assert conn.active_import_count == 0
    end

    test "aggregates only native imports pinned to this tenant's canonical connection", %{
      tenant: tenant
    } do
      connection = insert_connection!(tenant.id, "mercury", "Mercury")
      completed_at = hours_ago(1)
      insert_native_import!(connection, :completed, completed_at: completed_at)
      insert_native_import!(connection, :completed, completed_at: hours_ago(48))
      insert_native_import!(connection, :pending)
      insert_native_import!(connection, :running)
      insert_native_import!(connection, :paused)
      insert_native_import!(connection, :scheduled)
      insert_native_import!(connection, :failed, completed_at: DateTime.utc_now())
      insert_native_import!(connection, :running, native_connection_id: "unresolved-old-id")

      insert_native_import!(connection, :completed,
        completed_at: DateTime.utc_now(),
        source: "connector_runtime"
      )

      other = create_test_tenant!("Other Connector Status")
      other_connection = insert_connection!(other.id, "mercury", "Other Mercury")

      insert_native_import!(other_connection, :completed,
        completed_at: DateTime.utc_now(),
        native_connection_id: connection.id
      )

      insert_native_import!(other_connection, :running, native_connection_id: connection.id)

      assert [status] = dashboard(tenant, &DashboardData.connectors_with_status/1)
      assert status.id == connection.id
      assert status.last_import_completed_at == completed_at
      assert status.active_import_count == 3
    end

    test "excludes archived connections while preserving other disabled connections", %{
      tenant: tenant
    } do
      archived = insert_connection!(tenant.id, "mercury", "Archived")
      disabled = insert_connection!(tenant.id, "mercury", "Disabled")

      Platform.update_connection!(
        archived,
        %{enabled: false, config: %{"nativeArchived" => true}},
        tenant: tenant.id,
        authorize?: false
      )

      Platform.update_connection!(disabled, %{enabled: false},
        tenant: tenant.id,
        authorize?: false
      )

      assert [%{id: id, enabled: false}] =
               dashboard(tenant, &DashboardData.connectors_with_status/1)

      assert id == disabled.id
    end

    test "excludes first-party API pseudo-connection", %{tenant: tenant} do
      Backfill.Resources.TenantConnection
      |> Ash.Changeset.for_create(:create, %{
        connector: "api",
        connection_id: "default",
        label: "API"
      })
      |> Ash.create!(tenant: tenant.id)

      assert dashboard(tenant, &DashboardData.connectors_with_status/1) == []
    end
  end

  describe "invoice_summary/1" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Invoice Summary Test Tenant",
          slug: "inv-sum-test-#{System.unique_integer([:positive])}"
        })

      %{tenant: tenant}
    end

    test "returns summary with zero counts when no invoices", %{tenant: tenant} do
      summary = dashboard(tenant, &DashboardData.invoice_summary/1)
      assert summary.total_count == 0
      assert Decimal.equal?(summary.total_amount, Decimal.new("0"))
      assert summary.overdue_count == 0
    end

    test "returns counts and amounts with open invoices", %{tenant: tenant} do
      Backfill.Resources.Finance.Invoice
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        source_system: "test",
        source_id: "inv_#{System.unique_integer([:positive])}",
        document_type: "invoice",
        document_number: "INV-001",
        currency: "USD",
        total_amount: Decimal.new("500.00"),
        approval_status: :approved,
        payment_status: :unpaid
      })
      |> Ash.create!(tenant: tenant.id)

      summary = dashboard(tenant, &DashboardData.invoice_summary/1)
      assert summary.total_count == 1
      assert Decimal.equal?(summary.total_amount, Decimal.new("500.00"))
    end

    test "uses canonical due date instead of invoice date for overdue status", %{tenant: tenant} do
      invoice =
        create_dashboard_invoice!(tenant, %{
          document_number: "INV-NOT-DUE",
          document_date: Date.add(Date.utc_today(), -40),
          effective_date: Date.add(Date.utc_today(), -40),
          total_amount: Decimal.new("3000.00")
        })

      create_dashboard_invoice_version!(tenant, invoice, Date.add(Date.utc_today(), 3))

      summary = dashboard(tenant, &DashboardData.invoice_summary/1)

      assert summary.total_count == 1
      assert Decimal.equal?(summary.total_amount, Decimal.new("3000.00"))
      assert summary.overdue_count == 0
      assert Decimal.equal?(summary.overdue_amount, Decimal.new("0"))
      assert dashboard(tenant, &DashboardData.overdue_invoices/1) == []
    end

    test "counts invoices overdue by canonical due date", %{tenant: tenant} do
      due_date = Date.add(Date.utc_today(), -2)

      invoice =
        create_dashboard_invoice!(tenant, %{
          document_number: "INV-DUE",
          document_date: Date.utc_today(),
          effective_date: Date.utc_today(),
          total_amount: Decimal.new("125.00")
        })

      create_dashboard_invoice_version!(tenant, invoice, due_date)

      summary = dashboard(tenant, &DashboardData.invoice_summary/1)

      assert summary.overdue_count == 1
      assert Decimal.equal?(summary.overdue_amount, Decimal.new("125.00"))

      assert [%{id: invoice_id, due_date: ^due_date, days_overdue: days_overdue}] =
               dashboard(tenant, &DashboardData.overdue_invoices/1)

      assert invoice_id == invoice.id
      assert days_overdue == Date.diff(Date.utc_today(), due_date)
    end

    test "overdue rows use remaining balances from the aging summary", %{tenant: tenant} do
      due = Date.add(Date.utc_today(), -2)

      create_dashboard_invoice!(tenant, %{
        document_number: "INV-PARTIAL",
        effective_date: due,
        payment_status: :partially_paid,
        total_amount: Decimal.new("90"),
        amount_paid: Decimal.new("15"),
        balance_due: Decimal.new("75")
      })

      insert_bill!(tenant.id, "supplier", "80", due,
        payment_status: "partially_paid",
        amount_paid: Decimal.new("25")
      )

      assert [invoice] = dashboard(tenant, &DashboardData.overdue_invoices/1)
      assert Decimal.equal?(invoice.balance_due, "75")
      assert [bill] = dashboard(tenant, &DashboardData.overdue_bills/1)
      assert Decimal.equal?(bill.balance_due, "55")
    end

    test "does not combine open invoices across currencies", %{tenant: tenant} do
      create_dashboard_invoice!(tenant, %{
        document_number: "INV-USD",
        currency: "USD",
        total_amount: Decimal.new("100.00")
      })

      create_dashboard_invoice!(tenant, %{
        document_number: "INV-EUR",
        currency: "EUR",
        total_amount: Decimal.new("200.00")
      })

      summary = dashboard(tenant, &DashboardData.invoice_summary/1)

      refute summary.functional_totals_complete?
      assert is_nil(summary.total_amount)
      assert Decimal.equal?(summary.totals_by_currency["USD"].total_outstanding, "100.00")
      assert Decimal.equal?(summary.totals_by_currency["EUR"].total_outstanding, "200.00")

      aging = ArAging.generate(tenant.id, Date.utc_today())

      assert Decimal.equal?(
               summary.totals_by_currency["USD"].total_outstanding,
               aging.totals_by_currency["USD"].total_outstanding
             )

      assert Decimal.equal?(
               summary.totals_by_currency["EUR"].total_outstanding,
               aging.totals_by_currency["EUR"].total_outstanding
             )
    end
  end

  describe "bill_summary/1" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Bill Summary Test Tenant",
          slug: "bill-sum-test-#{System.unique_integer([:positive])}"
        })

      %{tenant: tenant}
    end

    test "returns summary with zero counts when no bills", %{tenant: tenant} do
      summary = dashboard(tenant, &DashboardData.bill_summary/1)
      assert summary.total_count == 0
      assert Decimal.equal?(summary.total_amount, Decimal.new("0"))
      assert summary.overdue_count == 0
    end
  end

  describe "overdue_invoices/2" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Overdue Test Tenant",
          slug: "overdue-test-#{System.unique_integer([:positive])}"
        })

      %{tenant: tenant}
    end

    test "returns empty list when no overdue invoices", %{tenant: tenant} do
      invoices = dashboard(tenant, &DashboardData.overdue_invoices/1)
      assert invoices == []
    end
  end

  describe "inbox_summary/2" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "Inbox Test Tenant",
          slug: "inbox-test-#{System.unique_integer([:positive])}"
        })

      %{tenant: tenant}
    end

    test "returns zero counts when no tasks", %{tenant: tenant} do
      summary = banking_dashboard(tenant, &DashboardData.inbox_summary/2)
      assert summary.open_count == 0
      assert summary.recent_tasks == []
    end
  end

  describe "income_statement_summary/1" do
    setup do
      tenant =
        TenantsFixtures.tenant_fixture(%{
          id: Ecto.UUID.generate(),
          name: "IS Summary Test Tenant",
          slug: "is-sum-test-#{System.unique_integer([:positive])}"
        })

      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "revenue",
          code: "4000",
          name: "Sales Revenue",
          type: "revenue",
          active: true
        },
        tenant: tenant.id
      )

      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "expense",
          code: "5000",
          name: "Operating Expenses",
          type: "expense",
          active: true
        },
        tenant: tenant.id
      )

      %{tenant: tenant}
    end

    test "returns summary structure", %{tenant: tenant} do
      summary = dashboard(tenant, &DashboardData.income_statement_summary/1)

      assert Map.has_key?(summary, :start_date)
      assert Map.has_key?(summary, :end_date)
      assert Map.has_key?(summary, :total_revenue)
      assert Map.has_key?(summary, :total_expenses)
      assert Map.has_key?(summary, :net_income)
    end

    test "propagates unresolved currency history", %{tenant: tenant} do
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
              account_code: "5000",
              debit_amount: Decimal.new("100.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("100.00")
            }
          ]
        },
        tenant: tenant.id
      )

      assert_raise Backfill.Ledger.UnresolvedCurrencyError, fn ->
        dashboard(tenant, &DashboardData.income_statement_summary/1)
      end
    end
  end

  describe "top_vendors/2" do
    setup do
      tenant = create_test_tenant!("Top Vendors")
      %{tenant: tenant}
    end

    test "returns empty list when no vendor spend", %{tenant: tenant} do
      assert dashboard(tenant, &DashboardData.top_vendors/1) == []
    end

    test "aggregates bills and expenses per vendor with names resolved", %{tenant: tenant} do
      {_uuid, acme_sid} = insert_vendor!(tenant.id, "Acme Cloud")

      insert_bill!(tenant.id, acme_sid, "100.00", Date.utc_today())
      insert_bill!(tenant.id, acme_sid, "200.00", Date.add(Date.utc_today(), -10))
      insert_expense!(tenant.id, vendor_id: acme_sid, amount: "50.00")

      [row] = dashboard(tenant, &DashboardData.top_vendors/1)

      assert row.vendor_name == "Acme Cloud"
      assert Decimal.equal?(row.total, Decimal.new("350.00"))
      assert row.count == 3
      assert_in_delta row.share, 1.0, 0.001
    end

    test "combines canonical and source vendor references without losing linked bill names", %{
      tenant: tenant
    } do
      {id, source_id} = insert_vendor!(tenant.id, "Sample Vendor")
      insert_bill!(tenant.id, id, "75.00", Date.utc_today())
      insert_expense!(tenant.id, vendor_id: source_id, amount: "25.00")

      assert [%{vendor_name: "Sample Vendor"}] =
               dashboard(tenant, &DashboardData.recent_bills/1)

      assert [%{vendor_uuid: ^id, vendor_name: "Sample Vendor", count: 2, total: total}] =
               dashboard(tenant, &DashboardData.top_vendors/1)

      assert Decimal.equal?(total, "100.00")
    end

    test "falls back to expense vendor_name and Unassigned", %{tenant: tenant} do
      insert_expense!(tenant.id, vendor_name: "Corner Deli", amount: "40.00")
      insert_bill!(tenant.id, "ghost-vendor", "60.00", Date.utc_today())

      rows = dashboard(tenant, &DashboardData.top_vendors/1)
      names = Enum.map(rows, & &1.vendor_name) |> Enum.sort()

      assert names == ["Corner Deli", "Unassigned"]
    end

    test "respects the trailing window", %{tenant: tenant} do
      {_uuid, sid} = insert_vendor!(tenant.id, "Windowed Vendor")

      insert_bill!(tenant.id, sid, "100.00", Date.add(Date.utc_today(), -100))

      assert dashboard(tenant, &DashboardData.top_vendors(&1, days: 90)) == []
      assert [_row] = dashboard(tenant, &DashboardData.top_vendors(&1, days: 120))
    end

    test "excludes rejected and void documents", %{tenant: tenant} do
      {_uuid, sid} = insert_vendor!(tenant.id, "Void Vendor")

      insert_bill!(tenant.id, sid, "100.00", Date.utc_today(), approval_status: "void")
      insert_bill!(tenant.id, sid, "200.00", Date.utc_today(), approval_status: "rejected")

      assert dashboard(tenant, &DashboardData.top_vendors/1) == []
    end

    test "rolls up vendors beyond the limit into Everything else", %{tenant: tenant} do
      for {name, amount} <- [{"V One", "300.00"}, {"V Two", "200.00"}, {"V Three", "100.00"}] do
        {_uuid, sid} = insert_vendor!(tenant.id, name)
        insert_bill!(tenant.id, sid, amount, Date.utc_today())
      end

      rows = dashboard(tenant, &DashboardData.top_vendors(&1, limit: 2))

      assert [%{vendor_name: "V One"}, %{vendor_name: "V Two"}, rollup] = rows
      assert rollup.vendor_name == "Everything else"
      assert rollup.rollup
      assert Decimal.equal?(rollup.total, Decimal.new("100.00"))
      assert_in_delta Enum.sum(Enum.map(rows, & &1.share)), 1.0, 0.001
    end

    test "partitions vendor totals and shares by currency", %{tenant: tenant} do
      {_uuid, sid} = insert_vendor!(tenant.id, "Global Vendor")
      insert_bill!(tenant.id, sid, "100.00", Date.utc_today())

      insert_bill!(tenant.id, sid, "250.00", Date.utc_today(), currency: "EUR")

      rows = dashboard(tenant, &DashboardData.top_vendors/1)

      assert Enum.map(rows, & &1.currency) == ["EUR", "USD"]
      assert Enum.all?(rows, &(&1.share == 1.0))
      assert Enum.any?(rows, &(&1.currency == "USD" and Decimal.equal?(&1.total, "100.00")))
      assert Enum.any?(rows, &(&1.currency == "EUR" and Decimal.equal?(&1.total, "250.00")))
    end

    test "is tenant-isolated", %{tenant: tenant} do
      other = create_test_tenant!("Other Tenant")
      {_uuid, sid} = insert_vendor!(other.id, "Other Vendor")
      insert_bill!(other.id, sid, "999.00", Date.utc_today())

      assert dashboard(tenant, &DashboardData.top_vendors/1) == []
    end
  end

  describe "recent_invoices/2" do
    setup do
      tenant = create_test_tenant!("Recent Invoices")
      %{tenant: tenant}
    end

    test "returns invoices newest first with a limit", %{tenant: tenant} do
      for {number, days_ago} <- [{"INV-OLD", 10}, {"INV-NEW", 0}, {"INV-MID", 5}] do
        create_dashboard_invoice!(tenant, %{
          document_number: number,
          document_date: Date.add(Date.utc_today(), -days_ago)
        })
      end

      rows = dashboard(tenant, &DashboardData.recent_invoices(&1, 2))

      assert Enum.map(rows, & &1.document_number) == ["INV-NEW", "INV-MID"]
    end

    test "is tenant-isolated", %{tenant: tenant} do
      other = create_test_tenant!("Other Recent Inv")
      create_dashboard_invoice!(other, %{document_number: "INV-OTHER"})

      assert dashboard(tenant, &DashboardData.recent_invoices/1) == []
    end
  end

  describe "recent_payments/2" do
    setup do
      tenant = create_test_tenant!("Recent Payments")
      %{tenant: tenant}
    end

    test "returns payments newest first with customer names", %{tenant: tenant} do
      customer_id = insert_customer!(tenant.id, "Big Corp")

      insert_payment!(tenant.id,
        amount: "10.00",
        occurred_at: hours_ago(30),
        customer_id: customer_id
      )

      insert_payment!(tenant.id, amount: "20.00", occurred_at: hours_ago(1))

      assert [newest, oldest] = dashboard(tenant, &DashboardData.recent_payments/1)
      assert Decimal.equal?(newest.amount, Decimal.new("20.00"))
      assert oldest.customer_name == "Big Corp"
    end

    test "is tenant-isolated", %{tenant: tenant} do
      other = create_test_tenant!("Other Recent Pay")
      insert_payment!(other.id, amount: "10.00", occurred_at: hours_ago(1))

      assert dashboard(tenant, &DashboardData.recent_payments/1) == []
    end
  end

  describe "recent_bills/2" do
    setup do
      tenant = create_test_tenant!("Recent Bills")
      %{tenant: tenant}
    end

    test "returns bills newest first with vendor names resolved", %{tenant: tenant} do
      {_uuid, sid} = insert_vendor!(tenant.id, "Named Vendor")

      insert_bill!(tenant.id, sid, "10.00", Date.add(Date.utc_today(), -5),
        document_number: "BILL-OLD"
      )

      insert_bill!(tenant.id, sid, "20.00", Date.utc_today(), document_number: "BILL-NEW")

      assert [newest, oldest] = dashboard(tenant, &DashboardData.recent_bills/1)
      assert newest.document_number == "BILL-NEW"
      assert oldest.vendor_name == "Named Vendor"
    end

    test "falls back to bill_date when document_date is missing", %{tenant: tenant} do
      {_uuid, sid} = insert_vendor!(tenant.id, "Bill Date Vendor")

      insert_bill!(tenant.id, sid, "10.00", nil, bill_date: Date.utc_today())

      assert [row] = dashboard(tenant, &DashboardData.recent_bills/1)
      assert row.document_date == Date.utc_today()
    end
  end

  describe "pending_bank_transactions/3" do
    setup do
      tenant = create_test_tenant!("Pending Txns")

      expense_account =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "expense",
            code: "5000",
            name: "Software",
            type: "expense",
            active: true
          },
          tenant: tenant.id
        )

      bank_account_id = insert_bank_account!(tenant.id, "Main Checking")

      %{tenant: tenant, expense_account: expense_account, bank_account_id: bank_account_id}
    end

    test "returns empty list when nothing is pending", %{tenant: tenant} do
      assert banking_dashboard(tenant, &DashboardData.pending_bank_transactions/2) == []
    end

    test "banking widgets return no data for a missing actor or a different tenant", %{
      tenant: tenant,
      bank_account_id: bank_account_id
    } do
      insert_bank_transaction!(tenant.id, bank_account_id, description: "Pending")

      other_actor =
        Actor.for_api_client(create_test_tenant!("Other reader"),
          scopes: ["banking:read", "finance:read"]
        )

      Repo.with_tenant(tenant.id, fn ->
        for actor <- [nil, other_actor] do
          assert NavCounts.pending_bank_transactions(tenant.id, actor) == 0
          assert DashboardData.pending_bank_transactions(tenant.id, actor) == []
          assert DashboardData.bank_accounts_with_balances(tenant.id, actor) == []
        end
      end)
    end

    test "returns pending transactions newest first with account names", %{
      tenant: tenant,
      bank_account_id: bank_account_id
    } do
      insert_bank_transaction!(tenant.id, bank_account_id,
        description: "Older",
        posted_at: hours_ago(48)
      )

      insert_bank_transaction!(tenant.id, bank_account_id,
        description: "Newer",
        posted_at: hours_ago(1)
      )

      insert_bank_transaction!(tenant.id, bank_account_id,
        description: "Posted",
        status: "posted",
        posted_at: hours_ago(0)
      )

      rows =
        banking_dashboard(tenant, &DashboardData.pending_bank_transactions/2)

      assert Enum.map(rows, & &1.description) == ["Newer", "Older"]
      assert hd(rows).bank_account_name == "Main Checking"
    end

    test "resolves the suggested account name for complete suggestions", %{
      tenant: tenant,
      expense_account: expense_account,
      bank_account_id: bank_account_id
    } do
      insert_bank_transaction!(tenant.id, bank_account_id,
        description: "Suggested",
        transaction_type: "expense",
        expense_account_id: expense_account.id
      )

      insert_bank_transaction!(tenant.id, bank_account_id,
        description: "Unsuggested",
        transaction_type: "expense"
      )

      rows =
        banking_dashboard(tenant, &DashboardData.pending_bank_transactions/2)

      suggested = Enum.find(rows, &(&1.description == "Suggested"))
      unsuggested = Enum.find(rows, &(&1.description == "Unsuggested"))

      assert suggested.suggested_account_name == "Software"
      assert unsuggested.suggested_account_name == nil
    end

    test "is tenant-isolated", %{tenant: tenant} do
      other = create_test_tenant!("Other Pending")
      other_account_id = insert_bank_account!(other.id, "Other Checking")
      insert_bank_transaction!(other.id, other_account_id, description: "Other txn")

      assert banking_dashboard(tenant, &DashboardData.pending_bank_transactions/2) == []
    end
  end

  describe "unhealthy_connectors/2" do
    setup do
      tenant = create_test_tenant!("Unhealthy Connectors")
      %{tenant: tenant}
    end

    test "includes failing and stale connectors, excludes healthy ones", %{tenant: tenant} do
      healthy = insert_connection!(tenant.id, "quickbooks", "Healthy")
      degraded = insert_connection!(tenant.id, "xero", "Degraded")
      stale = insert_connection!(tenant.id, "stripe", "Stale")

      set_connection_health!(degraded, health_status: "degraded")
      set_connection_health!(healthy, last_success_at: hours_ago(1))
      set_connection_health!(stale, last_success_at: hours_ago(48))

      labels =
        dashboard(tenant, &DashboardData.unhealthy_connectors/1)
        |> Enum.map(& &1.label)
        |> Enum.sort()

      assert labels == ["Degraded", "Stale"]
    end

    test "includes enabled unknown connectors that have never synced and are old", %{
      tenant: tenant
    } do
      fresh = insert_connection!(tenant.id, "quickbooks", "Fresh")
      old = insert_connection!(tenant.id, "xero", "Old Never Synced")

      set_connection_health!(fresh, health_status: "unknown", inserted_at: hours_ago(1))
      set_connection_health!(old, health_status: "unknown", inserted_at: hours_ago(48))

      labels =
        dashboard(tenant, &DashboardData.unhealthy_connectors/1)
        |> Enum.map(& &1.label)

      assert labels == ["Old Never Synced"]
    end

    test "excludes stale first-party API pseudo-connection", %{tenant: tenant} do
      api = insert_connection!(tenant.id, "api", "API")

      set_connection_health!(api, health_status: "unknown", inserted_at: hours_ago(48))

      assert dashboard(tenant, &DashboardData.unhealthy_connectors/1) == []
    end

    test "uses completed native imports for freshness without masking current health failures", %{
      tenant: tenant
    } do
      connection = insert_connection!(tenant.id, "mercury", "Mercury primary")

      set_connection_health!(connection,
        health_status: "unknown",
        inserted_at: hours_ago(48),
        last_success_at: hours_ago(48)
      )

      insert_native_import!(connection, :completed, completed_at: hours_ago(1))

      assert dashboard(tenant, &DashboardData.unhealthy_connectors/1) == []

      set_connection_health!(connection, health_status: "unhealthy")

      assert [%{id: id, health_status: :unhealthy}] =
               dashboard(tenant, &DashboardData.unhealthy_connectors/1)

      assert id == connection.id
    end

    test "active imports do not make a stale connection fresh", %{tenant: tenant} do
      connection = insert_connection!(tenant.id, "mercury", "Stale Mercury")
      set_connection_health!(connection, inserted_at: hours_ago(48))
      insert_native_import!(connection, :running)

      assert [%{id: id, active_import_count: 1}] =
               dashboard(tenant, &DashboardData.unhealthy_connectors/1)

      assert id == connection.id
    end
  end

  # ============================================================================
  # Fixtures
  # ============================================================================

  defp banking_dashboard(tenant, query) do
    actor = Actor.for_api_client(tenant, scopes: ["finance:read", "banking:read"])
    dashboard(tenant, &query.(&1, actor))
  end

  defp dashboard(tenant, query), do: Repo.with_tenant(tenant.id, fn -> query.(tenant.id) end)

  defp create_test_tenant!(name) do
    TenantsFixtures.tenant_fixture(%{
      id: Ecto.UUID.generate(),
      name: "#{name} Test Tenant",
      slug: "dd-#{System.unique_integer([:positive])}"
    })
  end

  defp hours_ago(hours) do
    DateTime.utc_now()
    |> DateTime.add(-hours * 3600, :second)
    |> DateTime.truncate(:microsecond)
  end

  defp now_ts, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)

  defp dump_uuid!(uuid), do: Ecto.UUID.dump!(uuid)

  defp insert_vendor!(tenant_id, name) do
    id = Ecto.UUID.generate()
    source_id = "vendor-#{System.unique_integer([:positive])}"

    TenantRecords.insert_all(tenant_id, "finance_vendors", [
      %{
        id: dump_uuid!(id),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: source_id,
        name: name,
        tax_ids: [],
        metadata: %{},
        inserted_at: now_ts(),
        updated_at: now_ts()
      }
    ])

    {id, source_id}
  end

  defp insert_bill!(tenant_id, vendor_source_id, total_amount, document_date, opts \\ []) do
    TenantRecords.insert_all(tenant_id, "finance_vendor_bills", [
      %{
        id: dump_uuid!(Ecto.UUID.generate()),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: "bill-#{System.unique_integer([:positive])}",
        document_number: Keyword.get(opts, :document_number, "BILL"),
        vendor_id: vendor_source_id,
        approval_status: Keyword.get(opts, :approval_status, "approved"),
        payment_status: Keyword.get(opts, :payment_status, "unpaid"),
        currency: Keyword.get(opts, :currency, "USD"),
        total_amount: Decimal.new(total_amount),
        amount_paid: Keyword.get(opts, :amount_paid, Decimal.new(0)),
        document_date: document_date,
        bill_date: Keyword.get(opts, :bill_date, document_date),
        due_date: Keyword.get(opts, :due_date, document_date),
        metadata: %{},
        inserted_at: now_ts(),
        updated_at: now_ts()
      }
    ])

    :ok
  end

  defp insert_expense!(tenant_id, opts) do
    TenantRecords.insert_all(tenant_id, "finance_expenses", [
      %{
        id: dump_uuid!(Ecto.UUID.generate()),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: "exp-#{System.unique_integer([:positive])}",
        document_type: "finance.expense",
        amount: Decimal.new(Keyword.fetch!(opts, :amount)),
        total_amount: Decimal.new(Keyword.fetch!(opts, :amount)),
        currency: "USD",
        expense_date: Keyword.get(opts, :expense_date, Date.utc_today()),
        approval_status: Keyword.get(opts, :approval_status, "approved"),
        vendor_id: Keyword.get(opts, :vendor_id),
        vendor_name: Keyword.get(opts, :vendor_name),
        is_1099_eligible: false,
        payment_method_details: %{},
        metadata: %{},
        inserted_at: now_ts(),
        updated_at: now_ts()
      }
    ])

    :ok
  end

  defp insert_customer!(tenant_id, name) do
    id = Ecto.UUID.generate()

    TenantRecords.insert_all(tenant_id, "finance_customers", [
      %{
        id: dump_uuid!(id),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: "cust-#{System.unique_integer([:positive])}",
        name: name,
        tax_exempt_status: "none",
        metadata: %{},
        inserted_at: now_ts(),
        updated_at: now_ts()
      }
    ])

    id
  end

  defp insert_payment!(tenant_id, opts) do
    customer_id = Keyword.get(opts, :customer_id)

    TenantRecords.insert_all(tenant_id, "finance_payments", [
      %{
        id: dump_uuid!(Ecto.UUID.generate()),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: "pay-#{System.unique_integer([:positive])}",
        amount: Decimal.new(Keyword.fetch!(opts, :amount)),
        currency: "USD",
        status: Keyword.get(opts, :status, "completed"),
        customer_id: customer_id && dump_uuid!(customer_id),
        occurred_at: Keyword.get(opts, :occurred_at, now_ts()),
        inserted_at: now_ts(),
        updated_at: now_ts()
      }
    ])

    :ok
  end

  defp insert_bank_account!(tenant_id, name) do
    id = Ecto.UUID.generate()

    TenantRecords.insert_all(tenant_id, "finance_bank_accounts", [
      %{
        id: dump_uuid!(id),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: "acc-#{System.unique_integer([:positive])}",
        institution_name: "Test Bank",
        name: name,
        account_type: "checking",
        currency: "USD",
        inserted_at: now_ts(),
        updated_at: now_ts()
      }
    ])

    id
  end

  defp insert_bank_transaction!(tenant_id, bank_account_id, opts) do
    expense_account_id = Keyword.get(opts, :expense_account_id)

    TenantRecords.insert_all(tenant_id, "finance_bank_transactions", [
      %{
        id: dump_uuid!(Ecto.UUID.generate()),
        tenant_id: dump_uuid!(tenant_id),
        bank_account_id: dump_uuid!(bank_account_id),
        source_system: "test",
        source_id: "txn-#{System.unique_integer([:positive])}",
        amount: Decimal.new(Keyword.get(opts, :amount, "-25.00")),
        currency: "USD",
        posted_at: Keyword.get(opts, :posted_at, now_ts()),
        description: Keyword.get(opts, :description, "Test Transaction"),
        transaction_type: Keyword.get(opts, :transaction_type, "other"),
        status: Keyword.get(opts, :status, "pending"),
        expense_account_id: expense_account_id && dump_uuid!(expense_account_id),
        metadata: %{},
        inserted_at: now_ts(),
        updated_at: now_ts()
      }
    ])

    :ok
  end

  defp insert_connection!(tenant_id, connector, label, opts \\ []) do
    Backfill.Resources.TenantConnection
    |> Ash.Changeset.for_create(:create, %{
      connector: connector,
      connection_id:
        Keyword.get(opts, :connection_id, "conn_#{System.unique_integer([:positive])}"),
      label: label
    })
    |> Ash.create!(tenant: tenant_id)
  end

  defp insert_native_import!(connection, status, opts \\ []) do
    job =
      Import.create_import_job!(
        %{
          connector: connection.connector,
          connection_id: connection.connection_id,
          stream: "bank_transactions",
          status: status,
          config: %{
            "source" => Keyword.get(opts, :source, "native_connector"),
            "nativeConnectionId" => Keyword.get(opts, :native_connection_id, connection.id)
          }
        },
        tenant: connection.tenant_id,
        authorize?: false
      )

    if completed_at = Keyword.get(opts, :completed_at) do
      Repo.with_tenant(connection.tenant_id, fn ->
        {1, _} =
          Repo.update_all(from(row in ImportJob, where: row.id == ^job.id),
            set: [completed_at: completed_at]
          )
      end)
    end

    job
  end

  defp set_connection_health!(connection, updates) do
    sets =
      Enum.map(updates, fn
        {:health_status, value} -> {:health_status, value}
        {:last_success_at, value} -> {:last_success_at, value}
        {:inserted_at, value} -> {:inserted_at, value}
      end)

    Repo.with_tenant(connection.tenant_id, fn ->
      {1, _} =
        Repo.update_all(from(tc in TenantConnection, where: tc.id == ^connection.id), set: sets)
    end)

    :ok
  end

  defp create_dashboard_invoice!(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      source_system: "test",
      source_id: "inv_#{System.unique_integer([:positive])}",
      document_type: "finance.invoice",
      document_number: "INV-#{System.unique_integer([:positive])}",
      currency: "USD",
      total_amount: Decimal.new("500.00"),
      approval_status: :approved,
      payment_status: :unpaid,
      document_date: Date.utc_today(),
      effective_date: Date.utc_today(),
      recorded_at: DateTime.utc_now()
    }

    Invoice
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(tenant: tenant.id)
  end

  defp create_dashboard_invoice_version!(tenant, invoice, due_date) do
    due_at = "#{Date.to_iso8601(due_date)}T00:00:00Z"
    issued_at = "#{Date.to_iso8601(invoice.document_date || Date.utc_today())}T00:00:00Z"
    total_amount = Decimal.to_string(invoice.total_amount)

    payload = %{
      "currency" => invoice.currency,
      "total_amount" => total_amount,
      "status" => "approved",
      "issued_at" => issued_at,
      "due_at" => due_at
    }

    payload_hash =
      :crypto.hash(
        :sha256,
        "#{invoice.id}-#{due_at}-#{System.unique_integer([:positive])}"
      )
      |> Base.encode16(case: :lower)

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create_from_canonical,
      %{
        tenant_id: tenant.id,
        document_id: invoice.id,
        document_type: invoice.document_type,
        canonical: payload,
        payload_map: payload,
        payload_hash: payload_hash
      },
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end
end

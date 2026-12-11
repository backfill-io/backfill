# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Queries.AccountBalanceTest do
  use Backfill.DataCase, async: false

  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.JournalEntryReversal
  alias Backfill.Ledger.Queries.AccountBalance
  alias Backfill.TenantsFixtures

  setup do
    tenant =
      TenantsFixtures.tenant_fixture(%{
        id: Ecto.UUID.generate(),
        name: "Account Balance Test Tenant",
        slug: "ab-test-#{System.unique_integer([:positive])}"
      })

    # Create test accounts
    cash =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "cash",
          code: "1000",
          name: "Cash",
          type: "asset",
          active: true
        },
        tenant: tenant.id
      )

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

    expense =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: "expense",
          code: "5000",
          name: "Rent Expense",
          type: "expense",
          active: true
        },
        tenant: tenant.id
      )

    %{tenant: tenant, cash_id: cash.id, revenue_id: revenue.id, expense_id: expense.id}
  end

  test "unresolved currency blocks only the affected account in the register", ctx do
    Ledger.create_journal_entry!(
      %{
        tenant_id: ctx.tenant.id,
        entry_date: ~D[2025-01-12],
        status: :posted,
        currency: "EUR",
        lines: [
          %{line_number: 1, account_id: ctx.expense_id, debit_amount: 10},
          %{line_number: 2, account_id: ctx.revenue_id, credit_amount: 10}
        ]
      },
      tenant: ctx.tenant.id
    )

    for read <- [
          &AccountBalance.balance_as_of_by_id(ctx.tenant.id, &1, ~D[2025-01-31]),
          &AccountBalance.transactions_by_id(ctx.tenant.id, &1, ~D[2025-01-01], ~D[2025-01-31]),
          &AccountBalance.period_activity_by_id(ctx.tenant.id, &1, ~D[2025-01-01], ~D[2025-01-31])
        ] do
      assert %{account_id: id} = read.(ctx.cash_id)
      assert id == ctx.cash_id
      assert_raise Backfill.Ledger.UnresolvedCurrencyError, fn -> read.(ctx.revenue_id) end
    end
  end

  test "batch balances use functional amounts and distinguish missing valuation from no activity",
       ctx do
    tenant_id = ctx.tenant.id
    accounts = Ledger.list_canonical_accounts!(tenant: tenant_id)
    date = ~D[2025-01-31]

    Ledger.create_journal_entry!(
      %{
        tenant_id: tenant_id,
        entry_date: date,
        status: :posted,
        currency: "EUR",
        functional_currency: "USD",
        currency_schema_version: 1,
        currency_conversion_status: :complete,
        lines: [
          %{
            line_number: 1,
            account_id: ctx.cash_id,
            debit_amount: 10,
            functional_currency: "USD",
            functional_debit_amount: 12
          },
          %{
            line_number: 2,
            account_id: ctx.revenue_id,
            credit_amount: 10,
            functional_currency: "USD"
          }
        ]
      },
      tenant: tenant_id
    )

    balances = AccountBalance.balances_as_of(tenant_id, accounts, date)
    assert Decimal.eq?(Map.fetch!(balances, ctx.cash_id), 12)
    assert Map.fetch!(balances, ctx.revenue_id) == nil
    refute Map.has_key?(balances, ctx.expense_id)

    assert AccountBalance.balances_as_of(TenantsFixtures.tenant_fixture().id, accounts, date) ==
             %{}
  end

  describe "balance_as_of/4" do
    test "returns zero balance when no transactions", %{tenant: tenant, cash_id: cash_id} do
      result = AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-12-31])

      assert result.account_code == "1000"
      assert result.account_name == "Cash"
      assert result.account_type == "asset"
      assert Decimal.equal?(result.balance, Decimal.new(0))
      assert result.as_of_date == ~D[2025-12-31]
    end

    test "calculates asset balance correctly (debit - credit)", %{
      tenant: tenant,
      cash_id: cash_id
    } do
      # Debit 1000
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Credit 300
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-20],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "5000",
              debit_amount: Decimal.new("300.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "1000",
              credit_amount: Decimal.new("300.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result = AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-12-31])

      assert Decimal.equal?(result.balance, Decimal.new("700.00"))
      assert Decimal.equal?(result.debit_total, Decimal.new("1000.00"))
      assert Decimal.equal?(result.credit_total, Decimal.new("300.00"))
    end

    test "calculates revenue balance correctly (credit - debit)", %{
      tenant: tenant,
      revenue_id: revenue_id
    } do
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result = AccountBalance.balance_as_of(tenant.id, revenue_id, ~D[2025-12-31])

      assert Decimal.equal?(result.balance, Decimal.new("500.00"))
    end

    test "respects as_of_date cutoff", %{tenant: tenant, cash_id: cash_id} do
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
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

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-03-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # As of Jan 31, only first entry counts
      result = AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-01-31])
      assert Decimal.equal?(result.balance, Decimal.new("100.00"))

      # As of Dec 31, both entries count
      result = AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-12-31])
      assert Decimal.equal?(result.balance, Decimal.new("300.00"))
    end

    test "excludes draft entries by default", %{tenant: tenant, cash_id: cash_id} do
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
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

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-20],
          status: :draft,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("999.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("999.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result = AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-12-31])
      assert Decimal.equal?(result.balance, Decimal.new("100.00"))
    end
  end

  describe "transactions/5" do
    test "returns empty list when no transactions", %{tenant: tenant, cash_id: cash_id} do
      result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      assert result.account_code == "1000"
      assert result.transactions == []
      assert Decimal.equal?(result.opening_balance, Decimal.new(0))
      assert Decimal.equal?(result.closing_balance, Decimal.new(0))
      assert result.total_count == 0
    end

    test "returns transactions with running balances", %{tenant: tenant, cash_id: cash_id} do
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-20],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "5000",
              debit_amount: Decimal.new("300.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "1000",
              credit_amount: Decimal.new("300.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      assert length(result.transactions) == 2
      assert result.total_count == 2

      [first, second] = result.transactions
      assert Decimal.equal?(first.debit_amount, Decimal.new("1000.00"))
      assert Decimal.equal?(first.running_balance, Decimal.new("1000.00"))

      assert Decimal.equal?(second.credit_amount, Decimal.new("300.00"))
      assert Decimal.equal?(second.running_balance, Decimal.new("700.00"))

      assert Decimal.equal?(result.closing_balance, Decimal.new("700.00"))
    end

    test "calculates opening balance from prior period", %{tenant: tenant, cash_id: cash_id} do
      # Prior period entry
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2024-12-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Current period entry
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-01-31]
        )

      assert Decimal.equal?(result.opening_balance, Decimal.new("500.00"))
      assert length(result.transactions) == 1
      assert Decimal.equal?(result.closing_balance, Decimal.new("700.00"))

      [txn] = result.transactions
      assert Decimal.equal?(txn.running_balance, Decimal.new("700.00"))
    end

    test "filters before paging while retaining posted balances across hidden rows", ctx do
      opts = [tenant: ctx.tenant.id]

      deposit = fn day, status, amount ->
        Ledger.create_journal_entry!(
          %{
            tenant_id: ctx.tenant.id,
            entry_date: Date.new!(2025, 1, day),
            status: status,
            lines: [
              %{line_number: 1, account_id: ctx.cash_id, debit_amount: amount},
              %{line_number: 2, account_id: ctx.revenue_id, credit_amount: amount}
            ]
          },
          opts
        )
      end

      deposit.(1, :posted, 10)
      first_draft = deposit.(2, :draft, 99)
      original = deposit.(3, :posted, 20)
      second_draft = deposit.(4, :draft, 88)

      reversal =
        original
        |> Ash.load!(:lines, opts)
        |> JournalEntryReversal.build_reversal_attrs(ctx.tenant.id,
          entry_date: ~D[2025-01-05]
        )
        |> Ledger.create_journal_entry!(opts)

      Ledger.mark_reversed_journal_entry!(original, opts)

      read = fn filter, page, order ->
        AccountBalance.transactions_by_id(
          ctx.tenant.id,
          ctx.cash_id,
          ~D[2025-01-01],
          ~D[2025-01-31],
          status_filter: filter,
          page_size: 1,
          page: page,
          sort_order: order
        )
      end

      for {filter, page, order, entry, running} <- [
            {"draft", 1, :asc, first_draft, 10},
            {"draft", 1, :desc, second_draft, 30},
            {"reversed", 1, :asc, original, 30},
            {"reversed", 2, :asc, reversal, 10}
          ] do
        assert %{transactions: [row], total_count: 2, total_pages: 2} =
                 result = read.(filter, page, order)

        assert row.entry_id == entry.id
        assert Decimal.equal?(row.running_balance, running)
        assert Decimal.equal?(result.closing_balance, 10)
      end

      assert read.("posted", 1, :asc).total_count == 1
      assert read.("", 1, :asc).total_count == 5
    end

    test "a filtered page past the end still counts each matching account line", ctx do
      Ledger.create_journal_entry!(
        %{
          tenant_id: ctx.tenant.id,
          entry_date: ~D[2025-01-15],
          status: :draft,
          lines: [
            %{line_number: 1, account_id: ctx.cash_id, debit_amount: 15},
            %{line_number: 2, account_id: ctx.cash_id, debit_amount: 35},
            %{line_number: 3, account_id: ctx.revenue_id, credit_amount: 50}
          ]
        },
        tenant: ctx.tenant.id
      )

      assert %{transactions: [], total_count: 2, total_pages: 2} =
               AccountBalance.transactions_by_id(
                 ctx.tenant.id,
                 ctx.cash_id,
                 ~D[2025-01-01],
                 ~D[2025-01-31],
                 status_filter: "draft",
                 page_size: 1,
                 page: 3
               )
    end

    test "supports pagination", %{tenant: tenant, cash_id: cash_id} do
      # Create 5 entries
      for i <- 1..5 do
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: Date.new!(2025, 1, i * 5),
            status: :posted,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_code: "1000",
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
      end

      # Page 1 with page_size 2
      page1 =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          page: 1,
          page_size: 2
        )

      assert length(page1.transactions) == 2
      assert page1.total_count == 5
      assert page1.page == 1
      assert page1.total_pages == 3

      # Running balances on page 1
      [t1, t2] = page1.transactions
      assert Decimal.equal?(t1.running_balance, Decimal.new("100.00"))
      assert Decimal.equal?(t2.running_balance, Decimal.new("200.00"))

      # Page 2
      page2 =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          page: 2,
          page_size: 2
        )

      assert length(page2.transactions) == 2
      assert page2.page == 2

      # Running balances on page 2 should continue from page 1
      [t3, t4] = page2.transactions
      assert Decimal.equal?(t3.running_balance, Decimal.new("300.00"))
      assert Decimal.equal?(t4.running_balance, Decimal.new("400.00"))

      # Page 3 (partial)
      page3 =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          page: 3,
          page_size: 2
        )

      assert length(page3.transactions) == 1

      [t5] = page3.transactions
      assert Decimal.equal?(t5.running_balance, Decimal.new("500.00"))
    end

    test "orders transactions by date then inserted_at", %{tenant: tenant, cash_id: cash_id} do
      # Create two entries on the same date
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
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

      :timer.sleep(10)

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      [first, second] = result.transactions
      assert Decimal.equal?(first.debit_amount, Decimal.new("100.00"))
      assert Decimal.equal?(second.debit_amount, Decimal.new("200.00"))
    end
  end

  describe "period_activity/5" do
    test "returns zero activity when no transactions", %{tenant: tenant, cash_id: cash_id} do
      result =
        AccountBalance.period_activity(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      assert result.account_code == "1000"
      assert Decimal.equal?(result.debit_total, Decimal.new(0))
      assert Decimal.equal?(result.credit_total, Decimal.new(0))
      assert Decimal.equal?(result.net_change, Decimal.new(0))
      assert result.transaction_count == 0
    end

    test "calculates period activity correctly", %{tenant: tenant, cash_id: cash_id} do
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-20],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "5000",
              debit_amount: Decimal.new("300.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "1000",
              credit_amount: Decimal.new("300.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result =
        AccountBalance.period_activity(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-01-31]
        )

      assert Decimal.equal?(result.debit_total, Decimal.new("1000.00"))
      assert Decimal.equal?(result.credit_total, Decimal.new("300.00"))
      assert Decimal.equal?(result.net_change, Decimal.new("700.00"))
      assert result.transaction_count == 2
    end

    test "only includes transactions within date range", %{tenant: tenant, cash_id: cash_id} do
      # Before range
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2024-12-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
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

      # In range
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # After range
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-03-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      result =
        AccountBalance.period_activity(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-01-31]
        )

      assert Decimal.equal?(result.debit_total, Decimal.new("500.00"))
      assert result.transaction_count == 1
    end
  end

  describe "ID-based account references" do
    test "queries accounts without account codes by account_id", %{tenant: tenant} do
      cash =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "csv_upload",
            source_id: "no-code-cash",
            name: "No-Code Cash",
            type: "asset",
            active: true
          },
          tenant: tenant.id
        )

      revenue =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "csv_upload",
            source_id: "no-code-revenue",
            name: "No-Code Revenue",
            type: "revenue",
            active: true
          },
          tenant: tenant.id
        )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_id: cash.id,
              debit_amount: Decimal.new("125.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_id: revenue.id,
              credit_amount: Decimal.new("125.00")
            }
          ]
        },
        tenant: tenant.id
      )

      balance = AccountBalance.balance_as_of_by_id(tenant.id, cash.id, ~D[2025-12-31])

      activity =
        AccountBalance.period_activity_by_id(tenant.id, cash.id, ~D[2025-01-01], ~D[2025-12-31])

      transactions =
        AccountBalance.transactions_by_id(tenant.id, cash.id, ~D[2025-01-01], ~D[2025-12-31])

      assert balance.account_id == cash.id
      assert balance.account_code == nil
      assert Decimal.equal?(balance.balance, Decimal.new("125.00"))

      assert activity.account_id == cash.id
      assert activity.account_code == nil
      assert Decimal.equal?(activity.net_change, Decimal.new("125.00"))
      assert activity.transaction_count == 1

      assert transactions.account_id == cash.id
      assert transactions.account_code == nil
      assert length(transactions.transactions) == 1
      assert Decimal.equal?(transactions.closing_balance, Decimal.new("125.00"))
    end

    test "uses account_id when line account_code snapshots are stale", %{tenant: tenant} do
      cash =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "current-code-cash",
            code: "CASH-CURRENT",
            name: "Current Code Cash",
            type: "asset",
            active: true
          },
          tenant: tenant.id
        )

      revenue =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tenant.id,
            source_system: "manual",
            source_id: "current-code-revenue",
            code: "REV-CURRENT",
            name: "Current Code Revenue",
            type: "revenue",
            active: true
          },
          tenant: tenant.id
        )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_id: cash.id,
              account_code: "CASH-OLD",
              debit_amount: Decimal.new("50.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_id: revenue.id,
              account_code: "REV-OLD",
              credit_amount: Decimal.new("50.00")
            }
          ]
        },
        tenant: tenant.id
      )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-20],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_id: cash.id,
              account_code: "CASH-STALE",
              debit_amount: Decimal.new("75.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_id: revenue.id,
              account_code: "REV-STALE",
              credit_amount: Decimal.new("75.00")
            }
          ]
        },
        tenant: tenant.id
      )

      balance = AccountBalance.balance_as_of_by_id(tenant.id, cash.id, ~D[2025-12-31])

      transactions =
        AccountBalance.transactions_by_id(tenant.id, cash.id, ~D[2025-01-01], ~D[2025-12-31])

      assert balance.account_id == cash.id
      assert balance.account_code == "CASH-CURRENT"
      assert Decimal.equal?(balance.balance, Decimal.new("125.00"))

      assert transactions.account_id == cash.id
      assert transactions.account_code == "CASH-CURRENT"
      assert length(transactions.transactions) == 2
      assert Decimal.equal?(transactions.closing_balance, Decimal.new("125.00"))
    end
  end

  describe "balance invariants" do
    test "closing_balance equals last transaction running_balance on single page", %{
      tenant: tenant,
      cash_id: cash_id
    } do
      for i <- 1..4 do
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: Date.new!(2025, 1, i * 5),
            status: :posted,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_code: "1000",
                debit_amount: Decimal.new("#{i * 100}.00")
              },
              %{
                tenant_id: tenant.id,
                line_number: 2,
                account_code: "4000",
                credit_amount: Decimal.new("#{i * 100}.00")
              }
            ]
          },
          tenant: tenant.id
        )
      end

      result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          page_size: 50
        )

      assert length(result.transactions) == 4
      last_txn = List.last(result.transactions)

      assert Decimal.equal?(result.closing_balance, last_txn.running_balance),
             "closing_balance (#{result.closing_balance}) != last running_balance (#{last_txn.running_balance})"
    end

    test "closing_balance equals balance_as_of at end_date", %{tenant: tenant, cash_id: cash_id} do
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-03-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("750.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("750.00")
            }
          ]
        },
        tenant: tenant.id
      )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-06-20],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "5000",
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "1000",
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      balance_result =
        AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-12-31])

      txn_result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      assert Decimal.equal?(balance_result.balance, txn_result.closing_balance),
             "balance_as_of (#{balance_result.balance}) != transactions closing (#{txn_result.closing_balance})"
    end

    test "opening_balance + net_change equals closing_balance", %{
      tenant: tenant,
      cash_id: cash_id
    } do
      # Prior period
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2024-11-01],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Current period entries
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-02-10],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-04-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "5000",
              debit_amount: Decimal.new("300.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "1000",
              credit_amount: Decimal.new("300.00")
            }
          ]
        },
        tenant: tenant.id
      )

      txn_result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      activity =
        AccountBalance.period_activity(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      expected_closing = Decimal.add(txn_result.opening_balance, activity.net_change)

      assert Decimal.equal?(expected_closing, txn_result.closing_balance),
             "opening (#{txn_result.opening_balance}) + net_change (#{activity.net_change}) = #{expected_closing} != closing (#{txn_result.closing_balance})"
    end
  end

  describe "reversed entries in balances" do
    test "reversed and reversal entries net to zero", %{tenant: tenant, cash_id: cash_id} do
      # Original posted entry: debit Cash 500, credit Revenue 500
      original =
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: ~D[2025-01-15],
            entry_number: "JE-001",
            status: :posted,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_code: "1000",
                debit_amount: Decimal.new("500.00")
              },
              %{
                tenant_id: tenant.id,
                line_number: 2,
                account_code: "4000",
                credit_amount: Decimal.new("500.00")
              }
            ]
          },
          tenant: tenant.id
        )

      # Post a reversal: credit Cash 500, debit Revenue 500
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-20],
          entry_number: "REV-JE-001",
          status: :posted,
          reverses_entry_id: original.id,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              credit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              debit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Mark original as reversed
      original
      |> Ash.Changeset.for_update(:mark_reversed, %{}, tenant: tenant.id)
      |> Ash.update!()

      # Balance is zero because the posted reversal offsets the original.
      result = AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-12-31])
      assert Decimal.equal?(result.balance, Decimal.new("0.00"))

      # Transactions show the original effect and its later offset.
      txn_result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      assert length(txn_result.transactions) == 2
      assert Decimal.equal?(txn_result.closing_balance, Decimal.new("0.00"))

      [first, second] = txn_result.transactions
      assert Decimal.equal?(first.running_balance, Decimal.new("500.00"))
      assert Decimal.equal?(second.running_balance, Decimal.new("0.00"))
    end

    test "reversed entry with other transactions preserves correct balance", %{
      tenant: tenant,
      cash_id: cash_id
    } do
      # Entry 1: debit Cash 1000
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-10],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Entry 2: debit Cash 500 (will be reversed)
      entry2 =
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: ~D[2025-01-15],
            entry_number: "JE-002",
            status: :posted,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_code: "1000",
                debit_amount: Decimal.new("500.00")
              },
              %{
                tenant_id: tenant.id,
                line_number: 2,
                account_code: "4000",
                credit_amount: Decimal.new("500.00")
              }
            ]
          },
          tenant: tenant.id
        )

      # Entry 3: debit Cash 200
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-20],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Reverse entry 2
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-25],
          entry_number: "REV-JE-002",
          status: :posted,
          reverses_entry_id: entry2.id,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              credit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              debit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      entry2
      |> Ash.Changeset.for_update(:mark_reversed, %{}, tenant: tenant.id)
      |> Ash.update!()

      # Net: 1000 + 500 + 200 - 500 = 1200.
      result = AccountBalance.balance_as_of(tenant.id, cash_id, ~D[2025-12-31])
      assert Decimal.equal?(result.balance, Decimal.new("1200.00"))

      txn_result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31]
        )

      # All 4 entries shown for display
      assert length(txn_result.transactions) == 4
      assert Decimal.equal?(txn_result.closing_balance, Decimal.new("1200.00"))

      [t1, t2, t3, t4] = txn_result.transactions
      assert Decimal.equal?(t1.running_balance, Decimal.new("1000.00"))
      assert Decimal.equal?(t2.running_balance, Decimal.new("1500.00"))
      assert Decimal.equal?(t3.running_balance, Decimal.new("1700.00"))
      assert Decimal.equal?(t4.running_balance, Decimal.new("1200.00"))

      assert Decimal.equal?(txn_result.closing_balance, t4.running_balance)
    end
  end

  describe "descending sort" do
    test "desc sort returns transactions newest-first with correct running balances", %{
      tenant: tenant,
      cash_id: cash_id
    } do
      for i <- 1..3 do
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: Date.new!(2025, 1, i * 10),
            status: :posted,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_code: "1000",
                debit_amount: Decimal.new("#{i * 100}.00")
              },
              %{
                tenant_id: tenant.id,
                line_number: 2,
                account_code: "4000",
                credit_amount: Decimal.new("#{i * 100}.00")
              }
            ]
          },
          tenant: tenant.id
        )
      end

      asc_result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          sort_order: :asc
        )

      desc_result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          sort_order: :desc
        )

      # Same closing balance regardless of sort
      assert Decimal.equal?(asc_result.closing_balance, desc_result.closing_balance)

      # Same opening balance
      assert Decimal.equal?(asc_result.opening_balance, desc_result.opening_balance)

      # Desc first row = asc last row (most recent transaction)
      assert Decimal.equal?(
               hd(desc_result.transactions).running_balance,
               List.last(asc_result.transactions).running_balance
             )

      # Desc shows newest first
      dates = Enum.map(desc_result.transactions, & &1.entry_date)
      assert dates == Enum.sort(dates, {:desc, Date})
    end

    test "desc sort pagination: page 1 shows most recent transactions", %{
      tenant: tenant,
      cash_id: cash_id
    } do
      for i <- 1..5 do
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: Date.new!(2025, 1, i * 5),
            status: :posted,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_code: "1000",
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
      end

      # Page 1 desc (page_size 2) should get the 2 most recent transactions
      page1_desc =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          page: 1,
          page_size: 2,
          sort_order: :desc
        )

      assert length(page1_desc.transactions) == 2

      # Most recent entries: Jan 25 (500 balance) and Jan 20 (400 balance)
      [newest, second] = page1_desc.transactions
      assert Decimal.equal?(newest.running_balance, Decimal.new("500.00"))
      assert Decimal.equal?(second.running_balance, Decimal.new("400.00"))
      assert newest.entry_date == ~D[2025-01-25]
      assert second.entry_date == ~D[2025-01-20]

      # Page 2 desc should get the next 2
      page2_desc =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          page: 2,
          page_size: 2,
          sort_order: :desc
        )

      [third, fourth] = page2_desc.transactions
      assert Decimal.equal?(third.running_balance, Decimal.new("300.00"))
      assert Decimal.equal?(fourth.running_balance, Decimal.new("200.00"))

      # Page 3 desc (last page, 1 item)
      page3_desc =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          page: 3,
          page_size: 2,
          sort_order: :desc
        )

      [oldest] = page3_desc.transactions
      assert Decimal.equal?(oldest.running_balance, Decimal.new("100.00"))

      # Closing balance should be consistent across all pages
      assert Decimal.equal?(page1_desc.closing_balance, Decimal.new("500.00"))
      assert Decimal.equal?(page2_desc.closing_balance, Decimal.new("500.00"))
      assert Decimal.equal?(page3_desc.closing_balance, Decimal.new("500.00"))
    end

    test "desc sort closing_balance equals last chronological running_balance", %{
      tenant: tenant,
      cash_id: cash_id
    } do
      for i <- 1..3 do
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: Date.new!(2025, 1, i * 10),
            status: :posted,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_code: "1000",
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
      end

      desc_result =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-12-31],
          sort_order: :desc
        )

      # In desc order, the first transaction is the most recent (highest running balance)
      first_txn = hd(desc_result.transactions)

      assert Decimal.equal?(desc_result.closing_balance, first_txn.running_balance),
             "closing (#{desc_result.closing_balance}) != most recent running_balance (#{first_txn.running_balance})"
    end
  end

  describe "cross-period consistency" do
    test "adjacent date ranges produce consistent balances", %{tenant: tenant, cash_id: cash_id} do
      # Create entries across multiple months
      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-01-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("1000.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("1000.00")
            }
          ]
        },
        tenant: tenant.id
      )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-02-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "1000",
              debit_amount: Decimal.new("500.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "4000",
              credit_amount: Decimal.new("500.00")
            }
          ]
        },
        tenant: tenant.id
      )

      Ledger.create_journal_entry!(
        %{
          tenant_id: tenant.id,
          entry_date: ~D[2025-03-15],
          status: :posted,
          lines: [
            %{
              tenant_id: tenant.id,
              line_number: 1,
              account_code: "5000",
              debit_amount: Decimal.new("200.00")
            },
            %{
              tenant_id: tenant.id,
              line_number: 2,
              account_code: "1000",
              credit_amount: Decimal.new("200.00")
            }
          ]
        },
        tenant: tenant.id
      )

      # Q1 period
      q1 =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-03-31]
        )

      # Jan period
      jan =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-01-01],
          ~D[2025-01-31]
        )

      # Feb period - its opening should == Jan's closing
      feb =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-02-01],
          ~D[2025-02-28]
        )

      assert Decimal.equal?(jan.closing_balance, feb.opening_balance),
             "Jan closing (#{jan.closing_balance}) != Feb opening (#{feb.opening_balance})"

      # Mar period - its opening should == Feb's closing
      mar =
        AccountBalance.transactions(
          tenant.id,
          cash_id,
          ~D[2025-03-01],
          ~D[2025-03-31]
        )

      assert Decimal.equal?(feb.closing_balance, mar.opening_balance),
             "Feb closing (#{feb.closing_balance}) != Mar opening (#{mar.opening_balance})"

      # Q1 closing should == Mar closing
      assert Decimal.equal?(q1.closing_balance, mar.closing_balance),
             "Q1 closing (#{q1.closing_balance}) != Mar closing (#{mar.closing_balance})"

      # Q1 opening should == Jan opening
      assert Decimal.equal?(q1.opening_balance, jan.opening_balance)
    end
  end
end

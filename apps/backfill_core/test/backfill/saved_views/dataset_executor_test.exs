# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetExecutorTest do
  use Backfill.DataCase

  alias Backfill.Domains.{Banking, Finance, Ledger, Procurement}
  alias Backfill.Inbound.Finance.PaymentReactor
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.Finance.{BankTransfer, Invoice}
  alias Backfill.SavedViews.DatasetExecutor
  alias Backfill.SavedViewsFixtures

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures

  describe "execute/3" do
    test "returns unsupported scope error for unknown scopes" do
      tenant = tenant_fixture()

      assert {:error, :unsupported_scope} =
               DatasetExecutor.execute(%{scope: :unknown, filters: %{}}, tenant.id,
                 limit: 10,
                 offset: 0
               )
    end

    test "canonical documents combine subtype searches with inclusive accounting dates" do
      tenant = tenant_fixture()
      document_id = Ecto.UUID.generate()
      type = "finance.invoice"

      {:ok, _} =
        create_version_from_payload(tenant.id, document_id, type, %{
          "currency" => "USD",
          "total_amount" => Decimal.new("100"),
          "status" => "approved"
        })

      filters = %{
        "doc_type" => type,
        "search" => "APPROVED",
        "date_from" => "2026-04-20",
        "date_to" => "2026-04-20"
      }

      view = %{scope: :documents, filters: filters}

      for search <- ["APPROVED", "invoice", ""] do
        selected = %{view | filters: Map.put(filters, "search", search)}

        assert {:ok, %{rows: [%{document_id: ^document_id}]}} =
                 DatasetExecutor.execute(selected, tenant.id)
      end

      for override <- [
            %{"search" => "rejected"},
            %{"date_to" => "2026-04-19"},
            %{"subtype_filter" => "draft"}
          ] do
        excluded = %{view | filters: Map.merge(filters, override)}
        assert {:ok, %{rows: []}} = DatasetExecutor.execute(excluded, tenant.id)
      end
    end

    test "ledger entry datasets expose currency-safe totals and filter dimensions" do
      tenant = tenant_fixture(%{with_default_chart: true, functional_currency: "USD"})
      Repo.put_tenant(tenant.id)
      accounts = Ledger.list_canonical_accounts!(tenant: tenant.id)
      cash = Enum.find(accounts, &(&1.code == "1000"))
      revenue = Enum.find(accounts, &(&1.code == "4000"))

      entry =
        Ledger.create_journal_entry!(
          %{
            tenant_id: tenant.id,
            entry_date: ~D[2026-07-10],
            memo: "Mixed-currency dataset entry",
            status: :posted,
            currency: "EUR",
            primary_transaction_currency: "EUR",
            functional_currency: "USD",
            currency_conversion_status: :complete,
            lines: [
              %{
                tenant_id: tenant.id,
                line_number: 1,
                account_id: cash.id,
                debit_amount: Decimal.new("100.00"),
                transaction_currency: "EUR",
                transaction_debit_amount: Decimal.new("100.00"),
                functional_currency: "USD",
                functional_debit_amount: Decimal.new("120.00")
              },
              %{
                tenant_id: tenant.id,
                line_number: 2,
                account_id: revenue.id,
                credit_amount: Decimal.new("80.00"),
                transaction_currency: "GBP",
                transaction_credit_amount: Decimal.new("80.00"),
                functional_currency: "USD",
                functional_credit_amount: Decimal.new("120.00")
              }
            ]
          },
          tenant: tenant.id
        )

      view = %{scope: :ledger_entries, filters: %{"transaction_currency" => "gbp"}}

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row.id == entry.id
      assert row.primary_transaction_currency == "EUR"
      assert row.transaction_currencies == ["EUR", "GBP"]
      assert row.functional_currency == "USD"
      assert row.functional_total_debits == "120.00"
      assert row.functional_total_credits == "120.00"
      assert row.currency_conversion_status == "complete"
      assert row.total_debits == "100.00"
      assert row.total_credits == "80.00"

      assert {:ok, %{rows: [], total_count: 0}} =
               DatasetExecutor.execute(
                 %{view | filters: %{"transaction_currency" => "", "currency_filter" => "JPY"}},
                 tenant.id,
                 limit: 10,
                 offset: 0
               )

      csv = DatasetExecutor.to_csv(:ledger_entries, [row])
      assert csv =~ "EUR|GBP"
      assert csv =~ "functional_total_debits"
    end

    test "executes invoice saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_id" => "cust-dataset-1",
              "source_system" => "api",
              "name" => "Dataset Customer",
              "currency" => "USD"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, invoice} =
        Ash.create(
          Invoice,
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "inv-dataset-1",
            document_type: "finance.invoice",
            document_number: "INV-DATASET-1",
            customer_id: customer.id,
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            approval_status: "approved",
            recorded_at: ~U[2026-04-01 12:00:00Z],
            document_date: ~D[2026-04-01],
            effective_date: ~D[2026-04-15]
          },
          action: :create,
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _version} =
        create_version_from_payload(tenant.id, invoice.id, "finance.invoice", %{
          "currency" => "USD",
          "total_amount" => Decimal.new("100.00"),
          "status" => "approved",
          "metadata" => %{
            "calculation" => %{
              "totals" => %{
                "subtotal" => "91.75",
                "tax" => "8.25",
                "discount" => "0.00",
                "total" => "100.00",
                "currency" => "USD"
              }
            }
          }
        })

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :invoices,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["id"] == invoice.id
      assert row["document_number"] == "INV-DATASET-1"
      assert row["customer"] == "Dataset Customer"
      assert row["document_date"] == "2026-04-01"
      assert row["due_date"] == "2026-04-15"
      assert row["total_amount"] == "100.00"
      assert row["tax_amount"] == "8.25"
      assert row["approval_status"] == "approved"
      assert row["source_system"] == "api"
    end

    test "executes quote saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_id" => "cust-quote-dataset-1",
              "source_system" => "api",
              "name" => "Quote Customer",
              "currency" => "USD"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _quote} =
        ingest_quote(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "quote-dataset-1",
            document_number: "QUO-001",
            customer_id: customer.id,
            customer_name: "Quote Customer",
            status: "open",
            currency: "USD",
            total_amount: Decimal.new("250.00"),
            issued_at: ~U[2026-04-10 12:00:00Z],
            expires_at: ~U[2026-04-25 12:00:00Z]
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :quotes,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["document_number"] == "QUO-001"
      assert row["customer"] == "Quote Customer"
      assert row["status"] == "open"
      assert row["approval_status"] == "approved"
      assert row["total_amount"] == "250.00"
      assert row["issued_at"] == "2026-04-10T12:00:00.000000Z"
    end

    test "executes purchase order saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, vendor} =
        Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "vendor-po-dataset-1",
            name: "PO Vendor"
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _po} =
        create_purchase_order(
          %{
            tenant_id: tenant.id,
            document_number: "PO-001",
            vendor_id: vendor.id,
            vendor_name: vendor.name,
            currency: "USD",
            total_amount: Decimal.new("420.00"),
            issued_at: ~U[2026-04-11 15:00:00Z],
            expected_date: ~D[2026-04-22]
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :purchase_orders,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["document_number"] == "PO-001"
      assert row["vendor"] == "PO Vendor"
      assert row["approval_status"] == "draft"
      assert row["total_amount"] == "420.00"
      assert row["expected_date"] == "2026-04-22"
    end

    test "filters vendor credits by the displayed status axis" do
      tenant = tenant_fixture()

      {:ok, vendor} =
        Ledger.create_canonical_vendor(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "vendor-credit-dataset-1",
            name: "Credit Vendor"
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _draft_credit} =
        create_vendor_credit(
          %{
            tenant_id: tenant.id,
            document_number: "VC-DRAFT-001",
            vendor_id: vendor.id,
            vendor_name: vendor.name,
            currency: "USD",
            total_amount: Decimal.new("500.00"),
            credit_date: ~D[2026-04-13]
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, approved_credit} =
        create_vendor_credit(
          %{
            tenant_id: tenant.id,
            document_number: "VC-PARTIAL-001",
            vendor_id: vendor.id,
            vendor_name: vendor.name,
            currency: "USD",
            total_amount: Decimal.new("500.00"),
            credit_date: ~D[2026-04-14]
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, approved_credit} =
        approved_credit
        |> Ash.Changeset.for_update(:update, %{approval_status: :approved})
        |> Ash.update(tenant: tenant.id, authorize?: false)

      {:ok, _partially_applied_credit} =
        approved_credit
        |> Ash.Changeset.for_update(:update_application_balance, %{
          amount_applied: Decimal.new("200.00")
        })
        |> Ash.update(tenant: tenant.id, authorize?: false)

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :vendor_credits,
          filters: %{"status" => "partially_applied"}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["document_number"] == "VC-PARTIAL-001"
      assert row["vendor"] == "Credit Vendor"
      assert row["status"] == "partially_applied"
      assert row["amount_remaining"] == "300.00"
    end

    test "executes refund receipt saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_id" => "cust-refund-dataset-1",
              "source_system" => "api",
              "name" => "Refund Customer",
              "currency" => "USD"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _receipt} =
        create_refund_receipt(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "refund-dataset-1",
            document_number: "RR-001",
            customer_id: customer.id,
            status: :succeeded,
            reason: "requested_by_customer",
            currency: "USD",
            total_amount: Decimal.new("50.00"),
            net_amount: Decimal.new("-47.50"),
            refund_date: ~U[2026-04-12 09:30:00Z]
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :refund_receipts,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["document_number"] == "RR-001"
      assert row["customer_name"] == "Refund Customer"
      assert row["status"] == "succeeded"
      assert row["reason"] == "requested_by_customer"
      assert row["net_amount"] == "-47.50"
      assert row["refund_date"] == "2026-04-12T09:30:00.000000Z"
    end

    test "executes credit memo saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_id" => "cust-credit-memo-dataset-1",
              "source_system" => "api",
              "name" => "Credit Memo Customer",
              "currency" => "USD"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, memo} =
        create_canonical_credit_memo(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "cm-dataset-1",
            document_number: "CM-DATASET-1",
            customer_id: customer.id,
            status: "open",
            currency: "USD",
            total_amount: Decimal.new("175.00"),
            issued_at: ~U[2026-04-03 12:00:00Z]
          },
          tenant: tenant.id,
          authorize?: false
        )

      Ash.update!(memo, %{amount_applied: Decimal.new("25.00")},
        action: :update_application_balance,
        tenant: tenant.id,
        authorize?: false
      )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :credit_memos,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["issued_at"] == "2026-04-03T12:00:00.000000Z"
      assert row["document_number"] == "CM-DATASET-1"
      assert row["customer"] == "Credit Memo Customer"
      assert row["amount_remaining"] == "150.00"
      assert row["total_amount"] == "175.00"
      assert row["status"] == "partially_applied"
      assert row["source_system"] == "api"
    end

    test "filters credit memos by the displayed status axis" do
      tenant = tenant_fixture()

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_id" => "cust-credit-memo-status-filter",
              "source_system" => "api",
              "name" => "Credit Memo Status Customer",
              "currency" => "USD"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _draft_memo} =
        create_canonical_credit_memo(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "cm-draft-filter",
            document_number: "CM-DRAFT-FILTER",
            customer_id: customer.id,
            status: "draft",
            currency: "USD",
            total_amount: Decimal.new("100.00"),
            issued_at: ~U[2026-04-04 12:00:00Z]
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _open_memo} =
        create_canonical_credit_memo(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "cm-open-filter",
            document_number: "CM-OPEN-FILTER",
            customer_id: customer.id,
            status: "open",
            currency: "USD",
            total_amount: Decimal.new("125.00"),
            issued_at: ~U[2026-04-05 12:00:00Z]
          },
          tenant: tenant.id,
          authorize?: false
        )

      open_view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :credit_memos,
          filters: %{"status" => "open"}
        })

      draft_view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :credit_memos,
          filters: %{"status" => "draft"}
        })

      assert {:ok, %{rows: [open_row], total_count: 1}} =
               DatasetExecutor.execute(open_view, tenant.id, limit: 10, offset: 0)

      assert open_row["document_number"] == "CM-OPEN-FILTER"
      assert open_row["status"] == "open"

      assert {:ok, %{rows: [draft_row], total_count: 1}} =
               DatasetExecutor.execute(draft_view, tenant.id, limit: 10, offset: 0)

      assert draft_row["document_number"] == "CM-DRAFT-FILTER"
      assert draft_row["status"] == "draft"
    end

    test "executes payment saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      connection =
        Ash.create!(
          Backfill.Resources.TenantConnection,
          %{
            connector: "test",
            connection_id: "payment_dataset_#{System.unique_integer([:positive])}",
            label: "Payment Dataset Connection",
            enabled: true,
            config: %{}
          },
          tenant: tenant.id
        )

      assert {:ok, %{document_id: payment_id}} =
               Reactor.run(PaymentReactor, %{
                 tenant: tenant,
                 payload: %{
                   "payment_id" => "PAY-DATASET-1",
                   "connection_id" => connection.id,
                   "amount" => "125.00",
                   "currency" => "USD",
                   "status" => "completed",
                   "payment_method" => "card",
                   "payment_method_details" => %{"type" => "card"},
                   "reference_number" => "REF-123",
                   "occurred_at" => ~U[2026-04-01 12:00:00Z]
                 }
               })

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :payments,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["payment_date"] == "2026-04-01T12:00:00Z"
      assert row["payment_number"] == "PAY-DATASET-1"
      assert row["payment_method"] == "card"
      assert row["payment_method_type"] == "credit_card"
      assert row["amount"] == "125"
      assert row["currency"] == "USD"
      assert row["status"] == "completed"
      assert row["source_system"] == "api"
      assert row["reference_number"] == "REF-123"

      assert payment_id
    end

    test "executes bill payment saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, _payment} =
        create_canonical_bill_payment(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "bp-dataset-1",
            payment_number: "PAY-BILL-1",
            vendor_id: "vend-dataset-1",
            bill_id: "bill-dataset-1",
            amount: Decimal.new("210.00"),
            currency: "USD",
            payment_date: ~D[2026-04-06],
            payment_method: "ach",
            payment_method_type: "ach",
            payment_method_details: %{"network" => "same_day"},
            approval_status: :approved,
            status: :completed
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :bill_payments,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["payment_date"] == "2026-04-06"
      assert row["payment_id"] == "bp-dataset-1"
      assert row["payment_number"] == "PAY-BILL-1"
      assert row["vendor"] == "vend-dataset-1"
      assert row["bill_id"] == "bill-dataset-1"
      assert row["payment_method_type"] == "ach"
      assert row["amount"] == "210.00"
      assert row["status"] == "completed"
      assert row["approval_status"] == "approved"
      assert row["source_system"] == "api"
    end

    test "executes transfer saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()
      {from_account, to_account} = account_pair(tenant)

      {:ok, _transfer} =
        Ash.create(
          BankTransfer,
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "bt-dataset-1",
            transfer_number: "TR-DATASET-1",
            amount: Decimal.new("275.00"),
            currency: "USD",
            transfer_date: ~D[2026-04-07],
            memo: "Dataset transfer",
            from_account_id: from_account.id,
            to_account_id: to_account.id,
            status: :approved
          },
          action: :ingest,
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :transfers,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["transfer_date"] == "2026-04-07"
      assert row["transfer_number"] == "TR-DATASET-1"
      assert row["transfer_id"] == "bt-dataset-1"
      assert row["from_account_id"] == from_account.id
      assert row["to_account_id"] == to_account.id
      assert row["amount"] == "275.00"
      assert row["status"] == "approved"
      assert row["source_system"] == "api"
    end

    test "executes deposit saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "acct-deposit-dataset-1",
            name: "Operating Cash",
            type: "asset"
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _deposit} =
        Banking.create_canonical_deposit(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "dep-dataset-1",
            document_number: "DEP-DATASET-1",
            currency: "USD",
            total_amount: Decimal.new("410.00"),
            deposit_date: ~D[2026-04-08],
            status: :deposited,
            deposit_to_account_id: account.id,
            line_count: 3
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :deposits,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["deposit_date"] == "2026-04-08"
      assert row["document_number"] == "DEP-DATASET-1"
      assert row["deposit_id"] == "dep-dataset-1"
      assert row["line_count"] == "3"
      assert row["total_amount"] == "410.00"
      assert row["status"] == "deposited"
      assert row["source_system"] == "api"
    end

    test "executes sales receipt saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, receipt} =
        create_sales_receipt(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "sr-dataset-1",
            document_type: "finance.sales_receipt.manual",
            document_number: "SR-DATASET-1",
            customer_id: Ecto.UUID.generate(),
            customer_name: nil,
            approval_status: :approved,
            currency: "USD",
            total_amount: Decimal.new("310.00"),
            amount: Decimal.new("310.00"),
            receipt_date: ~D[2026-04-06],
            description: nil,
            category: nil
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, _version} =
        create_version_from_payload(tenant.id, receipt.id, "finance.sales_receipt.manual", %{
          "currency" => "USD",
          "total_amount" => Decimal.new("310.00"),
          "memo" => "Dataset sales receipt",
          "status" => "approved",
          "metadata" => %{
            "customer_name" => "Dataset Customer",
            "category" => "services",
            "calculation" => %{
              "totals" => %{
                "subtotal" => "300.00",
                "tax" => "10.00",
                "discount" => "0.00",
                "total" => "310.00",
                "currency" => "USD"
              }
            }
          }
        })

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :sales_receipts,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["receipt_date"] == "2026-04-06"
      assert row["description"] == "Dataset sales receipt"
      assert row["amount"] == "310.00"
      assert row["category"] == "services"
      assert row["approval_status"] == "approved"
      assert row["source_system"] == "api"
    end

    test "executes expense saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, _expense} =
        create_expense(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "exp-dataset-1",
            amount: Decimal.new("250.00"),
            currency: "USD",
            expense_date: ~D[2026-04-05],
            approval_status: :approved,
            vendor_name: "Dataset Vendor",
            description: "Dataset expense",
            category: "office_supplies",
            payment_method: "card",
            payment_method_type: "credit_card",
            payment_method_details: %{"brand" => "visa"}
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :expenses,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["expense_date"] == "2026-04-05"
      assert row["merchant"] == "Dataset Vendor"
      assert row["description"] == "Dataset expense"
      assert Decimal.equal?(Decimal.new(row["amount"]), Decimal.new("250.00"))
      assert row["approval_status"] == "approved"
      assert row["payment_method_type"] == "credit_card"
      assert row["source_system"] == "api"
    end

    test "executes vendor bill saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, _bill} =
        create_canonical_vendor_bill(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "bill-dataset-1",
            document_number: "BILL-DATASET-1",
            vendor_id: "vend-dataset-1",
            approval_status: :approved,
            currency: "USD",
            total_amount: Decimal.new("275.00"),
            bill_date: ~D[2026-04-02],
            due_date: ~D[2026-04-30]
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :vendor_bills,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["document_number"] == "BILL-DATASET-1"
      assert row["vendor"] == "vend-dataset-1"
      assert row["document_date"] == "2026-04-02"
      assert row["due_date"] == "2026-04-30"
      assert row["total_amount"] == "275.00"
      assert row["approval_status"] == "approved"
      assert row["source_system"] == "api"
    end

    test "executes item saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, _item} =
        Finance.create_canonical_item(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_id" => "item-dataset-1",
              "source_system" => "api",
              "name" => "Dataset Item",
              "sku" => "ITEM-DATASET",
              "type" => "good",
              "unit_price" => "42.50",
              "active" => true
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :items,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      for filters <- [
            %{"q" => "missing-sku"},
            %{"active" => "false"},
            %{"active_filter" => "false"},
            %{"search" => "missing-sku"}
          ] do
        assert {:ok, %{rows: [], total_count: 0}} =
                 DatasetExecutor.execute(%{view | filters: filters}, tenant.id,
                   limit: 10,
                   offset: 0
                 )
      end

      assert row["product_id"] == "item-dataset-1"
      assert row["name"] == "Dataset Item"
      assert row["sku"] == "ITEM-DATASET"
      assert row["item_type"] == "good"
      assert row["unit_price"] == "42.50"
      assert row["source_system"] == "api"
      assert row["active"] == "true"
    end

    test "executes account saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, parent} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "acct-parent-dataset-1",
            name: "Operating Expenses",
            code: "6000",
            type: "expense"
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, account} =
        Ledger.create_canonical_account(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "acct-dataset-1",
            name: "Software",
            code: "6100",
            type: "expense",
            sub_type: "expense",
            slot: "expense",
            active: true,
            parent_account_id: parent.id
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :accounts,
          filters: %{}
        })

      assert {:ok, %{rows: rows, total_count: 2}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      row = Enum.find(rows, &(&1["id"] == account.id))

      assert row["account_id"] == "acct-dataset-1"
      assert row["name"] == "Software"
      assert row["code"] == "6100"
      assert row["type"] == "expense"
      assert row["sub_type"] == "expense"
      assert row["slot"] == "expense"
      assert row["active"] == "true"
      assert row["parent_name"] == "Operating Expenses"
      assert row["source_system"] == "api"
    end

    test "executes sales order saved views without crashing and returns projected rows" do
      tenant = tenant_fixture()

      {:ok, customer} =
        Finance.create_canonical_customer(
          %{
            tenant_id: tenant.id,
            canonical: %{
              "source_id" => "cust-sales-order-dataset-1",
              "source_system" => "api",
              "name" => "Sales Order Customer",
              "currency" => "USD"
            }
          },
          tenant: tenant.id,
          authorize?: false
        )

      {:ok, sales_order} =
        Procurement.create_canonical_sales_order(
          %{
            tenant_id: tenant.id,
            source_system: "api",
            source_id: "so-dataset-1",
            document_number: "SO-001",
            customer_id: customer.id,
            status: :open,
            currency: "USD",
            total_amount: Decimal.new("615.00"),
            issued_at: ~U[2026-04-15 16:00:00Z]
          },
          tenant: tenant.id,
          authorize?: false
        )

      view =
        SavedViewsFixtures.saved_view_fixture(%{
          tenant_id: tenant.id,
          scope: :sales_orders,
          filters: %{}
        })

      assert {:ok, %{rows: [row], total_count: 1}} =
               DatasetExecutor.execute(view, tenant.id, limit: 10, offset: 0)

      assert row["id"] == sales_order.id
      assert row["sales_order_id"] == "so-dataset-1"
      assert row["document_number"] == "SO-001"
      assert row["customer"] == "Sales Order Customer"
      assert row["status"] == "open"
      assert row["total_amount"] == "615.00"
      assert row["issued_at"] == "2026-04-15T16:00:00.000000Z"
      assert row["source_system"] == "api"
    end
  end

  describe "json_schema_for_scope/1" do
    test "returns schema for documents scope" do
      schema = DatasetExecutor.json_schema_for_scope(:documents)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "id")
      assert Map.has_key?(schema["items"]["properties"], "document_id")
      assert Map.has_key?(schema["items"]["properties"], "type")
      assert Map.has_key?(schema["items"]["properties"], "status")
      assert Map.has_key?(schema["items"]["properties"], "total_amount")
      assert Map.has_key?(schema["items"]["properties"], "currency")
    end

    test "returns schema for ledger_entries scope" do
      schema = DatasetExecutor.json_schema_for_scope(:ledger_entries)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "entry_date")
      assert Map.has_key?(schema["items"]["properties"], "memo")
      assert Map.has_key?(schema["items"]["properties"], "total_debits")
      assert Map.has_key?(schema["items"]["properties"], "total_credits")
      assert schema["items"]["properties"]["total_debits"]["deprecated"]
      assert Map.has_key?(schema["items"]["properties"], "transaction_currencies")
      assert Map.has_key?(schema["items"]["properties"], "functional_total_debits")
      assert Map.has_key?(schema["items"]["properties"], "functional_currency")
    end

    test "returns schema for ledger_trial_balance scope" do
      schema = DatasetExecutor.json_schema_for_scope(:ledger_trial_balance)

      assert schema["type"] == "object"
      assert Map.has_key?(schema["properties"], "as_of_date")
      assert Map.has_key?(schema["properties"], "balanced")
      assert Map.has_key?(schema["properties"], "accounts")
    end

    test "returns schema for invoices scope" do
      schema = DatasetExecutor.json_schema_for_scope(:invoices)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "id")
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "customer")
      assert Map.has_key?(schema["items"]["properties"], "approval_status")
    end

    test "returns schema for quotes scope" do
      schema = DatasetExecutor.json_schema_for_scope(:quotes)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "customer")
      assert Map.has_key?(schema["items"]["properties"], "status")
      assert Map.has_key?(schema["items"]["properties"], "approval_status")
    end

    test "returns schema for purchase_orders scope" do
      schema = DatasetExecutor.json_schema_for_scope(:purchase_orders)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "vendor")
      assert Map.has_key?(schema["items"]["properties"], "approval_status")
      assert Map.has_key?(schema["items"]["properties"], "expected_date")
    end

    test "returns schema for refund_receipts scope" do
      schema = DatasetExecutor.json_schema_for_scope(:refund_receipts)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "customer_name")
      assert Map.has_key?(schema["items"]["properties"], "status")
      assert Map.has_key?(schema["items"]["properties"], "refund_date")
    end

    test "returns schema for vendor_credits scope" do
      schema = DatasetExecutor.json_schema_for_scope(:vendor_credits)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "vendor")
      assert Map.has_key?(schema["items"]["properties"], "status")
      assert Map.has_key?(schema["items"]["properties"], "amount_remaining")
    end

    test "returns schema for credit_memos scope" do
      schema = DatasetExecutor.json_schema_for_scope(:credit_memos)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "issued_at")
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "customer")
      assert Map.has_key?(schema["items"]["properties"], "amount_remaining")
      assert Map.has_key?(schema["items"]["properties"], "status")
    end

    test "returns schema for payments scope" do
      schema = DatasetExecutor.json_schema_for_scope(:payments)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "payment_date")
      assert Map.has_key?(schema["items"]["properties"], "payment_number")
      assert Map.has_key?(schema["items"]["properties"], "amount")
      assert Map.has_key?(schema["items"]["properties"], "payment_method_type")
      assert Map.has_key?(schema["items"]["properties"], "reference_number")
    end

    test "returns schema for sales_receipts scope" do
      schema = DatasetExecutor.json_schema_for_scope(:sales_receipts)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "receipt_date")
      assert Map.has_key?(schema["items"]["properties"], "customer_name")
      assert Map.has_key?(schema["items"]["properties"], "amount")
      assert Map.has_key?(schema["items"]["properties"], "approval_status")
    end

    test "returns schema for deposits scope" do
      schema = DatasetExecutor.json_schema_for_scope(:deposits)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "deposit_date")
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "deposit_id")
      assert Map.has_key?(schema["items"]["properties"], "line_count")
      assert Map.has_key?(schema["items"]["properties"], "total_amount")
    end

    test "returns schema for transfers scope" do
      schema = DatasetExecutor.json_schema_for_scope(:transfers)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "transfer_date")
      assert Map.has_key?(schema["items"]["properties"], "transfer_number")
      assert Map.has_key?(schema["items"]["properties"], "transfer_id")
      assert Map.has_key?(schema["items"]["properties"], "from_account_id")
      assert Map.has_key?(schema["items"]["properties"], "to_account_id")
    end

    test "returns schema for vendor_bills scope" do
      schema = DatasetExecutor.json_schema_for_scope(:vendor_bills)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "vendor")
      assert Map.has_key?(schema["items"]["properties"], "approval_status")
    end

    test "returns schema for expenses scope" do
      schema = DatasetExecutor.json_schema_for_scope(:expenses)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "expense_date")
      assert Map.has_key?(schema["items"]["properties"], "merchant")
      assert Map.has_key?(schema["items"]["properties"], "amount")
      assert Map.has_key?(schema["items"]["properties"], "approval_status")
      assert Map.has_key?(schema["items"]["properties"], "payment_method_type")
    end

    test "returns schema for customers scope" do
      schema = DatasetExecutor.json_schema_for_scope(:customers)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "name")
      assert Map.has_key?(schema["items"]["properties"], "email")
      assert Map.has_key?(schema["items"]["properties"], "credit_limit")
      assert Map.has_key?(schema["items"]["properties"], "sales_rep_id")
      assert Map.has_key?(schema["items"]["properties"], "price_level_id")
      assert Map.has_key?(schema["items"]["properties"], "category_ids")
      assert Map.has_key?(schema["items"]["properties"], "source_system")
    end

    test "returns schema for vendors scope" do
      schema = DatasetExecutor.json_schema_for_scope(:vendors)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "name")
      assert Map.has_key?(schema["items"]["properties"], "email")
      assert Map.has_key?(schema["items"]["properties"], "company_name")
      assert Map.has_key?(schema["items"]["properties"], "default_expense_account_id")
      assert Map.has_key?(schema["items"]["properties"], "accounts_payable_account_id")
      assert Map.has_key?(schema["items"]["properties"], "category_ids")
    end

    test "returns schema for items scope" do
      schema = DatasetExecutor.json_schema_for_scope(:items)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "product_id")
      assert Map.has_key?(schema["items"]["properties"], "name")
      assert Map.has_key?(schema["items"]["properties"], "sku")
      assert Map.has_key?(schema["items"]["properties"], "item_type")
      assert Map.has_key?(schema["items"]["properties"], "unit_price")
      assert Map.has_key?(schema["items"]["properties"], "preferred_vendor_id")
      assert Map.has_key?(schema["items"]["properties"], "class_id")
      assert Map.has_key?(schema["items"]["properties"], "locations")
    end

    test "returns schema for accounts scope" do
      schema = DatasetExecutor.json_schema_for_scope(:accounts)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "id")
      assert Map.has_key?(schema["items"]["properties"], "account_id")
      assert Map.has_key?(schema["items"]["properties"], "name")
      assert Map.has_key?(schema["items"]["properties"], "type")
      assert Map.has_key?(schema["items"]["properties"], "slot")
      assert Map.has_key?(schema["items"]["properties"], "active")
    end

    test "returns schema for sales_orders scope" do
      schema = DatasetExecutor.json_schema_for_scope(:sales_orders)

      assert schema["type"] == "array"
      assert schema["items"]["type"] == "object"
      assert Map.has_key?(schema["items"]["properties"], "id")
      assert Map.has_key?(schema["items"]["properties"], "sales_order_id")
      assert Map.has_key?(schema["items"]["properties"], "document_number")
      assert Map.has_key?(schema["items"]["properties"], "customer")
      assert Map.has_key?(schema["items"]["properties"], "status")
    end

    test "returns generic schema for unknown scope" do
      schema = DatasetExecutor.json_schema_for_scope(:unknown)

      assert schema == %{"type" => "object"}
    end
  end

  describe "to_csv/2" do
    test "converts documents rows to CSV" do
      rows = [
        %{
          id: "uuid-1",
          document_id: "doc-001",
          type: "invoice",
          subtype: "stripe",
          status: "processed",
          total_amount: "100.00",
          currency: "USD",
          document_date: "2025-01-15",
          timestamp: "2025-01-15T10:30:00Z"
        },
        %{
          id: "uuid-2",
          document_id: "doc-002",
          type: "invoice",
          subtype: "quickbooks",
          status: "pending",
          total_amount: "200.00",
          currency: "USD",
          document_date: "2025-01-16",
          timestamp: "2025-01-16T14:45:00Z"
        }
      ]

      csv = DatasetExecutor.to_csv(:documents, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "id,document_id,type,subtype,status,total_amount,currency,document_date,timestamp"

      assert Enum.at(lines, 1) =~ "uuid-1"
      assert Enum.at(lines, 1) =~ "doc-001"
      assert Enum.at(lines, 2) =~ "uuid-2"
    end

    test "converts invoices rows to CSV" do
      rows = [
        %{
          id: "inv-row-1",
          document_date: "2025-01-15T10:30:00Z",
          document_number: "INV-001",
          subsidiary_id: "sub-1",
          customer: "Acme Co",
          due_date: "2025-01-15",
          effective_date: "2025-01-16",
          total_amount: "100.00",
          balance_due: "40.00",
          tax_amount: "8.25",
          currency: "USD",
          approval_status: "open",
          source_system: "stripe"
        }
      ]

      csv = DatasetExecutor.to_csv(:invoices, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "id,document_date,document_number,subsidiary_id,customer,due_date,effective_date,total_amount,balance_due,tax_amount,currency,approval_status,source_system"

      assert Enum.at(lines, 1) =~ "inv-row-1"
      assert Enum.at(lines, 1) =~ "INV-001"
      assert Enum.at(lines, 1) =~ "sub-1"
      assert Enum.at(lines, 1) =~ "Acme Co"
      assert Enum.at(lines, 1) =~ "100.00"
      assert Enum.at(lines, 1) =~ "40.00"
    end

    test "converts quote rows to CSV" do
      rows = [
        %{
          "issued_at" => "2026-04-10T12:00:00.000000Z",
          "document_number" => "QUO-001",
          "customer" => "Quote Customer",
          "total_amount" => "250.00",
          "status" => "open",
          "approval_status" => "approved",
          "expires_at" => "2026-04-25T12:00:00.000000Z",
          "currency" => "USD",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:quotes, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "issued_at,document_number,customer,total_amount,status,approval_status,expires_at,currency,source_system"

      assert Enum.at(lines, 1) =~ "QUO-001"
      assert Enum.at(lines, 1) =~ "Quote Customer"
      assert Enum.at(lines, 1) =~ "250.00"
    end

    test "converts purchase order rows to CSV" do
      rows = [
        %{
          "issued_at" => "2026-04-11T15:00:00.000000Z",
          "document_number" => "PO-001",
          "vendor" => "PO Vendor",
          "total_amount" => "420.00",
          "approval_status" => "draft",
          "expected_date" => "2026-04-22",
          "currency" => "USD",
          "source_system" => "manual"
        }
      ]

      csv = DatasetExecutor.to_csv(:purchase_orders, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "issued_at,document_number,vendor,total_amount,approval_status,expected_date,currency,source_system"

      assert Enum.at(lines, 1) =~ "PO-001"
      assert Enum.at(lines, 1) =~ "PO Vendor"
      assert Enum.at(lines, 1) =~ "420.00"
    end

    test "converts refund receipt rows to CSV" do
      rows = [
        %{
          "refund_date" => "2026-04-12T09:30:00.000000Z",
          "document_number" => "RR-001",
          "customer_name" => "Refund Customer",
          "total_amount" => "50.00",
          "reason" => "requested_by_customer",
          "status" => "succeeded",
          "net_amount" => "-47.50",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:refund_receipts, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "refund_date,document_number,customer_name,total_amount,reason,status,net_amount,source_system"

      assert Enum.at(lines, 1) =~ "RR-001"
      assert Enum.at(lines, 1) =~ "Refund Customer"
      assert Enum.at(lines, 1) =~ "-47.50"
    end

    test "converts vendor credit rows to CSV" do
      rows = [
        %{
          "credit_date" => "2026-04-14",
          "document_number" => "VC-PARTIAL-001",
          "vendor" => "Credit Vendor",
          "amount_remaining" => "300.00",
          "total_amount" => "500.00",
          "status" => "partially_applied",
          "application_status" => "partially_applied",
          "currency" => "USD",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:vendor_credits, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "credit_date,document_number,vendor,amount_remaining,total_amount,status,application_status,currency,source_system"

      assert Enum.at(lines, 1) =~ "VC-PARTIAL-001"
      assert Enum.at(lines, 1) =~ "Credit Vendor"
      assert Enum.at(lines, 1) =~ "300.00"
    end

    test "converts credit memo rows to CSV" do
      rows = [
        %{
          "issued_at" => "2026-04-03T12:00:00Z",
          "document_number" => "CM-001",
          "customer" => "Acme Corp",
          "amount_remaining" => "150.00",
          "total_amount" => "175.00",
          "currency" => "USD",
          "status" => "open",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:credit_memos, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "issued_at,document_number,customer,amount_remaining,total_amount,currency,status,source_system"

      assert Enum.at(lines, 1) =~ "CM-001"
      assert Enum.at(lines, 1) =~ "Acme Corp"
      assert Enum.at(lines, 1) =~ "150.00"
    end

    test "converts payments rows to CSV" do
      rows = [
        %{
          "payment_date" => "2026-04-01T12:00:00Z",
          "payment_number" => "PAY-001",
          "customer" => "cust-1",
          "payment_method" => "card",
          "payment_method_type" => "credit_card",
          "amount" => "125.00",
          "currency" => "USD",
          "status" => "completed",
          "source_system" => "api",
          "reference_number" => "REF-123"
        }
      ]

      csv = DatasetExecutor.to_csv(:payments, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "payment_date,payment_number,customer,payment_method,payment_method_type,amount,currency,status,source_system,reference_number"

      assert Enum.at(lines, 1) =~ "PAY-001"
      assert Enum.at(lines, 1) =~ "REF-123"
      assert Enum.at(lines, 1) =~ "125.00"
    end

    test "converts sales receipt rows to CSV" do
      rows = [
        %{
          "receipt_date" => "2026-04-06",
          "document_number" => "SR-001",
          "customer_name" => "Acme Corp",
          "description" => "Dataset sales receipt",
          "amount" => "310.00",
          "currency" => "USD",
          "payment_method" => "card",
          "category" => "services",
          "approval_status" => "approved",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:sales_receipts, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "receipt_date,document_number,customer_name,description,amount,currency,payment_method,category,approval_status,source_system"

      assert Enum.at(lines, 1) =~ "2026-04-06"
      assert Enum.at(lines, 1) =~ "SR-001"
      assert Enum.at(lines, 1) =~ "Acme Corp"
      assert Enum.at(lines, 1) =~ "310.00"
      assert Enum.at(lines, 1) =~ "card"
    end

    test "converts deposit rows to CSV" do
      rows = [
        %{
          "deposit_date" => "2026-04-08",
          "document_number" => "DEP-001",
          "deposit_id" => "dep-001",
          "deposit_to_account_id" => "acct-001",
          "line_count" => 2,
          "total_amount" => "410.00",
          "currency" => "USD",
          "status" => "deposited",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:deposits, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "deposit_date,document_number,deposit_id,deposit_to_account_id,line_count,total_amount,currency,status,source_system"

      assert Enum.at(lines, 1) =~ "2026-04-08"
      assert Enum.at(lines, 1) =~ "DEP-001"
      assert Enum.at(lines, 1) =~ "410.00"
    end

    test "converts transfer rows to CSV" do
      rows = [
        %{
          "transfer_date" => "2026-04-07",
          "transfer_number" => "TR-001",
          "transfer_id" => "bt-001",
          "from_account_id" => "acct-from-001",
          "to_account_id" => "acct-to-001",
          "amount" => "275.00",
          "currency" => "USD",
          "status" => "approved",
          "source_system" => "api",
          "memo" => "Treasury sweep"
        }
      ]

      csv = DatasetExecutor.to_csv(:transfers, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "transfer_date,transfer_number,transfer_id,from_account_id,to_account_id,amount,currency,status,source_system,memo"

      assert Enum.at(lines, 1) =~ "2026-04-07"
      assert Enum.at(lines, 1) =~ "TR-001"
      assert Enum.at(lines, 1) =~ "275.00"
    end

    test "converts vendor bill rows to CSV" do
      rows = [
        %{
          "document_date" => "2026-04-02",
          "document_number" => "BILL-001",
          "vendor" => "vend-1",
          "due_date" => "2026-04-30",
          "total_amount" => "275.00",
          "amount_remaining" => "125.00",
          "currency" => "USD",
          "approval_status" => "approved",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:vendor_bills, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "document_date,document_number,vendor,due_date,total_amount,amount_remaining,currency,approval_status,source_system"

      assert Enum.at(lines, 1) =~ "BILL-001"
      assert Enum.at(lines, 1) =~ "vend-1"
      assert Enum.at(lines, 1) =~ "275.00"
      assert Enum.at(lines, 1) =~ "125.00"
    end

    test "converts item rows to CSV" do
      rows = [
        %{
          "product_id" => "ITEM-001",
          "name" => "CSV Item",
          "sku" => "SKU-001",
          "item_type" => "good",
          "unit_price" => "42.5",
          "preferred_vendor_id" => "vendor-preferred",
          "class_id" => "class-tools",
          "subsidiary_id" => "sub-items",
          "locations" =>
            ~s([{"location_id":"loc-main","quantity_on_hand":"12","reorder_point":"3"}]),
          "source_system" => "api",
          "active" => "true"
        }
      ]

      csv = DatasetExecutor.to_csv(:items, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "product_id,name,sku,item_type,unit_price,preferred_vendor_id,class_id,subsidiary_id,locations,source_system,active"

      assert Enum.at(lines, 1) =~ "ITEM-001"
      assert Enum.at(lines, 1) =~ "CSV Item"
      assert Enum.at(lines, 1) =~ "42.5"
      assert Enum.at(lines, 1) =~ "vendor-preferred"
      assert Enum.at(lines, 1) =~ "sub-items"
    end

    test "converts account rows to CSV" do
      rows = [
        %{
          "id" => "acct-row-1",
          "account_id" => "acct-ext-1",
          "name" => "Software",
          "code" => "6100",
          "type" => "expense",
          "sub_type" => "expense",
          "slot" => "expense",
          "subsidiary_id" => "sub-accounts",
          "active" => "true",
          "parent_name" => "Operating Expenses",
          "description" => "Recurring SaaS spend",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:accounts, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "id,name,code,type,sub_type,slot,subsidiary_id,active,parent_name,description,source_system,account_id"

      assert Enum.at(lines, 1) =~ "acct-ext-1"
      assert Enum.at(lines, 1) =~ "Software"
      assert Enum.at(lines, 1) =~ "6100"
      assert Enum.at(lines, 1) =~ "sub-accounts"
    end

    test "converts sales order rows to CSV" do
      rows = [
        %{
          "id" => "so-row-1",
          "sales_order_id" => "so-ext-1",
          "issued_at" => "2026-04-15T16:00:00.000000Z",
          "document_number" => "SO-001",
          "customer" => "Sales Order Customer",
          "total_amount" => "615.00",
          "status" => "open",
          "currency" => "USD",
          "source_system" => "api"
        }
      ]

      csv = DatasetExecutor.to_csv(:sales_orders, rows)
      lines = String.split(csv, "\n")

      assert Enum.at(lines, 0) ==
               "id,issued_at,document_number,customer,total_amount,status,approval_status,currency,source_system,sales_order_id"

      assert Enum.at(lines, 1) =~ "so-ext-1"
      assert Enum.at(lines, 1) =~ "SO-001"
      assert Enum.at(lines, 1) =~ "Sales Order Customer"
    end

    test "escapes CSV special characters" do
      rows = [
        %{
          id: "uuid-1",
          document_id: "doc,001",
          type: "invoice",
          subtype: "Contains \"quotes\"",
          status: "pending",
          total_amount: "100.00",
          currency: "USD",
          document_date: "2025-01-15",
          timestamp: "2025-01-15"
        }
      ]

      csv = DatasetExecutor.to_csv(:documents, rows)
      lines = String.split(csv, "\n")

      # Commas and quotes should be escaped
      assert Enum.at(lines, 1) =~ "\"doc,001\""
      assert Enum.at(lines, 1) =~ "\"Contains \"\"quotes\"\"\""
    end

    test "handles nil values" do
      rows = [
        %{
          id: "uuid-1",
          document_id: nil,
          type: "invoice",
          subtype: nil,
          status: "pending",
          total_amount: nil,
          currency: nil,
          document_date: nil,
          timestamp: nil
        }
      ]

      csv = DatasetExecutor.to_csv(:documents, rows)
      lines = String.split(csv, "\n")

      # Should not crash and nil values become empty strings
      assert Enum.at(lines, 1) =~ "uuid-1"
    end

    test "handles empty rows" do
      csv = DatasetExecutor.to_csv(:documents, [])
      lines = String.split(csv, "\n")

      # Just the header
      assert length(lines) == 1

      assert Enum.at(lines, 0) ==
               "id,document_id,type,subtype,status,total_amount,currency,document_date,timestamp"
    end
  end

  defp account_pair(tenant) do
    from_account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "fixture",
          source_id: "dataset-from-#{System.unique_integer([:positive])}",
          name: "Dataset Checking",
          code: "1010-#{System.unique_integer([:positive])}",
          type: "asset",
          sub_type: "bank",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    to_account =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "fixture",
          source_id: "dataset-to-#{System.unique_integer([:positive])}",
          name: "Dataset Savings",
          code: "1020-#{System.unique_integer([:positive])}",
          type: "asset",
          sub_type: "bank",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    {from_account, to_account}
  end

  defp create_version_from_payload(tenant_id, document_id, document_type, payload) do
    payload_hash =
      :crypto.hash(
        :sha256,
        "#{document_id}-#{document_type}-#{System.unique_integer([:positive])}"
      )
      |> Base.encode16(case: :lower)

    canonical = %{
      total_amount: payload["total_amount"],
      currency: payload["currency"],
      status: payload["status"],
      issued_at: ~U[2026-04-20 12:00:00Z]
    }

    CanonicalVersion
    |> Ash.Changeset.for_create(
      :create_from_canonical,
      %{
        tenant_id: tenant_id,
        document_id: document_id,
        document_type: document_type,
        canonical: canonical,
        payload_map: payload,
        payload_hash: payload_hash
      },
      tenant: tenant_id
    )
    |> Ash.create(tenant: tenant_id)
  end
end

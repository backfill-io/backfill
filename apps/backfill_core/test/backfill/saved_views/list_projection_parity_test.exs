# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.ListProjectionParityTest do
  use Backfill.DataCase

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.Connectors.Csv.Parser
  alias Backfill.Contracts.Surface.ExpenseProjectionData
  alias Backfill.Csv.{ExportFile, ListExport}
  alias Backfill.Domains.{Finance, Ledger, Procurement}
  alias Backfill.Resources.Finance.{BankTransfer, Expense}
  alias Backfill.SavedViews.DatasetExecutor

  test "expenses selected by Ash match dataset rows without loading account IDs" do
    tenant = tenant_fixture()
    opts = [tenant: tenant.id, authorize?: false]

    create_expense!(
      %{
        tenant_id: tenant.id,
        amount: Decimal.new("12.50"),
        expense_date: ~D[2026-07-10],
        document_date: ~D[2026-07-10],
        payment_method: "card"
      },
      opts
    )

    query = Ash.Query.select(Expense, ExpenseProjectionData.list_attributes())
    expense = Ash.read_one!(query, opts)
    assert %Ash.NotLoaded{} = expense.expense_account_id
    assert %Ash.NotLoaded{} = expense.payment_account_id

    assert %{"payment_account" => "card"} = row = ExpenseProjectionData.list_row(expense)
    assert row == projected_row(tenant, :expenses)
  end

  test "invoice and vendor bill list CSVs keep the same stored due dates and balances as datasets" do
    tenant = tenant_fixture()
    opts = [tenant: tenant.id, authorize?: false]

    attrs = %{
      tenant_id: tenant.id,
      source_system: "api",
      currency: "USD",
      approval_status: :approved,
      payment_status: :partially_paid,
      due_date: ~D[2026-07-16],
      total_amount: Decimal.new("90.00"),
      amount_paid: Decimal.new("14.75")
    }

    create_canonical_invoice!(
      Map.merge(attrs, %{
        source_id: "INV-1",
        document_number: "INV-1",
        document_type: "finance.invoice",
        document_date: ~D[2026-07-02],
        recorded_at: ~U[2026-07-02 12:00:00Z],
        balance_due: Decimal.new("75.25")
      }),
      opts
    )

    create_canonical_vendor_bill!(
      Map.merge(attrs, %{
        source_id: "BILL-1",
        document_number: "BILL-1",
        vendor_id: "vendor-1",
        bill_date: ~D[2026-07-02],
        amount_remaining: Decimal.new("75.25")
      }),
      opts
    )

    assert %{"due_date" => "2026-07-16", "balance_due" => "75.25", "customer" => nil} =
             projected_row(tenant, :invoices, "invoices")

    assert %{"due_date" => "2026-07-16", "amount_remaining" => "75.25"} =
             projected_row(tenant, :vendor_bills, "vendor_bills")
  end

  test "quotes and orders keep zero totals and blank parties in datasets and streamed CSV" do
    tenant = tenant_fixture()
    opts = [tenant: tenant.id, authorize?: false]

    attrs = %{
      tenant_id: tenant.id,
      source_system: "api",
      currency: "USD",
      total_amount: Decimal.new("0.00"),
      issued_at: ~U[2026-07-10 12:00:00Z]
    }

    ingest_quote!(
      Map.merge(attrs, %{source_id: "q", document_number: "Q-1", status: "open"}),
      opts
    )

    ingest_purchase_order!(Map.merge(attrs, %{source_id: "po", document_number: "PO-1"}), opts)

    Procurement.create_canonical_sales_order!(
      Map.merge(attrs, %{source_id: "so", document_number: "SO-1", status: :open}),
      opts
    )

    for {scope, number, party} <- [
          {:quotes, "Q-1", "customer"},
          {:purchase_orders, "PO-1", "vendor"},
          {:sales_orders, "SO-1", "customer"}
        ] do
      assert %{"document_number" => ^number, ^party => nil, "total_amount" => amount} =
               projected_row(tenant, scope)

      assert Decimal.equal?(Decimal.new(amount), 0)
    end
  end

  test "bill payments keep the vendor reference without a payment method" do
    tenant = tenant_fixture()

    create_canonical_bill_payment!(
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: "BP-1",
        vendor_id: "vendor-1",
        payment_date: ~D[2026-07-10],
        amount: Decimal.new("15.25"),
        currency: "USD",
        status: :completed,
        approval_status: :approved
      },
      tenant: tenant.id,
      authorize?: false
    )

    assert %{"vendor" => "vendor-1", "payment_method" => nil, "amount" => "15.25"} =
             projected_row(tenant, :bill_payments)
  end

  test "refund receipts keep the signed net amount without a linked customer" do
    tenant = tenant_fixture()

    create_refund_receipt!(
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: "RR-1",
        refund_date: ~U[2026-07-10 12:00:00Z],
        currency: "USD",
        total_amount: Decimal.new("15.25"),
        net_amount: Decimal.new("-14.75"),
        status: :succeeded
      },
      tenant: tenant.id,
      authorize?: false
    )

    assert %{"customer_name" => nil, "reason" => nil, "net_amount" => "-14.75"} =
             projected_row(tenant, :refund_receipts)
  end

  test "account datasets and streamed CSV keep the subsidiary even without a parent" do
    tenant = tenant_fixture()

    Ledger.create_canonical_account!(
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: "acct-1",
        name: "Software",
        code: "6100",
        type: "expense",
        subsidiary_id: "sub-main"
      },
      tenant: tenant.id,
      authorize?: false
    )

    assert %{"subsidiary_id" => "sub-main", "parent_name" => nil} =
             projected_row(tenant, :accounts)
  end

  test "payment exports use the joined customer source ID and preserve a blank reference" do
    tenant = tenant_fixture()
    opts = [tenant: tenant.id, authorize?: false]

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_id" => "customer-1",
            "source_system" => "api",
            "name" => "Acme",
            "currency" => "USD"
          }
        },
        opts
      )

    create_canonical_payment!(
      %{
        tenant_id: tenant.id,
        canonical: %{
          source_id: "PAY-1",
          customer_id: customer.id,
          amount: "15.50",
          currency: "USD",
          status: "completed",
          payment_method: "card"
        }
      },
      opts
    )

    assert %{"customer" => "customer-1", "amount" => "15.50", "reference_number" => nil} =
             projected_row(tenant, :payments, "payments")
  end

  test "sales receipt exports preserve the total and customer without a payment method" do
    tenant = tenant_fixture()

    create_sales_receipt!(
      %{
        tenant_id: tenant.id,
        document_number: "SR-1",
        receipt_date: ~D[2026-07-10],
        total_amount: Decimal.new("37.25"),
        currency: "USD",
        customer_name: "Acme"
      },
      tenant: tenant.id,
      authorize?: false
    )

    assert %{"amount" => "37.25", "customer_name" => "Acme", "payment_method" => nil} =
             projected_row(tenant, :sales_receipts, "sales_receipts")
  end

  test "transfer exports preserve both account IDs without a memo" do
    tenant = tenant_fixture()

    [from, to] =
      for code <- ["1010", "1020"] do
        account =
          Ledger.create_canonical_account!(
            %{
              tenant_id: tenant.id,
              source_system: "api",
              source_id: code,
              name: "Bank #{code}",
              code: code,
              type: "asset",
              sub_type: "bank"
            },
            tenant: tenant.id,
            authorize?: false
          )

        account.id
      end

    Ash.create!(
      BankTransfer,
      %{
        tenant_id: tenant.id,
        source_system: "api",
        source_id: "TR-1",
        amount: Decimal.new("50.00"),
        currency: "USD",
        transfer_date: ~D[2026-07-10],
        from_account_id: from,
        to_account_id: to,
        status: :approved
      },
      action: :ingest,
      tenant: tenant.id,
      authorize?: false
    )

    assert %{"from_account_id" => ^from, "to_account_id" => ^to, "memo" => nil} =
             projected_row(tenant, :transfers, "bank_transfers")
  end

  test "fully applied credit memos and vendor credits export zero balances without a party" do
    tenant = tenant_fixture()
    opts = [tenant: tenant.id, authorize?: false]
    amount = Decimal.new("12.50")
    attrs = %{tenant_id: tenant.id, currency: "USD", total_amount: amount}

    memo =
      create_canonical_credit_memo!(
        Map.merge(attrs, %{
          source_system: "api",
          source_id: "CM-1",
          document_number: "CM-1",
          status: "open",
          issued_at: ~U[2026-07-10 12:00:00Z]
        }),
        opts
      )

    credit =
      create_vendor_credit!(
        Map.merge(attrs, %{document_number: "VC-1", credit_date: ~D[2026-07-10]}),
        opts
      )
      |> Ash.update!(%{approval_status: :approved}, [action: :update] ++ opts)

    for {record, scope, party} <- [
          {memo, :credit_memos, "customer"},
          {credit, :vendor_credits, "vendor"}
        ] do
      Ash.update!(
        record,
        %{amount_applied: amount},
        [action: :update_application_balance] ++ opts
      )

      assert %{^party => nil, "status" => "applied", "amount_remaining" => balance} =
               projected_row(tenant, scope)

      assert Decimal.equal?(Decimal.new(balance), 0)
    end
  end

  defp projected_row(tenant, scope, table \\ nil) do
    view = %{scope: scope, tenant_id: tenant.id, filters: %{}}
    actor = Actor.for_api_client(tenant, scopes: ["finance:read", "reports:read"])

    assert {:ok, %{rows: [row]}} = DatasetExecutor.execute(view, tenant.id)
    # Apply CSV encoding to the paged row, including spreadsheet escaping for signed amounts.
    {headers, [values]} = Parser.preview(DatasetExecutor.to_csv(scope, [row]))
    assert Enum.sort(headers) == Enum.sort(Map.keys(row))
    expected = Map.new(Enum.zip(headers, values))
    assert csv_row(DatasetExecutor.export(view, actor, Atom.to_string(scope)), tenant) == expected

    if table do
      params = %{
        "table" => table,
        "filters" => %{},
        "sort" => ["inserted_at", "asc"],
        "export_id" => Ecto.UUID.generate()
      }

      assert csv_row(ListExport.run(params, actor), tenant) == expected
    end

    row
  end

  defp csv_row(result, tenant) do
    assert {:ok, _id, file, 1} = result
    path = Path.join([hd(ExportFile.base_dirs([])), tenant.id, file])
    on_exit(fn -> File.rm(path) end)
    [{1, row}] = Enum.to_list(Parser.stream_rows(path))
    row
  end
end

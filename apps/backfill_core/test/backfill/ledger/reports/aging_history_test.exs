# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.AgingHistoryTest do
  use Backfill.DataCase, async: true

  alias Backfill.{AccountsFixtures, Actor, Repo, TenantsFixtures}
  alias Backfill.Dashboard.DashboardData
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Finance, Ledger, Platform}

  alias Backfill.Inbound.Finance.{
    BillPaymentWorkflow,
    InvoiceWorkflow,
    PaymentWorkflow,
    VendorBillWorkflow
  }

  alias Backfill.Ledger.Reports.{ApAging, ArAging}
  alias Backfill.Resources.Finance.{Account, BillPayment, Invoice, Payment, VendorBill}
  alias Backfill.Test.TenantRecords

  setup do
    tenant = TenantsFixtures.tenant_fixture(%{with_default_chart: true})
    {user, tenant, membership} = AccountsFixtures.user_with_tenant_fixture(%{tenant: tenant})

    customer =
      Finance.create_canonical_customer!(
        %{
          tenant_id: tenant.id,
          canonical: %{
            "source_system" => "test",
            "source_id" => Ecto.UUID.generate(),
            "name" => "History Customer",
            "currency" => "USD"
          }
        },
        tenant: tenant.id,
        authorize?: false
      )

    vendor =
      Ledger.create_canonical_vendor!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          name: "History Vendor",
          currency: "USD"
        },
        tenant: tenant.id,
        authorize?: false
      )

    cash = TenantRecords.one!(tenant.id, from(a in Account, where: a.slot == "cash"))

    expense =
      Ledger.create_canonical_account!(
        %{
          tenant_id: tenant.id,
          source_system: "manual",
          source_id: Ecto.UUID.generate(),
          name: "History Expense",
          type: "expense",
          sub_type: "operating_expense",
          active: true
        },
        tenant: tenant.id,
        authorize?: false
      )

    connection =
      Platform.create_connection!(
        %{
          connector: "test",
          connection_id: Ecto.UUID.generate(),
          label: "Historical import",
          enabled: true,
          config: %{}
        },
        tenant: tenant.id,
        authorize?: false
      )

    %{
      connection: connection,
      tenant: tenant,
      actor: Actor.new(user, tenant, membership),
      customer: customer,
      vendor: vendor,
      cash: cash,
      expense: expense
    }
  end

  test "late-imported initial documents use their accounting date", context do
    for kind <- [:invoice, :vendor_bill] do
      document!(context, kind)
      report = report(context, kind, ~D[2026-01-31])
      assert report.historical_complete?
      assert report.legacy_document_count == 0
      assert Decimal.eq?(report.total_outstanding, "100")
      assert Decimal.eq?(report.total_1_30, "100")
    end
  end

  test "legacy wrapped invoices preserve ingestion status semantics", context do
    for {status, expected_approval, expected_payment} <- [
          {nil, :approved, :unpaid},
          {"received", :approved, :unpaid},
          {"uncollectible", :approved, :uncollectible},
          {"draft", :draft, :unpaid}
        ] do
      input =
        payload(context, :invoice)
        |> Map.drop(["status", "approval_status", "payment_status", "amount_paid", "balance_due"])

      input = if status, do: Map.put(input, "status", status), else: input

      assert {:ok, result} =
               InvoiceWorkflow.process(
                 context.tenant,
                 %{"document_type" => "invoice", "payload" => input},
                 default_connection?: false,
                 reactor_async?: false
               )

      invoice = load(context, :invoice, result.document_id)
      assert invoice.approval_status == expected_approval
      assert invoice.payment_status == expected_payment
    end

    report = report(context, :invoice, ~D[2026-01-31])
    assert report.historical_complete?
    assert Decimal.eq?(report.total_outstanding, "200")
    assert Enum.sum(Enum.map(report.rows, & &1.invoice_count)) == 2
  end

  test "unassigned imported invoices retain their invoice number in AR aging", context do
    number = "INV-#{System.unique_integer([:positive])}"

    input = %{
      "invoice_id" => number,
      "connection_id" => context.connection.id,
      "issued_at" => "2026-01-01T00:00:00Z",
      "currency" => "USD",
      "total_amount" => "120",
      "lines" => [%{"amount" => "120", "description" => "Consulting"}]
    }

    assert {:ok, result} =
             InvoiceWorkflow.process(
               context.tenant,
               %{"document_type" => "invoice", "payload" => input},
               default_connection?: false,
               reactor_async?: false
             )

    assert load(context, :invoice, result.document_id).document_number == number
    report = report(context, :invoice, ~D[2026-01-31])
    assert [%{customer_name: "Unassigned", invoices: [invoice]}] = report.rows
    assert invoice.document_number == number
    assert Decimal.eq?(invoice.balance_due, "120")
  end

  test "minimal imported approved bills retain their unpaid remaining balance", context do
    input =
      payload(context, :vendor_bill)
      |> Map.drop(["approval_status", "payment_status", "amount_paid", "amount_remaining"])

    assert {:ok, result} =
             VendorBillWorkflow.process(context.tenant, input,
               default_connection?: false,
               reactor_async?: false
             )

    bill = load(context, :vendor_bill, result.document_id)
    assert bill.approval_status == :approved
    assert bill.payment_status == :unpaid
    assert Decimal.eq?(bill.amount_paid, "0")
    assert Decimal.eq?(bill.amount_remaining, "100")
    assert_balance(context, :vendor_bill, ~D[2026-01-31], "100")
  end

  test "inconsistent retained bill balances cannot claim complete historical coverage", context do
    # This is the indistinguishable stored shape produced by older imports that
    # converted omitted amount_remaining to zero. Preserve evidence as stored.
    input = Map.put(payload(context, :vendor_bill), "amount_remaining", "0")

    assert {:ok, result} =
             VendorBillWorkflow.process(context.tenant, input, reactor_async?: false)

    bill = load(context, :vendor_bill, result.document_id)
    assert Decimal.eq?(bill.total_amount, "100")
    assert Decimal.eq?(bill.amount_paid, "0")
    assert Decimal.eq?(bill.amount_remaining, "0")

    report = report(context, :vendor_bill, Date.utc_today())
    refute report.historical_complete?
    assert report.legacy_document_count == 1
  end

  test "future initial versions are excluded without an incomplete-history warning", context do
    for kind <- [:invoice, :vendor_bill] do
      workflow = if kind == :invoice, do: InvoiceWorkflow, else: VendorBillWorkflow

      payload =
        payload(context, kind)
        |> Map.put("document_date", "2026-02-01")
        |> Map.put("effective_date", "2026-02-01")

      assert {:ok, _} =
               workflow.process(
                 context.tenant,
                 payload,
                 options(context, :create, ~D[2026-02-01])
               )

      report = report(context, kind, ~D[2026-01-31])
      assert report.rows == []
      assert report.historical_complete?
      assert report.legacy_document_count == 0
    end
  end

  test "later completed payments do not rewrite an earlier balance", context do
    for kind <- [:invoice, :vendor_bill] do
      document = document!(context, kind)
      payment!(context, kind, document.id, "40", ~D[2026-02-10])
      assert_balance(context, kind, ~D[2026-01-31], "100")
      assert_balance(context, kind, ~D[2026-02-28], "60")
    end
  end

  test "an orphaned incomplete legacy chain remains visible and explicitly incomplete", context do
    id = Ecto.UUID.generate()

    record = %{
      id: id,
      currency: "USD",
      document_date: ~D[2026-01-01],
      effective_date: ~D[2026-01-15]
    }

    assert {:ok, _} =
             Versioning.create_version(record, "finance.invoice", context.tenant.id,
               payload_map: payload(context, :invoice),
               version_type: :correction
             )

    report = report(context, :invoice, ~D[2026-01-31])
    refute report.historical_complete?
    assert report.legacy_document_count == 1
    assert [row] = report.rows
    assert [%{id: ^id, historical_complete?: false}] = row.invoices
    assert Decimal.eq?(row.total, "100")
  end

  test "an imported opening paid balance does not claim an earlier settlement date", context do
    connection =
      Platform.create_connection!(
        %{
          connector: "test",
          connection_id: Ecto.UUID.generate(),
          label: "History import",
          enabled: true,
          config: %{}
        },
        tenant: context.tenant.id,
        authorize?: false
      )

    payload =
      payload(context, :invoice)
      |> Map.merge(%{
        "connection_id" => connection.id,
        "amount_paid" => "40",
        "balance_due" => "60",
        "payment_status" => "partially_paid"
      })

    assert {:ok, _} = InvoiceWorkflow.process(context.tenant, payload, reactor_async?: false)
    report = report(context, :invoice, ~D[2026-01-31])
    refute report.historical_complete?
    assert report.legacy_document_count == 1
    assert Decimal.eq?(report.total_outstanding, "60")
  end

  test "backdated settlements replay deltas instead of future cumulative balances", context do
    for kind <- [:invoice, :vendor_bill] do
      document = document!(context, kind)
      payment!(context, kind, document.id, "30", ~D[2026-02-10])
      payment!(context, kind, document.id, "20", ~D[2026-01-20])
      assert_balance(context, kind, ~D[2026-01-31], "80")
      assert_balance(context, kind, ~D[2026-02-28], "50")
    end
  end

  test "a later payment withdrawal preserves the earlier settled balance", context do
    for kind <- [:invoice, :vendor_bill] do
      document = document!(context, kind)
      payment = payment!(context, kind, document.id, "40", ~D[2026-01-20])
      opts = options(context, :void, ~D[2026-04-15], target_document_id: payment.id)

      result =
        case kind do
          :invoice -> PaymentWorkflow.perform_action(context.tenant, payment, :void, opts)
          :vendor_bill -> BillPaymentWorkflow.delete(context.tenant, payment, :void, opts)
        end

      assert {:ok, _} = result
      assert_balance(context, kind, ~D[2026-01-31], "60")
      assert_balance(context, kind, ~D[2026-04-30], "100")
    end
  end

  test "status-only manual mark-paid closes debt on its accepted date", context do
    invoice = document!(context, :invoice)
    opts = options(context, :bulk_mark_paid, ~D[2026-02-15])
    opts = Keyword.update!(opts, :actor_provenance, &Keyword.put(&1, :surface, :ui))

    assert {:ok, %{success_count: 1}} =
             InvoiceWorkflow.perform_bulk_action(context.tenant, [invoice], :mark_paid, opts)

    persisted = load(context, :invoice, invoice.id)
    assert persisted.payment_status == :paid
    assert Decimal.eq?(persisted.balance_due, "100")
    assert_balance(context, :invoice, ~D[2026-01-31], "100")
    assert_balance(context, :invoice, ~D[2026-02-28], "0")
  end

  test "backdated settlement in a later currency uses explicit incomplete fallback", context do
    tenant =
      Platform.update_tenant_functional_currency!(
        context.tenant,
        %{functional_currency: "EUR"},
        tenant: context.tenant.id,
        authorize?: false
      )

    context = %{context | tenant: tenant}
    invoice = document!(context, :invoice)

    revised_payload =
      payload(context, :invoice)
      |> Map.merge(%{
        "source_id" => invoice.source_id,
        "invoice_id" => invoice.source_id,
        "source_system" => invoice.source_system,
        "connection_id" => invoice.connection_id,
        "currency" => "EUR"
      })

    assert {:ok, _} =
             InvoiceWorkflow.process(
               context.tenant,
               revised_payload,
               options(context, :update, ~D[2026-02-15], target_document_id: invoice.id)
             )

    payment!(context, :invoice, invoice.id, "20", ~D[2026-01-20], "EUR")
    report = report(context, :invoice, ~D[2026-01-31])
    refute report.historical_complete?
    assert report.legacy_document_count == 1
    refute Map.has_key?(report.totals_by_currency, "USD")
    assert Decimal.eq?(report.totals_by_currency["EUR"].total_outstanding, "80")
    assert_balance(context, :invoice, ~D[2026-03-31], "80")
  end

  test "legacy numeric JSON amounts and malformed due dates retain safe fallbacks", context do
    record = %{
      id: Ecto.UUID.generate(),
      currency: "USD",
      document_date: ~D[2026-01-01],
      effective_date: ~D[2026-01-15]
    }

    payload =
      payload(context, :invoice)
      |> Map.merge(%{
        "total_amount" => 100.75,
        "balance_due" => 100.75,
        "amount_paid" => 0.0,
        "due_at" => %{"invalid" => "date"}
      })

    assert {:ok, _} =
             Versioning.create_version(record, "finance.invoice", context.tenant.id,
               payload_map: payload
             )

    assert_balance(context, :invoice, ~D[2026-01-31], "100.75")
  end

  test "legacy source references and UUIDs share customer totals and load dashboard metrics",
       context do
    customer =
      customer!(context.tenant.id, %{
        "source_id" => "manual-#{System.unique_integer([:positive])}",
        "name" => "Legacy Customer",
        "email" => "legacy@example.com"
      })

    for reference <- [customer.id, String.upcase(customer.id), customer.source_id] do
      legacy_invoice_version!(context, %{"customer_id" => reference})
    end

    legacy_invoice_version!(context, %{"customer_id" => context.customer.id})

    report = report(context, :invoice, ~D[2026-01-31])
    assert report.customer_count == 2
    assert report.historical_complete?
    assert Decimal.eq?(report.total_outstanding, "400")
    row = Enum.find(report.rows, &(&1.customer_id == customer.id))
    assert row.customer_name == customer.name
    assert row.customer_email == customer.email
    assert row.invoice_count == 3
    assert Decimal.eq?(row.total, "300")

    summary = DashboardData.invoice_summary(context.tenant.id)
    assert summary.total_count == 4
    assert summary.overdue_count == 4
    assert Decimal.eq?(summary.total_amount, "400")
    assert Decimal.eq?(summary.overdue_amount, "400")
  end

  test "nested legacy customer references and names resolve without double counting", context do
    reference = "legacy-customer-#{System.unique_integer([:positive])}"

    customer =
      customer!(context.tenant.id, %{"source_id" => reference, "name" => reference})

    legacy_invoice_version!(context, %{"customer_id" => reference})

    legacy_invoice_version!(context, %{
      "customer_id" => nil,
      "customer" => %{"id" => reference}
    })

    legacy_invoice_version!(context, %{"customer_id" => context.customer.name})

    report = report(context, :invoice, ~D[2026-01-31])
    assert report.customer_count == 2
    assert Decimal.eq?(report.total_outstanding, "300")
    row = Enum.find(report.rows, &(&1.customer_id == customer.id))
    assert row.customer_name == customer.name
    assert row.invoice_count == 2
    assert Decimal.eq?(row.total, "200")
    assert Enum.any?(report.rows, &(&1.customer_id == context.customer.id))
  end

  test "unresolved and ambiguous legacy references retain every open invoice", context do
    ambiguous = "ambiguous-#{System.unique_integer([:positive])}"
    customer!(context.tenant.id, %{"source_id" => ambiguous})
    customer!(context.tenant.id, %{"name" => ambiguous})

    references = ["missing-#{System.unique_integer([:positive])}", ambiguous, nil, ""]

    for reference <- references do
      legacy_invoice_version!(context, %{"customer_id" => reference})
    end

    report = report(context, :invoice, ~D[2026-01-31])
    assert Enum.all?(report.rows, &(&1.customer_name == "Unassigned"))
    assert Enum.all?(report.rows, &is_nil(&1.customer_email))
    assert Enum.sum(Enum.map(report.rows, & &1.invoice_count)) == 4
    assert Decimal.eq?(report.total_outstanding, "400")

    assert MapSet.new(Enum.map(report.rows, & &1.customer_id)) == MapSet.new(references)
  end

  test "customer resolution stays in the tenant and UUIDs never fall back to source IDs",
       context do
    other_tenant = TenantsFixtures.tenant_fixture()

    foreign =
      customer!(other_tenant.id, %{
        "source_id" => "foreign-#{System.unique_integer([:positive])}"
      })

    customer!(context.tenant.id, %{"source_id" => foreign.id})
    customer!(context.tenant.id, %{"source_id" => context.customer.id})

    for reference <- [foreign.id, foreign.source_id, context.customer.id] do
      legacy_invoice_version!(context, %{"customer_id" => reference})
    end

    report = report(context, :invoice, ~D[2026-01-31])
    assert Decimal.eq?(report.total_outstanding, "300")
    canonical = Enum.find(report.rows, &(&1.customer_id == context.customer.id))
    assert canonical.customer_name == context.customer.name
    assert canonical.invoice_count == 1

    unassigned = Enum.reject(report.rows, &(&1.customer_id == context.customer.id))
    assert length(unassigned) == 2
    assert Enum.all?(unassigned, &(&1.customer_name == "Unassigned"))
    assert Enum.all?(unassigned, &is_nil(&1.customer_email))
  end

  test "later edits and voids preserve earlier amount, due date and approval", context do
    for kind <- [:invoice, :vendor_bill] do
      document = document!(context, kind)

      payload =
        payload(context, kind)
        |> Map.merge(%{
          "source_id" => document.source_id,
          "source_system" => document.source_system,
          "connection_id" => document.connection_id,
          "total_amount" => "150"
        })

      payload =
        case kind do
          :invoice ->
            Map.merge(payload, %{"balance_due" => "150", "due_at" => "2026-02-20T00:00:00Z"})

          :vendor_bill ->
            Map.merge(payload, %{"amount_remaining" => "150", "due_date" => "2026-02-20"})
        end

      payload =
        Map.put(
          payload,
          if(kind == :invoice, do: "invoice_id", else: "bill_id"),
          document.source_id
        )

      payload =
        Map.update!(payload, "lines", fn [line] ->
          [
            Map.merge(line, %{
              "amount" => "150",
              "unit_amount" => "150",
              "taxable_amount" => "150"
            })
          ]
        end)

      workflow = if kind == :invoice, do: InvoiceWorkflow, else: VendorBillWorkflow

      assert {:ok, result} =
               workflow.process(
                 context.tenant,
                 payload,
                 options(context, :update, ~D[2026-02-15], target_document_id: document.id)
               )

      revised = load(context, kind, result.document_id)
      earlier = report(context, kind, ~D[2026-01-31])
      assert Decimal.eq?(earlier.total_outstanding, "100")
      assert Decimal.eq?(earlier.total_1_30, "100")
      assert_balance(context, kind, ~D[2026-02-28], "150")

      void_opts = options(context, :void, ~D[2026-03-01], target_document_id: revised.id)

      void_result =
        case kind do
          :invoice ->
            InvoiceWorkflow.perform_action(context.tenant, revised, :void, void_opts)

          :vendor_bill ->
            void_payload = Map.merge(payload, %{"approval_status" => "void", "status" => "void"})
            VendorBillWorkflow.process(context.tenant, void_payload, reactor_async?: false)
        end

      assert {:ok, _} = void_result

      assert_balance(context, kind, ~D[2026-02-28], "150")
      void_date = if kind == :invoice, do: ~D[2026-03-31], else: Date.utc_today()
      assert_balance(context, kind, void_date, "0")
    end
  end

  defp document!(context, kind) do
    workflow = if kind == :invoice, do: InvoiceWorkflow, else: VendorBillWorkflow

    assert {:ok, result} =
             workflow.process(
               context.tenant,
               payload(context, kind),
               reactor_async?: false,
               quarantine?: false
             )

    load(context, kind, result.document_id)
  end

  defp customer!(tenant_id, attrs) do
    canonical =
      Map.merge(
        %{
          "source_system" => "manual",
          "source_id" => "customer-#{System.unique_integer([:positive])}",
          "name" => "Customer #{System.unique_integer([:positive])}",
          "currency" => "USD"
        },
        attrs
      )

    Finance.create_canonical_customer!(%{tenant_id: tenant_id, canonical: canonical},
      tenant: tenant_id,
      authorize?: false
    )
  end

  defp legacy_invoice_version!(context, attrs) do
    record = %{
      id: Ecto.UUID.generate(),
      currency: "USD",
      document_date: ~D[2026-01-01],
      effective_date: ~D[2026-01-15]
    }

    assert {:ok, version} =
             Versioning.create_version(record, "finance.invoice", context.tenant.id,
               payload_map: Map.merge(payload(context, :invoice), attrs)
             )

    version
  end

  defp payload(context, kind) do
    source_id = Ecto.UUID.generate()

    common = %{
      "source_id" => source_id,
      "source_system" => "api",
      "connection_id" => context.connection.id,
      "document_number" => source_id,
      "status" => "approved",
      "approval_status" => "approved",
      "payment_status" => "unpaid",
      "currency" => "USD",
      "total_amount" => "100",
      "amount_paid" => "0",
      "document_date" => "2026-01-01",
      "effective_date" => "2026-01-01",
      "lines" => [
        %{
          "line_key" => "history-line",
          "line_ref" => "history-line",
          "line_type" => "product",
          "description" => "Historical service",
          "amount" => "100",
          "quantity" => "1",
          "unit_amount" => "100",
          "account_id" => context.expense.id,
          "tax_amount" => "0",
          "taxable_amount" => "100",
          "tax_rate" => "0",
          "discount_amount" => "0",
          "dimensions" => %{},
          "metadata" => %{}
        }
      ]
    }

    case kind do
      :invoice ->
        Map.merge(common, %{
          "invoice_id" => source_id,
          "customer_id" => context.customer.id,
          "balance_due" => "100",
          "issued_at" => "2026-01-01T00:00:00Z",
          "due_at" => "2026-01-15T00:00:00Z"
        })

      :vendor_bill ->
        Map.merge(common, %{
          "bill_id" => source_id,
          "vendor_id" => context.vendor.id,
          "amount_remaining" => "100",
          "bill_date" => "2026-01-01",
          "due_date" => "2026-01-15"
        })
    end
  end

  defp payment!(context, kind, document_id, amount, date, currency \\ "USD") do
    iso = Date.to_iso8601(date)

    {workflow, resource, payload} =
      case kind do
        :invoice ->
          {PaymentWorkflow, Payment,
           %{
             "amount" => amount,
             "currency" => currency,
             "status" => "completed",
             "customer_id" => context.customer.id,
             "deposit_to_account_id" => context.cash.id,
             "occurred_at" => iso <> "T00:00:00Z",
             "allocations" => [
               %{
                 "invoice_id" => document_id,
                 "amount" => amount,
                 "allocated_at" => iso <> "T00:00:00Z"
               }
             ]
           }}

        :vendor_bill ->
          {BillPaymentWorkflow, BillPayment,
           %{
             "vendor_id" => context.vendor.id,
             "amount" => amount,
             "currency" => currency,
             "status" => "completed",
             "approval_status" => "approved",
             "payment_date" => iso,
             "payment_method" => "ach",
             "allocations" => [
               %{
                 "allocation_id" => Ecto.UUID.generate(),
                 "bill_id" => document_id,
                 "amount" => amount,
                 "allocated_on" => iso
               }
             ]
           }}
      end

    opts =
      options(context, :create, ~D[2026-03-01]) |> Keyword.put(:atomic_payment_application?, true)

    assert {:ok, result} = workflow.process(context.tenant, payload, opts)
    Repo.with_tenant(context.tenant.id, fn -> Repo.get!(resource, result.document_id) end)
  end

  defp options(context, action, date, extra \\ []) do
    provenance =
      [
        surface: :api,
        action: action,
        idempotency_key: Ecto.UUID.generate(),
        accepted_at: DateTime.new!(date, ~T[12:00:00.000000], "Etc/UTC"),
        executor_id: "aging-history-test",
        executor_version: "test-v1",
        executor_digest: String.duplicate("d", 64)
      ] ++ extra

    [
      actor: context.actor,
      actor_provenance: provenance,
      quarantine?: false,
      reactor_async?: false
    ]
  end

  defp load(context, kind, id) do
    resource = if kind == :invoice, do: Invoice, else: VendorBill
    Repo.with_tenant(context.tenant.id, fn -> Repo.get!(resource, id) end)
  end

  defp report(context, :invoice, date), do: ArAging.generate(context.tenant.id, date)
  defp report(context, :vendor_bill, date), do: ApAging.generate(context.tenant.id, date)

  defp assert_balance(context, kind, date, expected) do
    report = report(context, kind, date)
    assert report.historical_complete?
    assert Decimal.eq?(report.total_outstanding, expected)
  end
end

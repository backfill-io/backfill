# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.Form1099Test do
  use Backfill.DataCase, async: false

  alias Backfill.Domains.Ledger
  alias Backfill.Ledger.Reports.Form1099
  alias Backfill.Ledger.Reports.UnsupportedCurrencyError
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Test.TenantRecords

  setup do
    tenant_id = Ecto.UUID.generate()
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    TenantRecords.insert_all(tenant_id, "tenants", [
      %{
        id: dump_uuid!(tenant_id),
        name: "Form 1099 Test",
        slug: "form-1099-#{System.unique_integer([:positive])}",
        functional_currency: "USD",
        currency_capability: "foreign_posting",
        inserted_at: now,
        updated_at: now
      }
    ])

    {:ok, tenant_id: tenant_id, now: now}
  end

  describe "generate/3" do
    test "uses the payment year's inclusive NEC and general MISC thresholds", %{
      tenant_id: tid,
      now: now
    } do
      for {year, limit} <- [{2025, 600}, {2026, 2_000}, {2027, 2_100}] do
        date = Date.new!(year, 12, 31)
        amount = Decimal.new(limit)

        for type <- ["1099-NEC", "1099-MISC"] do
          insert_bill_payment!(tid, now, "below-#{type}", date, "#{limit - 1}.99",
            form_type: type
          )

          insert_bill_payment!(tid, now, "exact-#{type}", date, "#{limit}.00", form_type: type)
        end

        report = Form1099.generate(tid, year)
        assert Decimal.eq?(report.threshold, amount)
        assert report.threshold_warning == nil
        assert report.totals.filable_vendor_count == 2
        assert report.totals.below_threshold_count == 2

        assert Enum.all?(
                 report.rows,
                 &(&1.meets_threshold? == String.starts_with?(&1.vendor_id, "exact-"))
               )
      end
    end

    test "uses separate MISC thresholds and aggregates each category across payment sources", %{
      tenant_id: tid,
      now: now
    } do
      for year <- [2025, 2026, 2027] do
        date = Date.new!(year, 3, 15)
        insert_bill_payment!(tid, now, "writer", date, "9.99", form_type: "1099-MISC-2")
        insert_expense!(tid, now, "writer", date, "0.01", form_type: "1099-MISC-2")
        insert_bill_payment!(tid, now, "settlement", date, "600", form_type: "1099-MISC-10")
        insert_bill_payment!(tid, now, "mixed", date, "599.99", form_type: "1099-MISC-10")
        insert_expense!(tid, now, "mixed", date, "9.99", form_type: "1099-MISC-2")
        insert_expense!(tid, now, "mixed", date, "599", form_type: "1099-MISC-1")
        insert_bill_payment!(tid, now, "legal-fees", date, "600", form_type: "1099-NEC")

        report = Form1099.generate(tid, year)
        by_id = Map.new(report.rows, &{&1.vendor_id, &1})
        assert by_id["writer"].meets_threshold?
        assert [%{label: "Royalties", threshold: threshold}] = by_id["writer"].category_totals
        assert Decimal.eq?(threshold, 10)
        assert by_id["settlement"].meets_threshold?
        assert Decimal.eq?(by_id["settlement"].misc_total, 600)
        assert by_id["legal-fees"].meets_threshold? == (year == 2025)
        refute by_id["mixed"].meets_threshold?
        assert by_id["mixed"].exceptions == []
        assert length(by_id["mixed"].category_totals) == 3
      end
    end

    test "nets refunds against their category before checking reporting thresholds", %{
      tenant_id: tid,
      now: now
    } do
      vendor = insert_vendor!(tid, now, "Writer", metadata: %{"is_1099" => true})
      insert_bill_payment!(tid, now, vendor.id, ~D[2026-01-01], "2000.00")

      insert_expense!(tid, now, vendor.id, ~D[2026-02-01], "12.00",
        transaction_type: "expense",
        form_type: "1099-MISC-2"
      )

      insert_expense!(tid, now, vendor.id, ~D[2026-03-01], "0.01",
        transaction_type: "refund",
        eligible: false
      )

      insert_expense!(tid, now, vendor.id, ~D[2026-04-01], "2.01",
        transaction_type: "refund",
        form_type: "1099-MISC-2"
      )

      report = Form1099.generate(tid, 2026)
      assert [row] = report.rows
      assert Decimal.eq?(row.nec_total, "1999.99")
      assert Decimal.eq?(row.misc_total, "9.99")
      assert Decimal.eq?(row.total, "2009.98")
      assert Decimal.eq?(report.totals.grand, "2009.98")
      assert Decimal.eq?(report.transaction_totals_by_currency["USD"], "2009.98")
      refute Enum.any?(row.category_totals, & &1.meets_threshold?)
      refute row.meets_threshold?
      assert report.totals.filable_vendor_count == 0
      assert report.exceptions == []
      assert Form1099.generate(tid, 2026, include_below_threshold: false).rows == []
    end

    test "subtracts foreign refunds in both transaction and posted functional currency", %{
      tenant_id: tid,
      now: now
    } do
      insert_bill_payment!(tid, now, "consultant", ~D[2026-01-01], "2100.00")

      refund =
        insert_expense!(tid, now, "consultant", ~D[2026-02-01], "100.00",
          transaction_type: "refund",
          currency: "EUR"
        )

      post_refund!(refund, Decimal.new("120.00"))
      report = Form1099.generate(tid, 2026)
      assert [row] = report.rows
      assert [_, %{source: :expense} = payment] = row.payments
      assert Decimal.eq?(payment.native_amount, -100)
      assert Decimal.eq?(payment.amount, -120)
      assert Decimal.eq?(row.transaction_totals_by_currency["EUR"], -100)
      assert Decimal.eq?(report.transaction_totals_by_currency["EUR"], -100)
      assert Decimal.eq?(report.transaction_totals_by_currency["USD"], 2100)
      assert Decimal.eq?(report.totals.grand, 1980)
      assert [%{amount: amount, meets_threshold?: false}] = row.category_totals
      assert Decimal.eq?(amount, 1980)
    end

    test "warns for unverified future years and keeps caller overrides available", %{
      tenant_id: tid,
      now: now
    } do
      report = Form1099.generate(tid, 2099)
      assert report.threshold_warning =~ "unverified"
      assert Decimal.eq?(report.threshold, 2_100)

      insert_bill_payment!(tid, now, "writer", ~D[2027-01-01], "10.00", form_type: "1099-MISC-2")

      for override <- ["10.01", Decimal.new("10.01"), 10.01] do
        assert Form1099.generate(tid, 2027, threshold: override, include_below_threshold: false).rows ==
                 []
      end
    end

    test "joins marked vendors by canonical ID and scoped source ID into a single recipient", %{
      tenant_id: tid,
      now: now
    } do
      vendor =
        insert_vendor!(tid, now, "Consultant",
          tax_id_number: "012345678",
          tax_id_type: "ein",
          metadata: %{"is_1099" => true, "w9_on_file" => true}
        )

      insert_address!(tid, now, vendor.id)

      insert_bill_payment!(tid, now, vendor.id, ~D[2026-05-01], "1500",
        eligible: false,
        source_system: "api"
      )

      insert_expense!(tid, now, vendor.source_id, ~D[2026-05-02], "500", eligible: false)

      insert_expense!(tid, now, vendor.id, ~D[2026-05-02], "300",
        eligible: false,
        form_type: "excluded"
      )

      insert_bill_payment!(tid, now, vendor.source_id, ~D[2026-05-02], "300",
        eligible: false,
        source_system: "other"
      )

      insert_bill_payment!(tid, now, "unmarked", ~D[2026-04-01], "800",
        eligible: false,
        currency: "CAD"
      )

      assert [row] = Form1099.generate(tid, 2026).rows
      assert row.vendor_record_id == vendor.id
      assert row.vendor_name == "Consultant"
      assert row.tin == "**-***5678"
      refute Map.has_key?(row, :tax_id_number)
      assert row.recipient_address.city == "Boston"
      assert row.exceptions == []
      assert row.meets_threshold?
      assert Decimal.eq?(row.total, 2_000)
    end

    test "keeps identical source references from different sources separate", %{
      tenant_id: tid,
      now: now
    } do
      vendor = insert_vendor!(tid, now, "System A", [])

      other =
        insert_vendor!(tid, now, "System B", source_id: vendor.source_id, source_system: "other")

      insert_bill_payment!(tid, now, vendor.source_id, ~D[2027-01-01], "1500")

      insert_bill_payment!(tid, now, vendor.source_id, ~D[2027-01-01], "1500",
        source_system: "other"
      )

      report = Form1099.generate(tid, 2027)
      assert Enum.map(report.rows, & &1.vendor_record_id) == [vendor.id, other.id]
      assert report.totals.filable_vendor_count == 0
    end

    test "uses last four only for display and keeps the missing TIN exception", %{
      tenant_id: tid,
      now: now
    } do
      vendor =
        insert_vendor!(tid, now, "Legacy",
          tax_id_number: "6789",
          metadata: %{
            "tax_id_last4" => "6789",
            "tax_id_type" => "ssn",
            "w9_on_file" => false,
            "has_w9" => true
          }
        )

      insert_bill_payment!(tid, now, vendor.id, ~D[2027-03-01], "2100")
      [row] = Form1099.generate(tid, 2027).rows
      assert row.tin == "**-***6789"
      assert row.tin_type == :ssn
      refute Map.has_key?(row, :tax_id_number)
      assert :missing_tin in row.exceptions
      assert :missing_w9 in row.exceptions
    end

    test "prefers a complete imported TIN over a partial ID and a legacy display hint", %{
      tenant_id: tid,
      now: now
    } do
      vendor =
        insert_vendor!(tid, now, "Importer",
          tax_ids: [
            %{"number" => "1234"},
            %{"value" => "999999999", "type" => "vat"},
            %{"value" => "98-7654321", "country" => "GB"},
            %{"number" => "888888888"},
            %{"value" => "00-0123456"}
          ],
          metadata: %{"tax_id_last4" => "9876", "has_w9" => true}
        )

      insert_bill_payment!(tid, now, vendor.id, ~D[2026-03-01], "2000")
      report = Form1099.generate(tid, 2026)
      [row] = report.rows
      assert row.tin == "**-***3456"
      assert row.tin_type == :ein
      refute Map.has_key?(row, :tax_id_number)
      refute inspect(report, limit: :infinity) =~ "000123456"
      refute inspect(report, limit: :infinity) =~ "00-0123456"
      refute :missing_tin in row.exceptions
      refute :missing_w9 in row.exceptions
    end

    test "only accepts masked TINs for display on the web and PDF" do
      assert Form1099.masked_tin(%{tin: "**-***0001"}) == "**-***0001"

      for value <- ["000123456", "000-12-3456", "3456", "**-***000123456", "**-***123X", nil] do
        refute Form1099.masked_tin(%{tin: value})
      end
    end

    test "excludes card and 1099-K payments before functional currency lookup", %{
      tenant_id: tid,
      now: now
    } do
      vendor = insert_vendor!(tid, now, "Contractor", metadata: %{"is_1099" => true})

      account =
        Ledger.create_canonical_account!(
          %{
            tenant_id: tid,
            source_system: "manual",
            source_id: "test-card",
            name: "Card",
            type: "liability",
            sub_type: "credit_card"
          },
          tenant: tid
        )

      date = ~D[2026-04-10]

      insert_bill_payment!(tid, now, vendor.id, date, "5000",
        payment_method_type: "credit_card",
        currency: "CAD"
      )

      insert_bill_payment!(tid, now, vendor.id, date, "5000", payment_method: "Credit Card")

      insert_expense!(tid, now, vendor.id, date, "5000",
        payment_method: "debit_card",
        eligible: false
      )

      insert_expense!(tid, now, vendor.id, date, "5000", payment_account_id: account.id)
      insert_expense!(tid, now, vendor.id, date, "5000", metadata: %{"1099_k" => true})
      insert_expense!(tid, now, vendor.id, date, "5000", payment_method: "third_party_network")
      insert_expense!(tid, now, vendor.id, date, "400", payment_method: "ach")
      insert_bill_payment!(tid, now, vendor.id, date, "300", payment_method: "check")
      [row] = Form1099.generate(tid, 2026).rows
      assert Decimal.eq?(row.total, 700)
      assert length(row.payments) == 2
      refute row.meets_threshold?
    end

    test "reports backup withholding even below threshold", %{tenant_id: tid, now: now} do
      insert_expense!(tid, now, "withheld", ~D[2027-01-10], "100",
        eligible: false,
        form_type: "excluded",
        metadata: %{"backup_withholding" => true}
      )

      [row] = Form1099.generate(tid, 2027, include_below_threshold: false).rows
      assert row.backup_withholding?
      assert row.meets_threshold?
      assert :missing_tin in row.exceptions
    end

    test "uses cash-basis bill payments and approved expenses only", %{tenant_id: tid, now: now} do
      vendor =
        insert_vendor!(tid, now, "Contractor LLC", tax_id_number: "123456789", tax_id_type: "ein")

      insert_address!(tid, now, vendor.id)

      insert_bill_payment!(tid, now, vendor.source_id, ~D[2025-12-31], "400.00",
        form_type: "1099-NEC"
      )

      insert_expense!(tid, now, vendor.source_id, ~D[2025-06-15], "250.00", form_type: nil)
      insert_bill_payment!(tid, now, vendor.source_id, ~D[2026-01-01], "700.00")

      insert_bill_payment!(tid, now, vendor.source_id, ~D[2025-07-01], "999.00",
        status: "pending"
      )

      insert_bill_payment!(tid, now, vendor.source_id, ~D[2025-08-01], "999.00", status: "void")

      insert_expense!(tid, now, vendor.source_id, ~D[2025-09-01], "999.00",
        approval_status: "draft"
      )

      insert_vendor_bill!(tid, now, vendor.source_id, ~D[2025-05-01], "10000.00")

      report = Form1099.generate(tid, 2025)

      assert report.reporting_currency == "USD"
      assert length(report.rows) == 1
      [row] = report.rows
      assert Decimal.eq?(row.nec_total, Decimal.new("650.00"))
      assert Decimal.eq?(row.misc_total, Decimal.new("0"))
      assert Decimal.eq?(row.total, Decimal.new("650.00"))
      assert row.meets_threshold?
      refute :missing_tin in row.exceptions
      assert Enum.map(row.payments, & &1.source) |> Enum.sort() == [:bill_payment, :expense]
    end

    test "groups NEC and MISC totals with threshold flags", %{tenant_id: tid, now: now} do
      below =
        insert_vendor!(tid, now, "Below Threshold",
          tax_id_number: "111223333",
          tax_id_type: "ssn"
        )

      meets =
        insert_vendor!(tid, now, "Meets Threshold",
          tax_id_number: "223334444",
          tax_id_type: "ein"
        )

      insert_address!(tid, now, below.id)
      insert_address!(tid, now, meets.id)

      insert_bill_payment!(tid, now, below.source_id, ~D[2025-04-01], "599.99",
        form_type: "1099-NEC"
      )

      insert_bill_payment!(tid, now, meets.source_id, ~D[2025-04-01], "600.00",
        form_type: "1099-MISC"
      )

      report = Form1099.generate(tid, 2025)
      assert report.totals.filable_vendor_count == 1
      assert report.totals.below_threshold_count == 1

      below_row = Enum.find(report.rows, &(&1.vendor_name == "Below Threshold"))
      meets_row = Enum.find(report.rows, &(&1.vendor_name == "Meets Threshold"))

      refute below_row.meets_threshold?
      assert meets_row.meets_threshold?
      assert Decimal.eq?(meets_row.misc_total, Decimal.new("600.00"))

      filtered = Form1099.generate(tid, 2025, include_below_threshold: false)
      assert Enum.map(filtered.rows, & &1.vendor_name) == ["Meets Threshold"]
    end

    test "builds exceptions for filable vendors with missing recipient data", %{
      tenant_id: tid,
      now: now
    } do
      ambiguous =
        insert_vendor!(tid, now, "Ambiguous TIN", tax_id_number: "987654321", metadata: %{})

      insert_bill_payment!(tid, now, ambiguous.source_id, ~D[2025-03-01], "700.00")
      insert_bill_payment!(tid, now, "missing-vendor", ~D[2025-03-01], "800.00")

      report = Form1099.generate(tid, 2025, sort_by: :total, sort_dir: :asc)

      ambiguous_row = Enum.find(report.rows, &(&1.vendor_name == "Ambiguous TIN"))
      missing_row = Enum.find(report.rows, &(&1.vendor_id == "missing-vendor"))

      assert ambiguous_row.exceptions == [
               :ambiguous_tin_type,
               :missing_address,
               :missing_w9
             ]

      assert missing_row.exceptions == [
               :missing_recipient_name,
               :missing_tin,
               :missing_address,
               :missing_w9
             ]

      assert report.totals.exception_count == 2
    end

    test "isolates tenants", %{tenant_id: tenant_a, now: now} do
      tenant_b = insert_tenant!(now, "form-1099-other")

      vendor_a =
        insert_vendor!(tenant_a, now, "Tenant A Vendor",
          tax_id_number: "123456789",
          tax_id_type: "ein"
        )

      vendor_b =
        insert_vendor!(tenant_b, now, "Tenant B Vendor",
          tax_id_number: "223456789",
          tax_id_type: "ein"
        )

      insert_bill_payment!(tenant_b, now, vendor_b.source_id, ~D[2025-01-15], "900.00")

      insert_bill_payment!(tenant_a, now, vendor_a.source_id, ~D[2025-01-15], "700.00")

      report = Form1099.generate(tenant_a, 2025)

      assert Enum.map(report.rows, & &1.vendor_name) == ["Tenant A Vendor"]
      assert Decimal.eq?(hd(report.rows).total, Decimal.new("700.00"))
    end

    test "fails closed for non-USD payments", %{tenant_id: tid, now: now} do
      vendor = insert_vendor!(tid, now, "Foreign Vendor", [])

      insert_bill_payment!(tid, now, vendor.source_id, ~D[2025-01-15], "700.00", currency: "CAD")

      assert_raise UnsupportedCurrencyError, ~r/CAD/, fn ->
        Form1099.generate(tid, 2025)
      end
    end
  end

  defp dump_uuid!(uuid), do: Ecto.UUID.dump!(uuid)

  defp insert_tenant!(now, slug_prefix) do
    tenant_id = Ecto.UUID.generate()

    TenantRecords.insert_all(tenant_id, "tenants", [
      %{
        id: dump_uuid!(tenant_id),
        name: "Other 1099 Tenant",
        slug: "#{slug_prefix}-#{System.unique_integer([:positive])}",
        inserted_at: now,
        updated_at: now
      }
    ])

    tenant_id
  end

  defp insert_vendor!(tenant_id, now, name, opts) do
    id = Ecto.UUID.generate()
    source_id = Keyword.get(opts, :source_id, "vendor-#{System.unique_integer([:positive])}")

    TenantRecords.insert_all(tenant_id, "finance_vendors", [
      %{
        id: dump_uuid!(id),
        tenant_id: dump_uuid!(tenant_id),
        source_system: Keyword.get(opts, :source_system, "test"),
        source_id: source_id,
        name: name,
        company_name: Keyword.get(opts, :company_name),
        email: "#{source_id}@example.com",
        tax_ids: Keyword.get(opts, :tax_ids, []),
        tax_id_number: Keyword.get(opts, :tax_id_number),
        tax_id_type: Keyword.get(opts, :tax_id_type),
        metadata: Keyword.get(opts, :metadata, %{"w9_on_file" => true}),
        inserted_at: now,
        updated_at: now
      }
    ])

    %{id: id, source_id: source_id}
  end

  defp insert_address!(tenant_id, now, vendor_id) do
    TenantRecords.insert_all(tenant_id, "finance_addresses", [
      %{
        id: dump_uuid!(Ecto.UUID.generate()),
        tenant_id: dump_uuid!(tenant_id),
        addressable_type: "vendor",
        addressable_id: dump_uuid!(vendor_id),
        address_type: "billing",
        is_default_billing: true,
        is_default_shipping: false,
        line1: "123 Main St",
        city: "Boston",
        state: "MA",
        postal_code: "02110",
        country: "US",
        country_code: "US",
        source_system: "test",
        source_id: "addr-#{System.unique_integer([:positive])}",
        metadata: %{},
        inserted_at: now,
        updated_at: now
      }
    ])
  end

  defp insert_bill_payment!(tenant_id, now, vendor_source_id, payment_date, amount, opts \\ []) do
    TenantRecords.insert_all(tenant_id, "finance_bill_payments", [
      %{
        id: dump_uuid!(Ecto.UUID.generate()),
        tenant_id: dump_uuid!(tenant_id),
        source_system: Keyword.get(opts, :source_system, "test"),
        source_id: "bp-#{System.unique_integer([:positive])}",
        vendor_id: vendor_source_id,
        payment_number: "BP-#{System.unique_integer([:positive])}",
        amount: Decimal.new(amount),
        currency: Keyword.get(opts, :currency, "USD"),
        payment_date: payment_date,
        payment_method: opts[:payment_method],
        payment_method_type: opts[:payment_method_type],
        is_1099_eligible: Keyword.get(opts, :eligible, true),
        form_1099_type: Keyword.get(opts, :form_type, "1099-NEC"),
        approval_status: "approved",
        status: Keyword.get(opts, :status, "completed"),
        metadata: %{},
        inserted_at: now,
        updated_at: now
      }
    ])
  end

  defp insert_expense!(tenant_id, now, vendor_source_id, expense_date, amount, opts) do
    id = Ecto.UUID.generate()

    TenantRecords.insert_all(tenant_id, "finance_expenses", [
      %{
        id: dump_uuid!(id),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: "exp-#{System.unique_integer([:positive])}",
        document_type: "finance.expense",
        expense_number: "EXP-#{System.unique_integer([:positive])}",
        amount: Decimal.new(amount),
        total_amount: Keyword.get(opts, :total_amount),
        currency: Keyword.get(opts, :currency, "USD"),
        document_date: expense_date,
        effective_date: expense_date,
        expense_date: expense_date,
        payment_method: opts[:payment_method],
        payment_account_id: opts[:payment_account_id] && dump_uuid!(opts[:payment_account_id]),
        approval_status: Keyword.get(opts, :approval_status, "approved"),
        vendor_id: vendor_source_id,
        vendor_name: Keyword.get(opts, :vendor_name),
        is_1099_eligible: Keyword.get(opts, :eligible, true),
        form_1099_type: Keyword.get(opts, :form_type, "1099-NEC"),
        payment_method_details: %{},
        metadata: Keyword.get(opts, :metadata, %{}),
        inserted_at: now,
        updated_at: now
      }
    ])

    if type = opts[:transaction_type] do
      TenantRecords.insert!(tenant_id, %CanonicalVersion{
        id: Ecto.UUID.generate(),
        tenant_id: tenant_id,
        document_id: id,
        document_type: "expense",
        currency: Keyword.get(opts, :currency, "USD"),
        total_amount: Decimal.new(amount),
        document_date: expense_date,
        recorded_at: now,
        payload_hash: "expense-#{id}",
        payload: %{"transaction_type" => type},
        latest: true,
        status: :posted,
        version_type: :initial,
        document_status: :active,
        inserted_at: now,
        updated_at: now
      })
    end
  end

  defp post_refund!(version, functional_amount) do
    tid = version.tenant_id
    Backfill.TenantsFixtures.create_default_chart(tid)
    [cash] = Ledger.get_account_by_slot!("cash", tenant: tid)
    [expense] = Ledger.get_account_by_slot!("expense", tenant: tid)

    line = %{
      tenant_id: tid,
      transaction_currency: version.currency,
      functional_currency: "USD",
      exchange_rate: Decimal.div(functional_amount, version.total_amount),
      exchange_rate_date: version.document_date,
      exchange_rate_source: "manual",
      source_version_id: version.id,
      valuation_basis: :current
    }

    Ledger.create_journal_entry!(
      %{
        tenant_id: tid,
        entry_date: version.document_date,
        status: :posted,
        currency: version.currency,
        primary_transaction_currency: version.currency,
        functional_currency: "USD",
        currency_conversion_status: :complete,
        currency_schema_version: 1,
        rate_date: version.document_date,
        rate_provenance: %{"source" => "manual"},
        canonical_document_version_id: version.id,
        canonical_document_id: version.document_id,
        lines: [
          Map.merge(line, %{
            line_number: 1,
            account_id: cash.id,
            debit_amount: version.total_amount,
            transaction_debit_amount: version.total_amount,
            functional_debit_amount: functional_amount
          }),
          Map.merge(line, %{
            line_number: 2,
            account_id: expense.id,
            credit_amount: version.total_amount,
            transaction_credit_amount: version.total_amount,
            functional_credit_amount: functional_amount
          })
        ]
      },
      tenant: tid
    )
  end

  defp insert_vendor_bill!(tenant_id, now, vendor_source_id, bill_date, total_amount) do
    TenantRecords.insert_all(tenant_id, "finance_vendor_bills", [
      %{
        id: dump_uuid!(Ecto.UUID.generate()),
        tenant_id: dump_uuid!(tenant_id),
        source_system: "test",
        source_id: "bill-#{System.unique_integer([:positive])}",
        document_number: "BILL-#{System.unique_integer([:positive])}",
        vendor_id: vendor_source_id,
        approval_status: "approved",
        payment_status: "unpaid",
        currency: "USD",
        total_amount: Decimal.new(total_amount),
        bill_date: bill_date,
        is_1099_eligible: true,
        form_1099_type: "1099-NEC",
        metadata: %{},
        inserted_at: now,
        updated_at: now
      }
    ])
  end
end

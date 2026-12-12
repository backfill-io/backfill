# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Csv.RoundTripTest do
  @moduledoc """
  Per-resource CSV round-trip tests.

  For each contract type, verifies that:
    1. An Ash struct (or equivalent map) serializes to a CSV row via `to_csv_row/1`
    2. The CSV row parses back via `from_csv_row/2`
    3. The parsed result passes `validate/1`
    4. All portable field values survive the round trip
  """
  use ExUnit.Case, async: true

  alias Backfill.Contracts.Surface.{
    Account,
    BankAccount,
    BankTransaction,
    BankTransfer,
    BillPayment,
    CreditMemo,
    Customer,
    Deposit,
    Expense,
    Item,
    JournalEntry,
    Payment,
    SalesReceipt,
    Vendor,
    VendorBill
  }

  # ── Flat resources ──────────────────────────────────────────────────

  describe "Customer CSV round-trip" do
    test "simple customer survives to_csv_row -> from_csv_row" do
      record = %{
        customer_id: "cust-1",
        name: "Acme Corp",
        email: "acme@example.com",
        phone: "555-1234",
        currency: "USD",
        company_name: "Acme",
        description: "A good customer",
        tax_exempt: true,
        balance: Decimal.new("1234.56"),
        address: %{"line1" => "123 Main St", "city" => "Springfield"},
        billing_address: %{},
        shipping_address: %{},
        tax_ids: [%{"type" => "ein", "value" => "12-3456789"}],
        source_system: "api",
        metadata: %{"tier" => "gold"}
      }

      assert_csv_round_trip(Customer, record, [
        {"customer_id", "cust-1"},
        {"name", "Acme Corp"},
        {"email", "acme@example.com"},
        {"tax_exempt", true},
        {"currency", "USD"}
      ])
    end

    test "composite map fields survive JSON serialization" do
      record = %{
        customer_id: "cust-2",
        name: "Nested Co",
        address: %{"line1" => "456 Oak Ave", "state" => "CA", "postal_code" => "90210"},
        tax_ids: [%{"type" => "vat", "value" => "GB123456"}],
        metadata: %{"nested" => %{"deep" => "value"}}
      }

      {csv_row, validated} = csv_round_trip(Customer, record)

      # Composite map survived
      assert validated["address"]["line1"] == "456 Oak Ave"
      assert validated["address"]["state"] == "CA"

      # Array of maps survived
      [tax_id] = validated["tax_ids"]
      assert tax_id["type"] == "vat"

      # Nested metadata survived
      assert validated["metadata"]["nested"]["deep"] == "value"

      # CSV row has JSON-encoded string for map fields
      headers = Customer.csv_headers()
      address_idx = Enum.find_index(headers, &(&1 == "address"))
      assert is_binary(Enum.at(csv_row, address_idx))
      assert Jason.decode!(Enum.at(csv_row, address_idx))["line1"] == "456 Oak Ave"
    end
  end

  describe "Account CSV round-trip" do
    test "account survives round trip" do
      record = %{
        account_id: "acct-1",
        name: "Cash",
        code: "1000",
        type: "asset",
        sub_type: "bank",
        slot: nil,
        description: "Operating cash account",
        active: true,
        parent_name: nil,
        source_system: "qbo"
      }

      assert_csv_round_trip(Account, record, [
        {"name", "Cash"},
        {"code", "1000"},
        {"type", "asset"},
        {"active", true}
      ])
    end
  end

  describe "Vendor CSV round-trip" do
    test "vendor survives round trip" do
      record = %{
        vendor_id: "vend-1",
        name: "Supplies Inc",
        email: "billing@supplies.com",
        phone: nil,
        currency: "USD",
        company_name: "Supplies Inc",
        address: %{"line1" => "789 Industrial Way"},
        tax_ids: [],
        source_system: "csv_upload",
        metadata: %{}
      }

      assert_csv_round_trip(Vendor, record, [
        {"vendor_id", "vend-1"},
        {"name", "Supplies Inc"},
        {"email", "billing@supplies.com"}
      ])
    end
  end

  describe "Payment CSV round-trip" do
    test "payment with decimals survives round trip" do
      record = %{
        payment_id: "pay-1",
        amount: Decimal.new("999.99"),
        currency: "USD",
        status: "completed",
        customer_id: "cust-1",
        invoice_id: "inv-1",
        payment_method: "credit_card",
        occurred_at: ~U[2026-01-15 10:30:00Z],
        deposit_account_id: nil,
        fee_amount: Decimal.new("29.99"),
        net_amount: Decimal.new("970.00"),
        tax_amount: nil,
        exchange_rate: nil,
        reference_number: "REF-001",
        dimensions: %{"class" => "operations"},
        source_system: "stripe",
        metadata: %{}
      }

      assert_csv_round_trip(Payment, record, [
        {"amount", "999.99"},
        {"fee_amount", "29.99"},
        {"net_amount", "970.00"},
        {"status", "completed"}
      ])
    end
  end

  describe "Item CSV round-trip" do
    test "item survives round trip" do
      record = %{
        product_id: "item-1",
        name: "Widget",
        description: "A fine widget",
        sku: "WDG-001",
        active: true,
        type: "good",
        unit_label: "each",
        is_sold: true,
        is_purchased: true,
        track_inventory: true,
        unit_price: Decimal.new("19.99"),
        purchase_cost: Decimal.new("8.50"),
        quantity_on_hand: Decimal.new("150"),
        reorder_point: Decimal.new("25"),
        source_system: "api",
        metadata: %{}
      }

      assert_csv_round_trip(Item, record, [
        {"product_id", "item-1"},
        {"name", "Widget"},
        {"unit_price", "19.99"},
        {"track_inventory", true}
      ])
    end
  end

  describe "Expense CSV round-trip" do
    test "expense with date survives round trip" do
      record = %{
        expense_id: "exp-1",
        expense_number: "EXP-001",
        amount: Decimal.new("250.00"),
        currency: "USD",
        tax_amount: Decimal.new("20.00"),
        expense_date: ~D[2026-02-15],
        approval_status: "approved",
        category: "Office Supplies",
        description: "Printer paper",
        vendor_id: nil,
        vendor_name: "Office Depot",
        expense_account_code: "6900",
        expense_account_id: nil,
        payment_method: "credit_card",
        payment_account_id: nil,
        receipt_url: nil,
        dimensions: %{},
        source_system: "manual",
        metadata: %{}
      }

      assert_csv_round_trip(Expense, record, [
        {"amount", "250.00"},
        {"expense_date", "2026-02-15"},
        {"approval_status", "approved"}
      ])
    end
  end

  describe "BankAccount CSV round-trip" do
    test "bank account survives round trip" do
      record = %{
        bank_account_id: "ba-1",
        institution_name: "Example Bank",
        name: "Operating Account",
        mask: "4321",
        account_type: "checking",
        currency: "USD",
        gl_account_code: "1100",
        current_balance: Decimal.new("50000.00"),
        status: :active,
        source_system: "api",
        metadata: %{}
      }

      assert_csv_round_trip(BankAccount, record, [
        {"institution_name", "Example Bank"},
        {"current_balance", "50000.00"},
        {"account_type", "checking"}
      ])
    end
  end

  describe "BankTransaction CSV round-trip" do
    test "bank transaction survives round trip" do
      record = %{
        transaction_id: "bt-1",
        bank_account_id: "ba-1",
        amount: Decimal.new("-42.50"),
        currency: "USD",
        posted_at: ~U[2026-03-01 14:00:00Z],
        description: "Coffee Shop",
        merchant_name: "Starbucks",
        category: "Meals",
        transaction_type: "expense",
        status: "posted",
        expense_account_code: "7100",
        revenue_account_code: nil,
        transfer_account_code: nil,
        customer_id: nil,
        vendor_id: nil,
        check_number: nil,
        source_system: "api",
        metadata: %{}
      }

      assert_csv_round_trip(BankTransaction, record, [
        {"amount", "-42.50"},
        {"transaction_type", "expense"},
        {"status", "posted"},
        {"merchant_name", "Starbucks"}
      ])
    end
  end

  describe "BillPayment CSV round-trip" do
    test "bill payment survives round trip" do
      record = %{
        payment_id: "bp-1",
        vendor_id: "vend-1",
        bill_id: "bill-1",
        amount: Decimal.new("500.00"),
        currency: "USD",
        payment_date: ~D[2026-03-01],
        payment_method: "check",
        status: "completed",
        source_system: "api",
        metadata: %{}
      }

      assert_csv_round_trip(BillPayment, record, [
        {"amount", "500.00"},
        {"status", "completed"}
      ])
    end
  end

  describe "SalesReceipt CSV round-trip" do
    test "sales receipt survives round trip" do
      record = %{
        receipt_id: "sr-1",
        document_number: "SR-001",
        customer_id: "cust-1",
        customer_name: "Walk-in",
        approval_status: "approved",
        currency: "USD",
        total_amount: Decimal.new("75.00"),
        receipt_date: ~D[2026-03-05],
        description: "Counter sale",
        deposit_account_id: nil,
        source_system: "manual",
        metadata: %{}
      }

      assert_csv_round_trip(SalesReceipt, record, [
        {"total_amount", "75.00"},
        {"approval_status", "approved"}
      ])
    end
  end

  describe "Deposit CSV round-trip" do
    test "deposit survives round trip" do
      record = %{
        deposit_id: "dep-1",
        document_number: "DEP-001",
        status: "deposited",
        currency: "USD",
        total_amount: Decimal.new("5000.00"),
        deposit_date: ~D[2026-03-01],
        memo: "Weekly deposit",
        deposit_to_account_id: "acct-1",
        source_system: "api",
        metadata: %{}
      }

      assert_csv_round_trip(Deposit, record, [
        {"total_amount", "5000.00"},
        {"status", "deposited"}
      ])
    end
  end

  describe "BankTransfer CSV round-trip" do
    test "bank transfer survives round trip" do
      record = %{
        transfer_id: "bt-1",
        transfer_number: "XFR-001",
        amount: Decimal.new("10000.00"),
        currency: "USD",
        transfer_date: ~D[2026-03-01],
        memo: "Monthly transfer",
        from_account_id: "acct-1000",
        to_account_id: "acct-1100",
        from_account_code: "1000",
        to_account_code: "1100",
        status: "approved",
        source_system: "manual",
        metadata: %{}
      }

      assert_csv_round_trip(BankTransfer, record, [
        {"amount", "10000.00"},
        {"from_account_id", "acct-1000"},
        {"to_account_id", "acct-1100"},
        {"from_account_code", "1000"},
        {"to_account_code", "1100"}
      ])
    end
  end

  # ── Line-row documents ────────────────────────────────────────────

  describe "JournalEntry CSV round-trip" do
    test "journal entry line-row survives round trip" do
      record = %{
        entry_number: "JE-001",
        entry_date: ~D[2026-03-01],
        status: "posted",
        memo: "Monthly accrual",
        source_system: "manual",
        account_id: "acct-5000",
        account_code: "5000",
        account_name: "Operating Expenses",
        debit_amount: Decimal.new("1000.00"),
        credit_amount: nil,
        dimensions: %{"department" => "engineering"},
        line_memo: "Software subscriptions"
      }

      assert_csv_round_trip(JournalEntry, record, [
        {"entry_number", "JE-001"},
        {"entry_date", "2026-03-01"},
        {"account_code", "5000"},
        {"debit_amount", "1000.00"}
      ])
    end
  end

  describe "VendorBill CSV round-trip" do
    test "vendor bill with line fields survives round trip" do
      record = %{
        bill_id: "bill-1",
        document_number: "BILL-001",
        vendor_id: "vend-1",
        vendor_name: "Supplies Inc",
        status: "open",
        currency: "USD",
        total_amount: Decimal.new("800.00"),
        bill_date: ~D[2026-03-01],
        due_date: ~D[2026-04-01],
        source_system: "api",
        metadata: %{},
        line_amount: Decimal.new("800.00"),
        line_description: "Office supplies",
        line_account_code: "6900"
      }

      assert_csv_round_trip(VendorBill, record, [
        {"bill_id", "bill-1"},
        {"total_amount", "800.00"},
        {"line_amount", "800.00"},
        {"line_description", "Office supplies"}
      ])
    end
  end

  describe "CreditMemo CSV round-trip" do
    test "credit memo with line fields survives round trip" do
      record = %{
        memo_id: "cm-1",
        document_number: "CM-001",
        customer_id: "cust-1",
        customer_name: "Acme Corp",
        invoice_id: "inv-1",
        status: "applied",
        currency: "USD",
        total_amount: Decimal.new("200.00"),
        amount_applied: Decimal.new("200.00"),
        amount_remaining: Decimal.new("0"),
        issued_at: ~U[2026-03-05 00:00:00Z],
        dimensions: %{},
        source_system: "api",
        metadata: %{},
        line_amount: Decimal.new("200.00"),
        line_description: "Refund for defective item",
        line_account_code: "4900"
      }

      assert_csv_round_trip(CreditMemo, record, [
        {"memo_id", "cm-1"},
        {"total_amount", "200.00"},
        {"line_amount", "200.00"},
        {"status", "applied"}
      ])
    end
  end

  # ── All contracts: structural round-trip ────────────────────────────

  @all_contracts [
    Account,
    BankAccount,
    BankTransaction,
    BankTransfer,
    BillPayment,
    CreditMemo,
    Customer,
    Deposit,
    Expense,
    Item,
    JournalEntry,
    Payment,
    SalesReceipt,
    Vendor,
    VendorBill
  ]

  describe "structural round-trip for all contracts" do
    for contract <- @all_contracts do
      module_name = contract |> Module.split() |> List.last()

      test "#{module_name}: to_csv_row produces correct column count" do
        contract = unquote(contract)
        # Build a minimal record with only required fields
        record = build_minimal_record(contract)
        row = contract.to_csv_row(record)

        assert length(row) == length(contract.csv_headers()),
               "#{inspect(contract)} to_csv_row returned #{length(row)} columns, " <>
                 "expected #{length(contract.csv_headers())}"
      end

      test "#{module_name}: to_csv_row -> from_csv_row produces valid data" do
        contract = unquote(contract)
        record = build_minimal_record(contract)
        row = contract.to_csv_row(record)

        # Zip headers with values to create a row map
        row_map = Enum.zip(contract.csv_headers(), row) |> Map.new()
        result = contract.from_csv_row(row_map)

        assert {:ok, _validated} = result,
               "#{inspect(contract)} from_csv_row failed: #{inspect(result)}"
      end
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────

  defp csv_round_trip(contract, record) do
    csv_row = contract.to_csv_row(record)
    row_map = Enum.zip(contract.csv_headers(), csv_row) |> Map.new()
    {:ok, validated} = contract.from_csv_row(row_map)
    {csv_row, validated}
  end

  defp assert_csv_round_trip(contract, record, expected_pairs) do
    {_csv_row, validated} = csv_round_trip(contract, record)

    for {field, expected_value} <- expected_pairs do
      actual = validated[field]

      assert values_match?(actual, expected_value),
             "Expected #{field} to be #{inspect(expected_value)}, got #{inspect(actual)}"
    end
  end

  # Compare values accounting for type coercion through CSV round-trip.
  # Decimals come back as Decimal structs, dates as Date structs, etc.
  defp values_match?(%Decimal{} = actual, expected) when is_binary(expected) do
    Decimal.equal?(actual, Decimal.new(expected))
  end

  defp values_match?(%Date{} = actual, expected) when is_binary(expected) do
    Date.to_iso8601(actual) == expected
  end

  defp values_match?(%DateTime{} = actual, expected) when is_binary(expected) do
    DateTime.to_iso8601(actual) == expected
  end

  defp values_match?(actual, expected), do: actual == expected

  defp build_minimal_record(contract) do
    contract.fields()
    |> Map.new(fn field -> {field.name, minimal_field_value(field)} end)
  end

  defp minimal_field_value(%{required: true, enum_values: [value | _rest]}), do: value

  defp minimal_field_value(%{required: true, name: name, type: :string})
       when name in [:currency, :functional_currency, :primary_transaction_currency],
       do: "USD"

  defp minimal_field_value(%{required: true, name: name, type: :string}),
    do: "test-#{name}"

  defp minimal_field_value(%{required: true, type: :decimal}), do: Decimal.new("100.00")
  defp minimal_field_value(%{required: true, type: :integer}), do: 1
  defp minimal_field_value(%{required: true, type: :boolean}), do: true
  defp minimal_field_value(%{required: true, type: :date}), do: ~D[2026-01-01]
  defp minimal_field_value(%{required: true, type: :datetime}), do: ~U[2026-01-01 00:00:00Z]
  defp minimal_field_value(%{default: default}) when not is_nil(default), do: default
  defp minimal_field_value(%{type: :map}), do: %{}
  defp minimal_field_value(%{type: {:array, _type}}), do: []
  defp minimal_field_value(_field), do: nil
end

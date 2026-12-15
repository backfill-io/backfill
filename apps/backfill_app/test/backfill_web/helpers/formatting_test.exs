# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.FormattingTest do
  use ExUnit.Case, async: true

  alias BackfillWeb.Helpers.Formatting

  test "payment methods are readable and missing values use the standard placeholder" do
    assert Formatting.format_payment_method("ach") == "ACH"
    assert Formatting.format_payment_method("credit_card") == "Credit Card"
    assert Formatting.format_payment_method("sepa_debit") == "SEPA Debit"
    assert Formatting.format_payment_method("  ") == "—"
    assert Formatting.format_payment_method(nil) == "—"
  end

  describe "format_account/1" do
    test "returns account name when account association is loaded" do
      line = %{account: %{name: "Cash", code: "1000"}}
      assert Formatting.format_account(line) == "Cash"
    end

    test "returns account code when account association has no name" do
      line = %{account: %{code: "1000"}}
      assert Formatting.format_account(line) == "1000"
    end

    test "falls back to account_code snapshot when account not loaded" do
      line = %{account_code: "1000"}
      assert Formatting.format_account(line) == "1000"
    end

    test "returns placeholder for empty map" do
      assert Formatting.format_account(%{}) == "—"
    end

    test "returns placeholder when account is nil" do
      line = %{account: nil, account_code: nil}
      assert Formatting.format_account(line) == "—"
    end

    test "returns placeholder for nil input" do
      assert Formatting.format_account(nil) == "—"
    end

    test "prefers loaded account name over account_code" do
      line = %{account: %{name: "Cash"}, account_code: "1000"}
      assert Formatting.format_account(line) == "Cash"
    end
  end

  describe "truncate_id/1" do
    test "truncates long UUIDs" do
      assert Formatting.truncate_id("550e8400-e29b-41d4-a716-446655440000") == "550e8400..."
    end

    test "returns short IDs unchanged" do
      assert Formatting.truncate_id("abc123") == "abc123"
    end

    test "handles nil" do
      assert Formatting.truncate_id(nil) == "—"
    end

    test "handles exactly 8 characters" do
      assert Formatting.truncate_id("12345678") == "12345678"
    end

    test "truncates IDs longer than 8 characters" do
      assert Formatting.truncate_id("123456789") == "12345678..."
    end
  end

  describe "format_date/1" do
    test "formats Date" do
      assert Formatting.format_date(~D[2025-01-22]) == "Jan 22, 2025"
    end

    test "formats DateTime" do
      assert Formatting.format_date(~U[2025-01-22 10:30:00Z]) == "Jan 22, 2025"
    end

    test "formats NaiveDateTime" do
      assert Formatting.format_date(~N[2025-01-22 10:30:00]) == "Jan 22, 2025"
    end

    test "handles nil" do
      assert Formatting.format_date(nil) == "—"
    end

    test "allows custom nil placeholder" do
      assert Formatting.format_date(nil, nil_placeholder: "N/A") == "N/A"
    end
  end

  describe "format_datetime/1" do
    test "formats DateTime with short format by default" do
      assert Formatting.format_datetime(~U[2025-01-22 14:30:00Z]) == "Jan 22, 2025 14:30"
    end

    test "formats DateTime with long format" do
      assert Formatting.format_datetime(~U[2025-01-22 14:30:00Z], format: :long) ==
               "Jan 22, 2025 02:30 PM"
    end

    test "formats DateTime with time_only format" do
      assert Formatting.format_datetime(~U[2025-01-22 14:30:00Z], format: :time_only) == "14:30"
    end

    test "handles nil" do
      assert Formatting.format_datetime(nil) == "—"
    end
  end

  describe "format_currency/3" do
    test "formats USD amount" do
      assert Formatting.format_currency(Decimal.new("1234.56"), "USD") == "$1,234.56"
    end

    test "formats negative amounts" do
      assert Formatting.format_currency(Decimal.new("-50.00"), "USD") == "-$50.00"
    end

    test "shows a sign for positive amounts when requested" do
      assert Formatting.format_currency(Decimal.new("50.00"), "USD", show_sign: true) == "+$50.00"
      assert Formatting.format_currency(Decimal.new("0.00"), "USD", show_sign: true) == "$0.00"

      assert Formatting.format_currency(Decimal.new("-50.00"), "USD", show_sign: true) ==
               "-$50.00"
    end

    test "formats EUR amount" do
      assert Formatting.format_currency(Decimal.new("100"), "EUR") == "€100.00"
    end

    test "formats GBP amount" do
      assert Formatting.format_currency(Decimal.new("100"), "GBP") == "£100.00"
    end

    test "uses ISO exponents for JPY and KWD" do
      assert Formatting.format_currency(Decimal.new("1234.5"), "JPY") == "¥1,234"
      assert Formatting.format_currency(Decimal.new("1234.5678"), "KWD") == "KWD 1,234.568"
    end

    test "renders malformed legacy currency codes without crashing" do
      assert Formatting.format_currency(Decimal.new("1234.56"), "US$") == "Unknown currency"
      assert Formatting.format_currency(Decimal.new("1234.56"), nil) == "Unknown currency"
    end

    test "formats large amounts with thousands separators" do
      assert Formatting.format_currency(Decimal.new("1234567.89"), "USD") == "$1,234,567.89"
    end

    test "handles nil amount" do
      assert Formatting.format_currency(nil, "USD") == "—"
    end

    test "accepts string amounts" do
      assert Formatting.format_currency("100.50", "USD") == "$100.50"
    end

    test "accepts integer amounts" do
      assert Formatting.format_currency(100, "USD") == "$100.00"
    end
  end

  describe "format_number/1" do
    test "formats integers with thousands separators" do
      assert Formatting.format_number(1_234_567) == "1,234,567"
    end

    test "formats decimals" do
      assert Formatting.format_number(Decimal.new("1234.56")) == "1,234.56"
    end

    test "handles nil" do
      assert Formatting.format_number(nil) == "—"
    end
  end

  describe "format_percentage/2" do
    test "formats decimal as percentage" do
      assert Formatting.format_percentage(Decimal.new("0.15")) == "15%"
    end

    test "formats with decimal places" do
      assert Formatting.format_percentage(Decimal.new("0.156"), decimals: 1) == "15.6%"
    end

    test "handles nil" do
      assert Formatting.format_percentage(nil) == "—"
    end
  end
end

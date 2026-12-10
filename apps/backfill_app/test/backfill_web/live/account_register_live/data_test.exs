# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.AccountRegisterLive.DataTest do
  use ExUnit.Case, async: true

  alias BackfillWeb.AccountRegisterLive.Data

  describe "parse_date/1" do
    test "returns Date for valid ISO8601 string" do
      assert Data.parse_date("2024-01-15") == ~D[2024-01-15]
    end

    test "returns nil for invalid string" do
      assert Data.parse_date("not-a-date") == nil
    end

    test "returns nil for nil" do
      assert Data.parse_date(nil) == nil
    end

    test "returns nil for empty string" do
      assert Data.parse_date("") == nil
    end
  end

  describe "parse_date_result/1" do
    test "returns {:ok, date} for valid ISO8601 string" do
      assert Data.parse_date_result("2024-06-30") == {:ok, ~D[2024-06-30]}
    end

    test "returns {:error, :invalid} for invalid string" do
      assert Data.parse_date_result("nope") == {:error, :invalid}
    end

    test "returns {:error, :invalid} for nil" do
      assert Data.parse_date_result(nil) == {:error, :invalid}
    end

    test "returns {:error, :invalid} for empty string" do
      assert Data.parse_date_result("") == {:error, :invalid}
    end
  end

  describe "show_running_balance?/1" do
    test "returns true for asset type" do
      assert Data.show_running_balance?("asset") == true
    end

    test "returns true for liability type" do
      assert Data.show_running_balance?("liability") == true
    end

    test "returns true for equity type" do
      assert Data.show_running_balance?("equity") == true
    end

    test "returns false for expense type" do
      assert Data.show_running_balance?("expense") == false
    end

    test "returns false for revenue type" do
      assert Data.show_running_balance?("revenue") == false
    end

    test "returns false for nil" do
      assert Data.show_running_balance?(nil) == false
    end
  end

  describe "is_cash_account?/1" do
    test "returns true for bank sub_type" do
      account = %{sub_type: "bank"}
      assert Data.is_cash_account?(account) == true
    end

    test "returns true for credit_card sub_type" do
      account = %{sub_type: "credit_card"}
      assert Data.is_cash_account?(account) == true
    end

    test "returns false for other sub_type" do
      account = %{sub_type: "accounts_receivable"}
      assert Data.is_cash_account?(account) == false
    end

    test "returns falsy for nil account" do
      refute Data.is_cash_account?(nil)
    end
  end

  describe "default_set_balance_form/0" do
    test "returns map with empty balance and today's date" do
      form = Data.default_set_balance_form()
      assert form["balance"] == ""
      assert form["as_of_date"] == Date.to_iso8601(Date.utc_today())
    end
  end
end

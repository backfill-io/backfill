# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.PaymentLive.FormTest do
  @moduledoc """
  Unit tests for PaymentLive.Form helper module.
  Tests allocation calculations, status classes, and form data helpers.
  """
  use ExUnit.Case, async: true

  alias BackfillWeb.Canonical.PaymentLive.Form

  describe "total_allocated/1" do
    test "returns zero for empty allocations" do
      assert Decimal.eq?(Form.total_allocated(%{}), Decimal.new(0))
    end

    test "sums single allocation" do
      allocations = %{"inv-1" => "100.00"}
      assert Decimal.eq?(Form.total_allocated(allocations), Decimal.new("100.00"))
    end

    test "sums multiple allocations" do
      allocations = %{
        "inv-1" => "100.00",
        "inv-2" => "250.50",
        "inv-3" => "49.50"
      }

      assert Decimal.eq?(Form.total_allocated(allocations), Decimal.new("400.00"))
    end

    test "handles nil values gracefully" do
      allocations = %{"inv-1" => "100.00", "inv-2" => nil}
      assert Decimal.eq?(Form.total_allocated(allocations), Decimal.new("100.00"))
    end

    test "handles empty string values" do
      allocations = %{"inv-1" => "200.00", "inv-2" => ""}
      assert Decimal.eq?(Form.total_allocated(allocations), Decimal.new("200.00"))
    end
  end

  describe "unapplied_amount/2" do
    test "returns full amount when no allocations" do
      result = Form.unapplied_amount(%{}, "500.00")
      assert Decimal.eq?(result, Decimal.new("500.00"))
    end

    test "returns difference between payment and allocations" do
      allocations = %{"inv-1" => "200.00"}
      result = Form.unapplied_amount(allocations, "500.00")
      assert Decimal.eq?(result, Decimal.new("300.00"))
    end

    test "returns zero when fully allocated" do
      allocations = %{"inv-1" => "300.00", "inv-2" => "200.00"}
      result = Form.unapplied_amount(allocations, "500.00")
      assert Decimal.eq?(result, Decimal.new("0"))
    end

    test "returns zero when over-allocated (clamped)" do
      allocations = %{"inv-1" => "600.00"}
      result = Form.unapplied_amount(allocations, "500.00")
      assert Decimal.eq?(result, Decimal.new("0"))
    end

    test "handles nil payment amount" do
      result = Form.unapplied_amount(%{}, nil)
      assert Decimal.eq?(result, Decimal.new("0"))
    end
  end

  describe "allocation_status_class/2" do
    test "returns muted style when no allocations" do
      assert Form.allocation_status_class(%{}, "500.00") =~ "60"
    end

    test "returns error style when over-allocated" do
      allocations = %{"inv-1" => "600.00"}
      assert Form.allocation_status_class(allocations, "500.00") =~ "error"
    end

    test "returns success style when exactly allocated" do
      allocations = %{"inv-1" => "500.00"}
      assert Form.allocation_status_class(allocations, "500.00") =~ "success"
    end

    test "returns warning style when partially allocated" do
      allocations = %{"inv-1" => "200.00"}
      assert Form.allocation_status_class(allocations, "500.00") =~ "warning"
    end
  end

  describe "default_payment_form_data/0" do
    test "returns map with expected keys" do
      data = Form.default_payment_form_data("USD")

      assert Map.has_key?(data, "amount")
      assert Map.has_key?(data, "currency")
      assert Map.has_key?(data, "payment_method")
      assert Map.has_key?(data, "occurred_at")
      assert Map.has_key?(data, "customer_id")
      assert Map.has_key?(data, "reference_number")
    end

    test "defaults currency to USD" do
      data = Form.default_payment_form_data("USD")
      assert data["currency"] == "USD"
    end

    test "sets occurred_at to today" do
      data = Form.default_payment_form_data("USD")
      assert data["occurred_at"] == Date.to_iso8601(Date.utc_today())
    end

    test "starts with empty amount" do
      data = Form.default_payment_form_data("USD")
      assert data["amount"] == ""
    end
  end
end

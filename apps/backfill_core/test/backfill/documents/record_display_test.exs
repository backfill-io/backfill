# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Documents.RecordDisplayTest do
  use ExUnit.Case, async: true

  alias Backfill.Documents.RecordDisplay
  alias Backfill.Provenance.PaymentCommandIdentity

  @id "5762585e-0102-4321-8888-123456789012"

  test "uses the same number for resource fields and projected rows" do
    receipt = %{id: @id, document_number: " SR-01 ", receipt_number: "R-01", source_id: "feed-01"}
    assert RecordDisplay.label(receipt) == "SR-01"
    assert RecordDisplay.label(%{receipt | document_number: " \t "}) == "R-01"

    for field <- ~w(document_number receipt_number expense_number transfer_number
                    payment_number entry_number reference_number check_number) do
      assert RecordDisplay.label(%{field => "001", "source_id" => "feed"}) == "001"
    end

    assert RecordDisplay.label(%{name: "Acme", source_id: "customer-4"}) == "Acme"
  end

  test "uses the payment version reference before metadata and source ID" do
    payment = %{
      type: "payment",
      source_id: "pay_42",
      metadata: %{"reference_number" => "Check 499"}
    }

    assert RecordDisplay.label(payment, reference_number: "Check 500") == "Check 500"
    assert RecordDisplay.label(payment, reference_number: nil) == "Check 499"
    assert RecordDisplay.label(%{payment | metadata: %{}}) == "pay_42"
    assert RecordDisplay.label(%{payment | type: "expense"}) == "pay_42"
  end

  test "ignores unloaded fields and keeps imported source identifiers out of number-only fields" do
    record = %{
      document_number: %Ash.NotLoaded{},
      receipt_number: %Ash.ForbiddenField{},
      metadata: %Ash.NotLoaded{},
      source_id: "api-merchant-42"
    }

    assert is_nil(RecordDisplay.number(record))
    assert RecordDisplay.reference(record) == "api-merchant-42"
    assert RecordDisplay.label(record) == "api-merchant-42"
  end

  test "uses available details instead of generated identifiers, including on partial records" do
    for technical <- [
          @id,
          "manual-#{@id}",
          "5762585e...",
          "5762585e…",
          String.duplicate("a", 32),
          "BANK-#{@id}",
          "bank-transaction:#{@id}:payment",
          "manual-1736474827034",
          PaymentCommandIdentity.generated_source_id(:ui, "test"),
          PaymentCommandIdentity.generated_source_id(:api, "test")
        ] do
      record = %{
        document_number: technical,
        source_id: technical,
        customer_name: "Acme",
        receipt_date: ~D[2026-12-14],
        total_amount: Decimal.new("125"),
        currency: "USD"
      }

      assert is_nil(RecordDisplay.reference(record))
      assert RecordDisplay.label(record) == "Acme · Dec 14, 2026 · USD 125.00"
    end

    assert RecordDisplay.label(%{
             "occurred_at" => "2026-01-17T23:14:00Z",
             "amount" => "808",
             "currency" => "JPY"
           }) == "Jan 17, 2026 · JPY 808"

    assert RecordDisplay.label(%{vendor_name: "Studio", total_amount: %Ash.NotLoaded{}}) ==
             "Studio"

    assert RecordDisplay.label(%{id: @id, source_id: @id}) == "5762585e..."
    assert RecordDisplay.label(%{}) == "—"
  end

  test "keeps descriptions compact and omits amounts already shown alongside a label" do
    record = %{description: "Shop\n  supplies", amount: 20, currency: "USD"}
    assert RecordDisplay.label(record, include_amount: false) == "Shop supplies"

    assert RecordDisplay.label(%{memo: String.duplicate("x", 100)}) ==
             String.duplicate("x", 79) <> "…"

    reversal = %{
      entry_number: "REV-#{@id}",
      memo: "Reversal of #{@id}",
      entry_date: ~D[2026-02-10]
    }

    assert RecordDisplay.label(reversal) == "Reversal · Feb 10, 2026"
    assert RecordDisplay.label(%{reversal | entry_number: "REV-JE-112"}) == "REV-JE-112"
  end
end

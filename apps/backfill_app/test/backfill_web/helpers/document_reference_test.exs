# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Helpers.DocumentReferenceTest do
  use ExUnit.Case, async: true

  alias BackfillWeb.Helpers.DocumentReference

  test "generated source IDs and UUID fragments never become labels" do
    id = Ecto.UUID.generate()
    fragment = String.slice(id, 0, 8)

    for value <- [
          nil,
          "  ",
          id,
          "manual-#{id}",
          "#{fragment}..",
          "#{fragment}…",
          "manual-1736474827034",
          "bank-transaction:#{id}:payment",
          "ui-" <> String.duplicate("b", 64)
        ] do
      assert DocumentReference.visible(value) == nil

      assert DocumentReference.label(%{source_id: value, bill_date: ~D[2026-05-02]}, :vendor_bill) ==
               "Bill · May 02, 2026"
    end
  end

  test "payment titles and labels prefer the version reference, then readable metadata" do
    payment = %{
      type: "payment",
      source_id: "provider-123",
      metadata: %{"reference_number" => "CHECK-2"}
    }

    assert DocumentReference.title(payment, :payment, reference_number: "CHECK-3") ==
             "Payment • CHECK-3"

    assert DocumentReference.label(payment, :payment, reference_number: Ecto.UUID.generate()) ==
             "CHECK-2"
  end

  test "prefer real business references and preserve readable source IDs" do
    assert DocumentReference.label(%{payment_number: " BP-123 ", source_id: "A1"}, :bill_payment) ==
             "BP-123"

    assert DocumentReference.label(
             %{"document_number" => "", "source_id" => "ui-order-23"},
             :vendor_credit
           ) == "ui-order-23"

    assert DocumentReference.label(nil, :payment) == "Payment"
  end
end

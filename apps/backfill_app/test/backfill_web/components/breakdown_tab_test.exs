# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.BreakdownTabTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Backfill.Resources.Finance.Payment
  alias BackfillWeb.Components.BreakdownTab

  defp empty_breakdown do
    %{
      payments: [],
      refund_receipts: [],
      stripe_fees: [],
      disputes: [],
      adjustments: [],
      transfers: [],
      payout_reversals: [],
      application_fees: [],
      topups: [],
      reserve_transactions: [],
      contributions: []
    }
  end

  defp base_payout(overrides \\ %{}) do
    Map.merge(
      %{
        id: "po_123",
        amount: Decimal.new("1000.00"),
        gross_amount: Decimal.new("1100.00"),
        currency: "usd",
        reconciled: true,
        metadata: %{}
      },
      overrides
    )
  end

  defp payment_record(overrides \\ %{}) do
    Map.merge(
      %{
        id: "ch_abc",
        source_id: "ch_abc",
        amount: Decimal.new("500.00"),
        status: "succeeded",
        occurred_at: ~U[2025-01-15 10:00:00Z],
        inserted_at: ~U[2025-01-15 10:00:00Z]
      },
      overrides
    )
  end

  defp fee_record(overrides \\ %{}) do
    Map.merge(
      %{
        id: "fee_xyz",
        source_id: "fee_xyz",
        amount: Decimal.new("-25.00"),
        fee_type: "stripe_fee",
        inserted_at: ~U[2025-01-15 10:00:00Z]
      },
      overrides
    )
  end

  defp refund_record(overrides \\ %{}) do
    Map.merge(
      %{
        id: "re_abc",
        source_id: "re_abc",
        total_amount: Decimal.new("-50.00"),
        status: "succeeded",
        refund_date: ~D[2025-01-16],
        inserted_at: ~U[2025-01-16 10:00:00Z]
      },
      overrides
    )
  end

  describe "render/1 clause routing" do
    test "unreconciled payout shows 'Not yet reconciled'" do
      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(%{reconciled: false}),
          breakdown: nil
        )

      assert html =~ "Not yet reconciled"
    end

    test "manual payout shows 'Manual payout'" do
      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(%{reconciled: false, metadata: %{"automatic" => false}}),
          breakdown: nil
        )

      assert html =~ "Manual payout"
    end

    test "nil breakdown shows loading spinner" do
      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(),
          breakdown: nil
        )

      assert html =~ "loading-spinner"
    end
  end

  describe "verification bar" do
    test "balanced verification shows 'Balanced' badge" do
      breakdown = %{
        empty_breakdown()
        | payments: [payment_record(%{amount: Decimal.new("1100.00")})]
      }

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(),
          breakdown: breakdown
        )

      assert html =~ "Balanced"
    end

    test "discrepancy shows warning with amount" do
      breakdown = %{
        empty_breakdown()
        | payments: [payment_record(%{amount: Decimal.new("900.00")})]
      }

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(),
          breakdown: breakdown
        )

      assert html =~ "Discrepancy"
    end

    test "shows expected gross, computed gross, expected net" do
      breakdown = %{
        empty_breakdown()
        | payments: [payment_record(%{amount: Decimal.new("1100.00")})]
      }

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(),
          breakdown: breakdown
        )

      assert html =~ "Expected Gross"
      assert html =~ "Computed Gross"
      assert html =~ "Expected Net"
    end

    test "zero records shows 'No constituent records'" do
      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(),
          breakdown: empty_breakdown()
        )

      assert html =~ "No constituent records"
    end
  end

  describe "category rendering" do
    test "shows a payment reference and refund number while keeping the payment route" do
      payment = struct!(Payment, payment_record(%{metadata: %{"reference_number" => "CHECK-24"}}))

      breakdown = %{
        empty_breakdown()
        | payments: [payment],
          refund_receipts: [refund_record(%{document_number: "RF-13"})]
      }

      html = render_component(&BreakdownTab.render/1, payout: base_payout(), breakdown: breakdown)

      assert html =~ ~s(href="/payments/ch_abc")
      assert html =~ "CHECK-24"
      assert html =~ "RF-13"
    end

    test "refunds without a status or refund date show a dash and the insertion date" do
      refund = refund_record(%{status: nil, refund_date: nil})
      breakdown = %{empty_breakdown() | refund_receipts: [refund]}

      row =
        render_component(&BreakdownTab.render/1, payout: base_payout(), breakdown: breakdown)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#breakdown-refunds tbody tr")

      cells = Enum.map(LazyHTML.query(row, "td"), &String.trim(LazyHTML.text(&1)))
      assert cells == ["re_abc", "-$50.00", "-", "Jan 16, 2025"]
      assert Enum.empty?(LazyHTML.query(row, "a"))
    end

    test "renders category with label and count" do
      breakdown = %{
        empty_breakdown()
        | payments: [payment_record(), payment_record(%{id: "ch_def", source_id: "ch_def"})]
      }

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(%{gross_amount: Decimal.new("1000.00")}),
          breakdown: breakdown
        )

      assert html =~ "Charges &amp; Payments"
      assert html =~ "2"
    end

    test "renders record rows with source ID and amount" do
      breakdown = %{empty_breakdown() | payments: [payment_record()]}

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(%{gross_amount: Decimal.new("500.00")}),
          breakdown: breakdown
        )

      assert html =~ "ch_abc"
    end

    test "hides empty categories" do
      breakdown = %{empty_breakdown() | payments: [payment_record()]}

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(%{gross_amount: Decimal.new("500.00")}),
          breakdown: breakdown
        )

      refute html =~ "Disputes"
    end

    test "renders multiple categories in correct order" do
      breakdown = %{
        empty_breakdown()
        | payments: [payment_record()],
          refund_receipts: [refund_record()],
          stripe_fees: [fee_record()]
      }

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(%{gross_amount: Decimal.new("500.00")}),
          breakdown: breakdown
        )

      payments_pos = :binary.match(html, "Charges") |> elem(0)
      refunds_pos = :binary.match(html, "Refunds") |> elem(0)
      fees_pos = :binary.match(html, "Stripe Fees") |> elem(0)

      assert payments_pos < refunds_pos
      assert refunds_pos < fees_pos
    end
  end

  describe "data accuracy" do
    test "records with nil amounts are handled" do
      breakdown = %{empty_breakdown() | payments: [payment_record(%{amount: nil})]}

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(),
          breakdown: breakdown
        )

      # Should not crash
      assert html =~ "Charges"
    end

    test "large category (20+ records) starts collapsed" do
      records = for i <- 1..25, do: payment_record(%{id: "ch_#{i}", source_id: "ch_#{i}"})
      breakdown = %{empty_breakdown() | payments: records}

      html =
        render_component(&BreakdownTab.render/1,
          payout: base_payout(%{gross_amount: Decimal.new("12500.00")}),
          breakdown: breakdown
        )

      assert html =~ "hidden"
    end
  end
end

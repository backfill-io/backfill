# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.RefundReceiptDetailDateTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.FinanceFixtures

  setup [:register_and_log_in_user]

  test "refund receipt details prefer the refund date", ctx do
    assert displayed_date(ctx, ~U[2026-07-21 12:00:00.000000Z]) == "Jul 21, 2026"
  end

  test "refund receipt details fall back to the document date", ctx do
    assert displayed_date(ctx, nil) == "Jul 15, 2026"
  end

  defp displayed_date(%{conn: conn, tenant: tenant}, refund_date) do
    receipt =
      FinanceFixtures.create_refund_receipt!(
        %{
          tenant_id: tenant.id,
          source_system: "test",
          source_id: Ecto.UUID.generate(),
          currency: "USD",
          total_amount: Decimal.new("12.00"),
          document_date: ~D[2026-07-15],
          refund_date: refund_date
        },
        tenant: tenant.id,
        actor: conn.assigns.actor
      )

    {:ok, _view, html} = live(conn, ~p"/refund-receipts/#{receipt.id}")
    rows = html |> LazyHTML.from_fragment() |> LazyHTML.query("#refund-receipt-show dl > div")

    [value] =
      for row <- rows,
          row |> LazyHTML.query("dt") |> LazyHTML.text() |> String.trim() == "Refund Date" do
        row |> LazyHTML.query("dt + dd") |> LazyHTML.text() |> String.trim()
      end

    value
  end
end

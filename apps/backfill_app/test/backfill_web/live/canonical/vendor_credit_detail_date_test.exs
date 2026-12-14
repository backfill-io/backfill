# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditDetailDateTest do
  use BackfillWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Backfill.FinanceFixtures

  setup [:register_and_log_in_user]

  test "vendor credit details prefer the credit date and fall back to the document date", ctx do
    assert displayed_date(ctx, ~D[2026-07-21]) == "Jul 21, 2026"
    assert displayed_date(ctx, nil) == "Jul 15, 2026"
  end

  defp displayed_date(%{conn: conn, tenant: tenant}, credit_date) do
    credit =
      FinanceFixtures.create_vendor_credit!(
        %{
          tenant_id: tenant.id,
          currency: "USD",
          total_amount: Decimal.new("12.00"),
          document_date: ~D[2026-07-15],
          credit_date: credit_date
        },
        tenant: tenant.id,
        actor: conn.assigns.actor
      )

    {:ok, _view, html} = live(conn, ~p"/vendor-credits/#{credit.id}")
    rows = html |> LazyHTML.from_fragment() |> LazyHTML.query("#vendor-credit-show dl > div")

    [value] =
      for row <- rows,
          row |> LazyHTML.query("dt") |> LazyHTML.text() |> String.trim() == "Credit Date" do
        row |> LazyHTML.query("dt + dd") |> LazyHTML.text() |> String.trim()
      end

    value
  end
end

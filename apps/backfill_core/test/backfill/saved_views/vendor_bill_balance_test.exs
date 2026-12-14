# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.VendorBillBalanceTest do
  use Backfill.DataCase

  import Backfill.FinanceFixtures
  import Backfill.SavedViewsFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.Connectors.Csv.Parser
  alias Backfill.Csv.ExportFile
  alias Backfill.SavedViews.DatasetExecutor

  test "vendor bill balances preserve partial payments and paid zeroes in datasets and streamed CSV" do
    tenant = tenant_fixture()

    for {number, status, paid, remaining} <- [
          {"BILL-PARTIAL", :partially_paid, "83.35", "42.25"},
          {"BILL-PAID", :paid, "125.60", "0.00"}
        ] do
      create_canonical_vendor_bill!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: number,
          document_number: number,
          vendor_id: "vendor-1",
          bill_date: ~D[2026-07-16],
          approval_status: :approved,
          payment_status: status,
          currency: "USD",
          total_amount: Decimal.new("125.60"),
          amount_paid: Decimal.new(paid),
          amount_remaining: Decimal.new(remaining)
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    view = saved_view_fixture(%{tenant_id: tenant.id, scope: :vendor_bills})
    expected = %{"BILL-PARTIAL" => "42.25", "BILL-PAID" => "0"}

    assert {:ok, %{rows: rows, total_count: 2}} = DatasetExecutor.execute(view, tenant.id)
    assert bill_balances(rows) == expected

    actor = Actor.for_api_client(tenant, scopes: ["reports:read"])
    assert {:ok, _id, file, 2} = DatasetExecutor.export(view, actor, "vendor_bills")
    path = Path.join([hd(ExportFile.base_dirs([])), tenant.id, file])
    on_exit(fn -> File.rm(path) end)

    exported = path |> Parser.stream_rows() |> Enum.map(&elem(&1, 1))
    assert bill_balances(exported) == expected
  end

  defp bill_balances(rows) do
    Map.new(rows, fn row ->
      {row["document_number"], decimal(row["amount_remaining"])}
    end)
  end

  defp decimal(value) when value in [nil, ""], do: nil

  defp decimal(value),
    do: value |> Decimal.new() |> Decimal.normalize() |> Decimal.to_string(:normal)
end

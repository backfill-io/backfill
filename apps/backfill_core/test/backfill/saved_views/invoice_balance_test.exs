# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.InvoiceBalanceTest do
  use Backfill.DataCase

  import Backfill.FinanceFixtures
  import Backfill.SavedViewsFixtures
  import Backfill.TenantsFixtures

  alias Backfill.Actor
  alias Backfill.Connectors.Csv.Parser
  alias Backfill.Csv.ExportFile
  alias Backfill.SavedViews.DatasetExecutor

  test "invoice balances preserve partial payments and paid zeroes in datasets and streamed CSV" do
    tenant = tenant_fixture()

    for {number, status, paid, remaining} <- [
          {"INV-PARTIAL", :partially_paid, "14.75", "75.25"},
          {"INV-PAID", :paid, "90.00", "0.00"}
        ] do
      create_canonical_invoice!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: number,
          document_number: number,
          document_type: "finance.invoice",
          document_date: ~D[2026-07-02],
          due_date: ~D[2026-07-16],
          subsidiary_id: "sub-main",
          recorded_at: ~U[2026-07-02 12:00:00Z],
          approval_status: :approved,
          payment_status: status,
          currency: "USD",
          total_amount: Decimal.new("90.00"),
          amount_paid: Decimal.new(paid),
          balance_due: Decimal.new(remaining)
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    view = saved_view_fixture(%{tenant_id: tenant.id, scope: :invoices})
    expected = %{"INV-PARTIAL" => "75.25", "INV-PAID" => "0"}

    assert {:ok, %{rows: rows, total_count: 2}} = DatasetExecutor.execute(view, tenant.id)
    assert invoice_balances(rows) == expected

    actor = Actor.for_api_client(tenant, scopes: ["reports:read"])
    assert {:ok, _id, file, 2} = DatasetExecutor.export(view, actor, "invoices")
    path = Path.join([hd(ExportFile.base_dirs([])), tenant.id, file])
    on_exit(fn -> File.rm(path) end)

    exported = path |> Parser.stream_rows() |> Enum.map(&elem(&1, 1))
    assert invoice_balances(exported) == expected

    for row <- rows ++ exported do
      assert row["due_date"] == "2026-07-16"
      assert row["subsidiary_id"] == "sub-main"
    end
  end

  defp invoice_balances(rows) do
    Map.new(rows, fn row ->
      {row["document_number"], decimal(row["balance_due"])}
    end)
  end

  defp decimal(value) when value in [nil, ""], do: nil

  defp decimal(value),
    do: value |> Decimal.new() |> Decimal.normalize() |> Decimal.to_string(:normal)
end

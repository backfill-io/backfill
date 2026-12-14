# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.SavedViews.DatasetDateFiltersTest do
  use Backfill.DataCase

  alias Backfill.Csv.ExportFile
  alias Backfill.SavedViews.DatasetExecutor

  import Backfill.FinanceFixtures
  import Backfill.TenantsFixtures

  @ranges [
    %{"from" => "2026-04-02", "to" => "2026-04-02"},
    %{"date_from" => "2026-04-02", "date_to" => "2026-04-02"}
  ]

  # Filtering on the bill, expense or credit date reverses membership.
  @dates [
    {"before", ~D[2026-04-01], ~D[2026-04-02]},
    {"inside", ~D[2026-04-02], ~D[2026-04-03]},
    {"after", ~D[2026-04-03], ~D[2026-04-02]}
  ]

  test "vendor bills are selected and displayed by document date" do
    tenant = tenant_fixture()

    for {number, document_date, bill_date} <- @dates do
      create_canonical_vendor_bill!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: number,
          document_number: number,
          vendor_id: "vendor",
          currency: "USD",
          total_amount: Decimal.new("10.00"),
          document_date: document_date,
          bill_date: bill_date
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    for filters <- @ranges do
      rows = selected_rows(tenant, :vendor_bills, filters)
      assert Enum.map(rows, & &1["document_number"]) == ["inside"]
      assert hd(rows)["document_date"] == "2026-04-02"
    end

    view = %{scope: :vendor_bills, filters: %{"from" => "2026-04-02"}}

    assert {:ok, %{rows: [%{"document_number" => "after"}], total_count: 2}} =
             DatasetExecutor.execute(view, tenant.id, limit: 1)

    assert {:ok, %{rows: [%{"document_number" => "inside"}]}} =
             DatasetExecutor.execute(view, tenant.id, limit: 1, offset: 1)
  end

  test "expenses are selected by document date even when the expense date differs" do
    tenant = tenant_fixture()

    for {description, document_date, expense_date} <- @dates do
      create_expense!(
        %{
          tenant_id: tenant.id,
          description: description,
          amount: Decimal.new("10.00"),
          document_date: document_date,
          expense_date: expense_date
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    for filters <- @ranges do
      assert [%{"description" => "inside", "merchant" => nil, "payment_method" => nil} = row] =
               selected_rows(tenant, :expenses, filters)

      assert Decimal.equal?(Decimal.new(row["amount"]), Decimal.new("10.00"))
    end
  end

  test "vendor credits are selected by document date even when the credit date differs" do
    tenant = tenant_fixture()

    for {number, document_date, credit_date} <- @dates do
      create_vendor_credit!(
        %{
          tenant_id: tenant.id,
          document_number: number,
          currency: "USD",
          total_amount: Decimal.new("10.00"),
          document_date: document_date,
          credit_date: credit_date
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    for filters <- @ranges do
      rows = selected_rows(tenant, :vendor_credits, filters)
      assert Enum.map(rows, & &1["document_number"]) == ["inside"]
    end
  end

  test "credit memos include the entire UTC issue day and exclude undated memos" do
    tenant = tenant_fixture()

    for {number, issued_at} <- [
          {"before", ~U[2026-04-01 23:59:59.999999Z]},
          {"start", ~U[2026-04-02 00:00:00Z]},
          {"end", ~U[2026-04-02 23:59:59.999999Z]},
          {"after", ~U[2026-04-03 00:00:00Z]},
          {"undated", nil}
        ] do
      create_canonical_credit_memo!(
        %{
          tenant_id: tenant.id,
          source_system: "api",
          source_id: number,
          document_number: number,
          currency: "USD",
          total_amount: Decimal.new("10.00"),
          document_date: ~D[2026-04-02],
          issued_at: issued_at
        },
        tenant: tenant.id,
        authorize?: false
      )
    end

    for filters <- @ranges do
      rows = selected_rows(tenant, :credit_memos, filters)
      assert Enum.sort(Enum.map(rows, & &1["document_number"])) == ["end", "start"]
    end

    rows = selected_rows(tenant, :credit_memos, %{"date_from" => "2000-01-01"})
    assert Enum.sort(Enum.map(rows, & &1["document_number"])) == ~w(after before end start)
  end

  defp selected_rows(tenant, scope, filters) do
    view = %{scope: scope, tenant_id: tenant.id, filters: filters}
    actor = Backfill.Actor.for_api_client(tenant, scopes: ["reports:read"])
    assert {:ok, %{rows: rows, total_count: count}} = DatasetExecutor.execute(view, tenant.id)
    assert count == length(rows)

    assert {:ok, _id, name, ^count} = DatasetExecutor.export(view, actor, "dates")
    path = Path.join([hd(ExportFile.base_dirs([])), tenant.id, name])
    on_exit(fn -> File.rm(path) end)
    assert File.read!(path) == DatasetExecutor.to_csv(scope, rows)
    rows
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.Expenses.VendorReferenceTest do
  use BackfillWeb.ConnCase, async: true

  import Backfill.ApiClientsFixtures

  alias Backfill.Ledger.Reports.Form1099

  test "1099 expenses resolve the generated and 16-character vendor IDs returned by POST", %{
    conn: conn
  } do
    client = api_client_fixture()

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{client.token}")
      |> put_req_header("content-type", "application/json")

    for {name, identity} <- [
          {"Generated", %{}},
          {"External", %{"vendor_id" => "0123456789abcdef"}}
        ] do
      attrs = Map.merge(identity, %{"name" => name, "metadata" => %{"is_1099" => true}})
      vendor = conn |> post("/v1/vendors", attrs) |> json_response(201)
      ref = vendor["data"]["vendor_id"]
      refute ref == vendor["id"]

      for flags <- [%{}, %{"is_1099_eligible" => true}] do
        attrs =
          Map.merge(flags, %{
            "vendor_id" => ref,
            "amount" => "1100.00",
            "currency" => "USD",
            "expense_date" => "2026-01-15",
            "payment_method" => "check",
            "status" => "approved"
          })

        assert %{"data" => %{"status" => "approved"}} =
                 conn |> post("/v1/expenses", attrs) |> json_response(201)
      end

      report = Form1099.generate(client.tenant.id, 2026)
      row = Enum.find(report.rows, &(&1.vendor_id == vendor["id"]))
      assert row
      assert row.vendor_name == name
      assert length(row.payments) == 2
      assert Decimal.eq?(row.total, "2200")
      assert row.meets_threshold?
      refute Enum.any?(report.rows, &is_nil(&1.vendor_record_id))
    end
  end
end

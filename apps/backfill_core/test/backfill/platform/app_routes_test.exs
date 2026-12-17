# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Platform.AppRoutesTest do
  use ExUnit.Case, async: true

  alias Backfill.Platform.AppRoutes

  describe "path/3" do
    test "builds id-backed paths from string and atom params" do
      assert {:ok, "/invoices/inv-1"} = AppRoutes.path("invoice", %{"id" => "inv-1"})
      assert {:ok, "/customers/cust-1"} = AppRoutes.path(:customer, %{id: "cust-1"})
      assert {:ok, "/quotes/quote-1"} = AppRoutes.path(:quote, %{id: "quote-1"})
      assert {:ok, "/sales-orders/so-1"} = AppRoutes.path(:sales_order, %{id: "so-1"})
      assert {:ok, "/purchase-orders/po-1"} = AppRoutes.path(:purchase_order, %{id: "po-1"})
      assert {:ok, "/refund-receipts/rr-1"} = AppRoutes.path(:refund_receipt, %{id: "rr-1"})
      assert {:ok, "/vendor-credits/vc-1"} = AppRoutes.path(:vendor_credit, %{id: "vc-1"})
      assert {:ok, "/deposits/dep-1"} = AppRoutes.path(:deposit, %{id: "dep-1"})
      assert {:ok, "/payouts/payout-1"} = AppRoutes.path(:payout, %{id: "payout-1"})
      assert {:ok, "/banking/bank-1"} = AppRoutes.path(:bank_account, %{id: "bank-1"})
    end

    test "encodes path segments" do
      assert {:ok, "/vendors/vendor+one%2Ftwo"} = AppRoutes.path(:vendor, id: "vendor one/two")
    end

    test "builds journal entry paths" do
      assert {:ok, "/ledger/entries/je-1"} = AppRoutes.path(:journal_entry, %{id: "je-1"})
    end

    test "appends query params and drops nils" do
      assert {:ok, path} =
               AppRoutes.path(:expense, %{id: "exp-1"},
                 query: %{
                   mode: "edit",
                   tags: ["a", "b"],
                   ignored: nil,
                   active: true,
                   kind: :draft
                 }
               )

      assert String.starts_with?(path, "/expenses/exp-1?")

      assert path |> query_pairs() |> MapSet.new() ==
               MapSet.new(~w(active=true kind=draft mode=edit tags=a tags=b))
    end

    test "journal entry id wins when query also includes entry" do
      assert {:ok, "/ledger/entries/je-1"} =
               AppRoutes.path(:journal_entry, %{id: "je-1"}, query: %{entry: "custom"})
    end

    test "builds account-scoped bank transaction paths" do
      assert {:ok, "/banking/bank-1/transactions/txn-1"} =
               AppRoutes.path(:bank_transaction, %{id: "txn-1", account_id: "bank-1"})
    end

    test "builds static report paths" do
      assert {:ok, "/reports/profit-and-loss"} = AppRoutes.path(:profit_and_loss)
      assert {:ok, "/reports/balance-sheet"} = AppRoutes.path(:balance_sheet)
    end

    test "returns errors for unknown routes and missing ids" do
      assert {:error, {:unknown_route, "missing"}} = AppRoutes.path(:missing)
      assert {:error, {:missing_param, "id"}} = AppRoutes.path(:invoice, %{})

      assert {:error, {:missing_param, "account_id"}} =
               AppRoutes.path(:bank_transaction, %{id: "txn-1"})
    end
  end

  defp query_pairs(path) do
    path
    |> String.split("?", parts: 2)
    |> List.last()
    |> String.split("&")
  end
end

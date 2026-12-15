# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.VendorCreditLiveLineGridTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [to_form: 1]

  alias BackfillWeb.Canonical.VendorCreditLive
  alias BackfillWeb.Canonical.VendorCreditLive.FromBill
  alias BackfillWeb.Live.Canonical.DocumentFormHelpers

  describe "credit lines from an existing bill" do
    test "uses the product's expense account and skips original amounts and calculation rows" do
      accounts = [%{id: "default", slot: "expense"}, %{id: "supplies", slot: nil}]
      item = %{id: "item", source_id: "catalog-id", expense_account_id: "supplies"}

      purchase = %{
        "product_id" => item.source_id,
        "description" => "Supplies",
        "amount" => "72",
        "unit_amount" => "36",
        "quantity" => "2",
        "tax_amount" => "5",
        "discount_amount" => "1",
        "dimensions" => %{"location" => "West"}
      }

      tax = %{"line_type" => "tax", "amount" => "5"}
      fee = %{"line_type" => "product", "metadata" => %{"calculation_owned" => true}}
      detail = %{lines: [], payload: %{"lines" => [purchase, tax, fee]}}
      assert [line] = FromBill.credit_lines(detail, accounts, [item])
      assert line["item_id"] == item.id
      assert line["account_id"] == "supplies"
      assert line["amount"] == ""
      assert line["rate"] == ""
      assert line["quantity"] == "1"
      refute line["discount_amount"]
      refute line["tax_amount"]

      assert FromBill.simple_line([line, line]) == %{
               "account_id" => "supplies",
               "dimensions" => %{"location" => "West"}
             }

      refute FromBill.simple_line([line, put_in(line, ["dimensions", "location"], "East")])
    end

    test "falls back for a header-only bill but requires review for missing products or accounts" do
      accounts = [%{slot: "expense", id: "default"}]
      header = %{lines: [], payload: %{}}
      assert [%{"account_id" => "default"}] = FromBill.credit_lines(header, accounts, [])

      for line <- [%{"product_id" => "unavailable"}, %{"account_id" => "inactive"}] do
        detail = %{header | payload: %{"lines" => [line]}}
        refute FromBill.simple_line(FromBill.credit_lines(detail, accounts, []))
      end
    end
  end

  describe "line grid events" do
    test "toggles line-grid columns separately from list-page columns" do
      socket =
        socket(%{line_visible_columns: ~w(account_id item_id description quantity rate amount)})

      assert {:noreply, updated} =
               VendorCreditLive.handle_event(
                 "toggle_line_column",
                 %{"key" => "tax_amount"},
                 socket
               )

      assert "tax_amount" in updated.assigns.line_visible_columns

      assert {:noreply, updated} =
               VendorCreditLive.handle_event(
                 "toggle_line_column",
                 %{"key" => "tax_amount"},
                 updated
               )

      refute "tax_amount" in updated.assigns.line_visible_columns
    end

    test "grid item selection marks calculation stale" do
      socket =
        socket(%{
          items: [
            %{
              id: "item_1",
              name: "Consulting",
              description: "Consulting services",
              unit_price: Decimal.new("125.00")
            }
          ],
          line_items: [%{"item_id" => nil, "description" => "", "quantity" => "1", "rate" => ""}],
          last_calculated_draft_hash: "previous"
        })

      assert {:noreply, updated} =
               VendorCreditLive.handle_event(
                 "line_item_selected",
                 %{"index" => "0", "item_id" => "item_1"},
                 socket
               )

      assert updated.assigns.calculation_stale? == true
      assert [line | _trailing] = updated.assigns.line_items
      assert line["item_id"] == "item_1"
      assert line["description"] == "Consulting services"
      assert line["rate"] == "125.00"
    end
  end

  describe "vendor credit line form data" do
    test "validate normalizes grid line dimensions and tax fields" do
      params = %{
        "vendor_credit" => %{"currency" => "USD", "credit_date" => "2026-04-24"},
        "_target" => ["lines", "0", "tax_rate"],
        "lines" => %{
          "0" => %{
            "item_id" => "item_1",
            "description" => "Returned goods",
            "quantity" => "2",
            "rate" => "50.00",
            "account_id" => "acc_returns",
            "tax_rate" => "0.0825",
            "tax_status" => "taxable",
            "dimension_class" => "Returns",
            "tax_details" => %{
              "0" => %{
                "tax_detail_ref" => "state",
                "tax_amount" => "8.25",
                "amount_includes_tax" => "false"
              }
            }
          }
        }
      }

      assert {:noreply, updated} = VendorCreditLive.handle_event("validate", params, socket())
      [line, trailing] = updated.assigns.line_items

      assert line["amount"] == "100.00"
      assert line["account_id"] == "acc_returns"
      assert line["dimensions"] == %{"class" => "Returns"}
      assert Decimal.equal?(Decimal.new(line["taxable_amount"]), Decimal.new("100.00"))
      assert Decimal.equal?(Decimal.new(line["tax_amount"]), Decimal.new("8.25"))
      assert [%{"tax_detail_ref" => "state"}] = line["tax_details"]
      assert trailing["description"] == ""
    end

    test "workflow line payloads carry native tax, account, and dimensions" do
      [line] =
        DocumentFormHelpers.build_workflow_line_payloads([
          %{
            "item_id" => "item_1",
            "sku" => "RET-1",
            "description" => "Returned goods",
            "quantity" => "2",
            "rate" => "50.00",
            "account_id" => "acc_returns",
            "tax_rate" => "0.0825",
            "tax_status" => "taxable",
            "dimensions" => %{"class" => "Returns"},
            "tax_details" => [
              %{
                "tax_detail_ref" => "state",
                "tax_amount" => "8.25",
                "amount_includes_tax" => false
              }
            ]
          }
        ])

      assert line["amount"] == "100.00"
      assert line["product_id"] == "item_1"
      assert line["sku"] == "RET-1"
      assert line["account_id"] == "acc_returns"
      assert line["taxable_amount"] == "100.00"
      assert line["tax_rate"] == "0.0825"
      assert line["tax_amount"] == "8.25"
      assert line["tax_status"] == "taxable"
      assert line["dimensions"] == %{"class" => "Returns"}
      assert [%{"tax_detail_ref" => "state"}] = line["tax_details"]
    end
  end

  defp socket(assigns \\ %{}) do
    %Phoenix.LiveView.Socket{
      assigns:
        Map.merge(
          %{
            __changed__: %{},
            line_items: [],
            items: [],
            form: to_form(%{}),
            line_visible_columns: ~w(account_id item_id description quantity rate amount),
            line_column_picker_open: false,
            last_calculated_draft_hash: nil,
            calculation_stale?: false
          },
          assigns
        )
    }
  end
end

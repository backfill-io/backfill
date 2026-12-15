# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Canonical.InvoiceFormLiveEventTest do
  use ExUnit.Case, async: true

  alias BackfillWeb.Canonical.InvoiceFormLive
  alias BackfillWeb.Canonical.InvoiceFormLive.Form
  alias BackfillWeb.Components.LineItemsEditor

  describe "form validation" do
    test "empty synthesized lines keep the actionable presence error" do
      form_data = %{
        "customer_id" => "customer-1",
        "currency" => "USD",
        "issued_at" => "2026-07-24"
      }

      assert {:error, errors} =
               Form.validate_form(form_data, [LineItemsEditor.initial_line_item()])

      assert errors.lines == "At least one line item is required"
    end

    test "only rows missing both amount and rate are flagged at their visible row" do
      form = Map.put(Form.initial_form_data("USD"), "customer_id", "customer-1")
      unpriced = Map.put(Form.initial_line_item(1), "item_id", "item-1")
      free = Map.merge(Form.initial_line_item(2), %{"item_id" => "item-2", "amount" => "0.00"})
      priced = Map.put(Form.initial_line_item(3), "rate", "0.00")

      assert {:error, %{line_inputs: inputs}} =
               Form.validate_form(form, [Form.initial_line_item(0), unpriced, free, priced])

      assert inputs == %{1 => %{"amount" => "Enter an amount or a rate on line 2."}}
    end

    test "duplicate retained server line identities still fail closed" do
      form_data = %{
        "customer_id" => "customer-1",
        "currency" => "USD",
        "issued_at" => "2026-07-24"
      }

      line =
        0
        |> Form.initial_line_item()
        |> Map.merge(%{"description" => "Duplicate", "amount" => "10.00"})

      assert {:error, errors} = Form.validate_form(form_data, [line, line])

      assert errors.lines ==
               "Line item identity changed unexpectedly. Reload the invoice and try again."
    end
  end

  describe "line_item_selected event" do
    test "applies selected item without clobbering user description and marks calculation stale" do
      socket =
        socket(
          line_items: [
            %{
              "item_id" => nil,
              "description" => "Custom description",
              "quantity" => "1",
              "rate" => ""
            }
          ]
        )

      assert {:noreply, socket} =
               InvoiceFormLive.handle_event(
                 "line_item_selected",
                 %{"index" => "0", "item_id" => "item_1"},
                 socket
               )

      [line | _trailing] = socket.assigns.line_items

      assert line["item_id"] == "item_1"
      assert line["description"] == "Custom description"
      assert line["rate"] == "42.50"
      assert line["account_id"] == "revenue-account-1"
      assert {:ok, _uuid} = Ecto.UUID.cast(line["id"])
      assert socket.assigns.calculation_stale?
    end

    test "clears item_id and marks calculation stale" do
      socket =
        socket(
          line_items: [
            %{
              "item_id" => "item_1",
              "account_id" => "revenue-account-1",
              "description" => "Custom description",
              "quantity" => "1",
              "rate" => "42.50"
            }
          ]
        )

      assert {:noreply, socket} =
               InvoiceFormLive.handle_event(
                 "line_item_selected",
                 %{"index" => "0", "item_id" => ""},
                 socket
               )

      assert [line] = socket.assigns.line_items
      assert line["item_id"] == nil
      assert line["account_id"] == nil
      assert line["description"] == "Custom description"
      assert line["rate"] == "42.50"
      assert socket.assigns.calculation_stale?
    end
  end

  defp socket(overrides) do
    assigns =
      %{
        __changed__: %{},
        invoice: nil,
        form_dirty: false,
        last_calculated_draft_hash: "draft-hash",
        calculation_stale?: false,
        items: [
          %{
            id: "item_1",
            name: "Widget",
            description: "Item description",
            unit_price: Decimal.new("42.50"),
            revenue_account_id: "revenue-account-1"
          }
        ],
        line_items: []
      }
      |> Map.merge(Map.new(overrides))

    %Phoenix.LiveView.Socket{
      endpoint: BackfillWeb.Endpoint,
      router: BackfillWeb.Router,
      view: InvoiceFormLive,
      transport_pid: self(),
      assigns: assigns
    }
  end
end

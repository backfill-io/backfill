# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Contracts.ProjectionTest do
  use ExUnit.Case, async: true

  alias Backfill.Canonical.CreditMemo
  alias Backfill.Canonical.Invoice
  alias Backfill.Canonical.Item
  alias Backfill.Contracts.Canonical.Invoice, as: CanonicalInvoiceContract
  alias Backfill.Contracts.Projection
  alias Backfill.Contracts.Surface.CreditMemoProjectionMetadata
  alias Backfill.Contracts.Surface.CreditMemoProjections
  alias Backfill.Contracts.Surface.InvoiceProjectionMetadata
  alias Backfill.Contracts.Surface.InvoiceProjections
  alias Backfill.Contracts.Surface.ItemProjectionData
  alias Backfill.Contracts.Surface.ItemProjectionMetadata
  alias Backfill.Contracts.Surface.ItemProjections
  alias Backfill.Inbound.Payloads.CreditMemo, as: CreditMemoPayload
  alias Backfill.Inbound.Payloads.Invoice, as: InvoicePayload
  alias Backfill.Inbound.Payloads.Product, as: ProductPayload

  describe "new/1" do
    test "rejects flatten on object projections" do
      assert {:error, errors} =
               Projection.new(
                 name: :bad_projection,
                 kind: :object,
                 source: CanonicalInvoiceContract,
                 flatten: :lines
               )

      assert "flatten is only supported for :rows projections" in errors
    end

    test "rejects flatten paths that are not arrays of objects" do
      assert {:error, errors} =
               Projection.new(
                 name: :bad_projection,
                 kind: :rows,
                 source: CanonicalInvoiceContract,
                 flatten: :customer
               )

      assert "flatten path must point to an array of objects" in errors
    end

    test "rejects row key collisions after rename" do
      assert {:error, errors} =
               Projection.new(
                 name: :collision_projection,
                 kind: :rows,
                 source: CanonicalInvoiceContract,
                 flatten: :lines,
                 include: [:source_id, :connection_id],
                 rename: %{source_id: :id, connection_id: :id}
               )

      assert "row projection output key collision: id" in errors
    end
  end

  describe "project/2" do
    test "projects canonical invoice objects with nested snake_case fields" do
      assert {:ok, projection} =
               Projection.project(InvoiceProjections.api(), canonical_invoice_map())

      assert Map.has_key?(projection, "source_id")
      assert Map.has_key?(projection, "connection_id")
      assert Map.has_key?(projection, "document_number")
      assert Map.has_key?(projection, "total_amount")
      assert Map.has_key?(projection, "subtotal")
      assert Map.has_key?(projection, "tax_amount")
      assert Map.has_key?(projection, "tax_behavior")
      assert Map.has_key?(projection, "discount_amount")
      assert Map.has_key?(projection, "discount_details")
      assert Map.has_key?(projection, "shipping_details")
      assert Map.has_key?(projection, "billing_address")
      assert Map.has_key?(projection, "shipping_address")
      assert Map.has_key?(projection, "ship_method")
      assert Map.has_key?(projection, "customer")
      assert Map.has_key?(projection, "lines")
      refute Map.has_key?(projection, "totals")

      assert length(projection["lines"]) == 2

      [first_line | _rest] = projection["lines"]
      assert Map.has_key?(first_line, "line_number")
      assert Map.has_key?(first_line, "unit_amount")
      assert Map.has_key?(first_line, "account_id")
      assert projection["subtotal"] == "100.00"
      assert projection["tax_amount"] == "20.00"
      assert projection["tax_behavior"] == "exclusive"
      assert projection["discount_amount"] == "0"

      assert projection["discount_details"] == [
               %{"discount_id" => "disc_projection", "amount" => "10.00"}
             ]

      assert projection["shipping_details"] == %{"method" => "ground", "carrier" => "UPS"}
      assert projection["billing_address"] == %{"line1" => "100 Billing St", "city" => "Austin"}
      assert projection["shipping_address"] == %{"line1" => "200 Shipping St", "city" => "Dallas"}
      assert projection["ship_method"] == "ground"
    end

    test "projects canonical invoice lines into flat rows" do
      assert {:ok, rows} =
               Projection.project(InvoiceProjections.csv_lines(), canonical_invoice_map())

      assert length(rows) == 2

      [first_row, second_row] = rows

      assert first_row["invoice_id"] == "inv_projection"
      assert first_row["line_number"] == 1
      assert first_row["line_description"] == "Subscription"
      assert first_row["line_amount"] == "100.00"
      assert first_row["line_sku"] == "sku_subscription"
      assert second_row["line_number"] == 2
      assert second_row["line_description"] == "Tax"
      assert second_row["line_amount"] == "20.00"
    end

    test "projects canonical invoice list fields into a flat map" do
      assert {:ok, row} =
               Projection.project_flat(
                 InvoiceProjections.list_view(),
                 canonical_invoice_map()
                 |> Map.put("document_number", "INV-PROJECTION")
                 |> Map.put("document_date", ~D[2026-04-01])
                 |> Map.put("effective_date", ~D[2026-04-15])
                 |> Map.put("due_at", ~U[2026-04-30 12:00:00Z])
               )

      assert row["document_date"] == ~D[2026-04-01]
      assert row["id"] == "inv_projection"
      assert row["document_number"] == "INV-PROJECTION"
      assert row["customer"] == "Projection Co"
      assert DateTime.to_date(row["due_date"]) == ~D[2026-04-30]
      assert row["effective_date"] == ~D[2026-04-15]
      assert row["total_amount"] == "120.00"
      assert row["tax_amount"] == "20.00"
      assert row["approval_status"] == "paid"
    end

    test "projects canonical credit memo workflow and accounting-date fields" do
      assert {:ok, projection} =
               Projection.project(CreditMemoProjections.api(), canonical_credit_memo_map())

      assert projection["status"] == "open"
      assert projection["approval_status"] == "pending_approval"
      assert projection["document_date"] == "2026-04-01"
      assert projection["effective_date"] == "2026-04-02"

      assert {:ok, row} =
               Projection.project_flat(
                 CreditMemoProjections.list_view(),
                 canonical_credit_memo_map()
               )

      assert row["status"] == "open"
      assert row["approval_status"] == "pending_approval"
      assert row["document_date"] == "2026-04-01"
      assert row["effective_date"] == "2026-04-02"
    end
  end

  describe "project!/2" do
    test "returns projected data for valid specs" do
      projection = Projection.project!(InvoiceProjections.csv_lines(), canonical_invoice_map())

      assert is_list(projection)
      assert length(projection) == 2
    end

    test "raises on invalid input" do
      assert_raise ArgumentError, "projection input must be a map", fn ->
        Projection.project!(InvoiceProjections.csv_lines(), :invalid)
      end
    end

    test "raises when flat-projecting a row projection" do
      assert_raise ArgumentError, "project_flat only supports :object projections", fn ->
        Projection.project_flat!(InvoiceProjections.csv_lines(), canonical_invoice_map())
      end
    end
  end

  describe "json_schema!/1" do
    test "builds nested object schema from an object projection" do
      schema = Projection.json_schema!(InvoiceProjections.create_input())

      assert schema["type"] == "object"
      assert "currency" in schema["required"]
      assert "total_amount" in schema["required"]
      assert "lines" in schema["required"]

      line_schema = get_in(schema, ["properties", "lines", "items"])
      assert line_schema["type"] == "object"
      assert "description" in line_schema["required"]
      assert "amount" in line_schema["required"]
      assert get_in(line_schema, ["properties", "account_id", "type"]) == "string"
    end

    test "builds invoice create input schema without legacy totals" do
      schema = InvoiceProjections.create_input_schema()

      assert schema["type"] == "object"
      refute "invoice_id" in schema["required"]
      refute Map.has_key?(schema["properties"], "totals")
      assert "lines" in Map.keys(schema["properties"])
      assert Map.has_key?(schema["properties"], "tax_behavior")
      assert Map.has_key?(schema["properties"], "discount_details")
      assert Map.has_key?(schema["properties"], "shipping_details")
      assert Map.has_key?(schema["properties"], "billing_address")
      assert Map.has_key?(schema["properties"], "shipping_address")
      assert Map.has_key?(schema["properties"], "ship_method")
    end
  end

  describe "invoice projection metadata" do
    test "status filter options expose approval statuses" do
      assert InvoiceProjectionMetadata.status_filter_options() == [
               {"Draft", "draft"},
               {"Pending Approval", "pending_approval"},
               {"Approved", "approved"},
               {"Rejected", "rejected"},
               {"Void", "void"}
             ]
    end

    test "serializes list rows from list field metadata" do
      row =
        canonical_invoice_map()
        |> Map.put("document_date", ~D[2026-04-01])
        |> Map.put("effective_date", ~D[2026-04-15])
        |> Map.put("due_at", ~U[2026-04-30 12:00:00Z])
        |> InvoiceProjectionMetadata.serialize_row()

      assert row["id"] == "inv_projection"
      assert row["document_date"] == "2026-04-01"
      assert row["due_date"] == "2026-04-30T12:00:00Z"
      assert row["effective_date"] == "2026-04-15"
      assert row["approval_status"] == "paid"
      assert row["total_amount"] == "120.00"
    end
  end

  describe "credit memo projection metadata" do
    test "status filter options expose displayed statuses" do
      assert CreditMemoProjectionMetadata.status_filter_options() ==
               [
                 {"Draft", "draft"},
                 {"Pending Approval", "pending_approval"},
                 {"Rejected", "rejected"},
                 {"Void", "void"},
                 {"Open", "open"},
                 {"Partially Applied", "partially_applied"},
                 {"Applied", "applied"}
               ]
    end
  end

  describe "item projections" do
    test "projects item API fields with snake_case output" do
      assert {:ok, projection} =
               Projection.project(ItemProjections.api(), canonical_item_map())

      assert projection["product_id"] == "item_projection"
      assert projection["connection_id"] == "conn_item_projection"
      assert projection["type"] == "good"
      assert projection["unit_price"] == "42.5"
      assert projection["track_inventory"] == true
      assert projection["preferred_vendor_id"] == "vendor-preferred"
      assert projection["class_id"] == "class-tools"
      assert projection["subsidiary_id"] == "sub-main"

      assert projection["locations"] == [
               %{
                 "location_id" => "loc-main",
                 "quantity_on_hand" => "12",
                 "reorder_point" => "3"
               }
             ]
    end

    test "projects item list fields into a flat map" do
      assert {:ok, row} =
               Projection.project_flat(ItemProjections.list_view(), canonical_item_map())

      assert row["product_id"] == "item_projection"
      assert row["name"] == "Projection Item"
      assert row["sku"] == "ITEM-001"
      assert row["item_type"] == "good"
      assert row["unit_price"] == "42.5"
      assert row["preferred_vendor_id"] == "vendor-preferred"
      assert row["class_id"] == "class-tools"
      assert row["subsidiary_id"] == "sub-main"
      assert row["source_system"] == "stripe"
      assert row["active"] == true
    end

    test "item projection metadata serializes list rows" do
      row = ItemProjectionMetadata.serialize_row(canonical_item_map())

      assert row["product_id"] == "item_projection"
      assert row["item_type"] == "good"
      assert row["unit_price"] == "42.5"
      assert row["preferred_vendor_id"] == "vendor-preferred"
      assert row["class_id"] == "class-tools"
      assert row["subsidiary_id"] == "sub-main"

      assert row["locations"] ==
               ~s([{"location_id":"loc-main","quantity_on_hand":"12","reorder_point":"3"}])

      assert row["active"] == "true"
    end

    test "item list rows use the legacy type only when the current type is absent" do
      item = Map.new(ItemProjectionData.list_attributes(), &{&1, nil})
      item = %{item | type: "inventory"}

      assert %{"item_type" => "good"} = ItemProjectionData.list_row(item)

      assert %{"item_type" => "service"} =
               ItemProjectionData.list_row(%{item | item_type: :service})
    end

    test "item projections do not emit unknown legacy types as contract values" do
      projection_input =
        ItemProjectionData.from_document(%{
          source_id: "legacy_item",
          name: "Legacy Item",
          type: "bundle",
          active: true
        })

      projection =
        Projection.project!(ItemProjections.api(), projection_input)

      row = ItemProjectionMetadata.serialize_row(projection_input)

      assert Map.get(projection, "type") == nil
      assert Map.get(row, "item_type") == nil
    end
  end

  defp canonical_invoice_map do
    payload_attrs = %{
      "invoice_id" => "inv_projection",
      "source_id" => "inv_projection",
      "connection_id" => "conn_projection",
      "document_number" => "INV-PROJECTION",
      "currency" => "USD",
      "total_amount" => "120.00",
      "customer_id" => "cust_projection",
      "customer_name" => "Projection Co",
      "status" => "paid",
      "tax_behavior" => "exclusive",
      "discount_details" => [
        %{"discount_id" => "disc_projection", "amount" => "10.00"}
      ],
      "shipping_details" => %{"method" => "ground", "carrier" => "UPS"},
      "billing_address" => %{"line1" => "100 Billing St", "city" => "Austin"},
      "shipping_address" => %{"line1" => "200 Shipping St", "city" => "Dallas"},
      "ship_method" => "ground",
      "issued_at" => ~U[2026-04-01 12:00:00Z],
      "due_at" => ~U[2026-04-15 12:00:00Z],
      "source_system" => "stripe",
      "lines" => [
        %{
          "description" => "Subscription",
          "amount" => "100.00",
          "quantity" => "1",
          "unit_amount" => "100.00",
          "sku" => "sku_subscription",
          "account_id" => "acct_subscription"
        },
        %{
          "line_type" => "tax",
          "description" => "Tax",
          "amount" => "20.00",
          "quantity" => "1",
          "unit_amount" => "20.00",
          "sku" => "sku_tax",
          "account_id" => "acct_tax"
        }
      ]
    }

    {:ok, validated_payload} = InvoicePayload.validate(payload_attrs)

    validated_payload
    |> Invoice.from_payload()
    |> Invoice.to_map()
  end

  defp canonical_item_map do
    payload_attrs = %{
      "product_id" => "item_projection",
      "connection_id" => "conn_item_projection",
      "source_system" => "stripe",
      "name" => "Projection Item",
      "sku" => "ITEM-001",
      "type" => "good",
      "active" => true,
      "track_inventory" => true,
      "unit_price" => "42.50",
      "preferred_vendor_id" => "vendor-preferred",
      "class_id" => "class-tools",
      "subsidiary_id" => "sub-main",
      "locations" => [
        %{
          "location_id" => "loc-main",
          "quantity_on_hand" => "12",
          "reorder_point" => "3"
        }
      ],
      "metadata" => %{"category" => "tools"}
    }

    {:ok, validated_payload} = ProductPayload.validate(payload_attrs)

    validated_payload
    |> Item.from_payload()
    |> Item.to_map()
  end

  defp canonical_credit_memo_map do
    payload_attrs = %{
      "memo_id" => "cm_projection",
      "connection_id" => "conn_projection",
      "source_system" => "qbo",
      "document_number" => "CM-PROJECTION",
      "customer_id" => "cust_projection",
      "status" => "open",
      "approval_status" => "pending_approval",
      "currency" => "USD",
      "total_amount" => "75.00",
      "document_date" => "2026-04-01",
      "effective_date" => "2026-04-02",
      "issued_at" => ~U[2026-04-01 12:00:00Z],
      "lines" => [
        %{
          "description" => "Credit line",
          "amount" => "75.00",
          "quantity" => "1",
          "unit_amount" => "75.00"
        }
      ]
    }

    {:ok, validated_payload} = CreditMemoPayload.validate(payload_attrs)

    validated_payload
    |> CreditMemo.from_payload()
    |> CreditMemo.to_map()
  end
end

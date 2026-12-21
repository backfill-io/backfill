# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Canonical.VendorSchemaTest do
  use ExUnit.Case, async: true
  alias Backfill.Canonical.Vendor
  alias Backfill.Contracts.SchemaArtifacts
  alias Backfill.Inbound.Payloads.Vendor, as: VendorPayload

  setup do
    schema =
      :vendor
      |> SchemaArtifacts.read!()
      |> ExJsonSchema.Schema.resolve()

    {:ok, schema: schema}
  end

  test "generated vendor schema artifact is up to date" do
    refute SchemaArtifacts.drift?(:vendor)
  end

  test "connector sync distinguishes omitted vendor tax details from explicit clears" do
    attrs = %{"vendor_id" => "vnd_sync", "name" => "Vendor"}
    assert {:ok, omitted} = VendorPayload.validate(attrs)
    sync = omitted |> Vendor.from_payload() |> Vendor.to_map()
    refute Map.has_key?(sync, "tax_ids")
    refute Map.has_key?(sync, "metadata")

    clears = %{"tax_ids" => [], "metadata" => %{}}
    assert {:ok, supplied} = VendorPayload.validate(Map.merge(attrs, clears))

    assert supplied |> Vendor.from_payload() |> Vendor.to_map() |> Map.take(Map.keys(clears)) ==
             clears
  end

  test "canonical vendor matches JSON schema", %{schema: schema} do
    default_expense_account_id = Ecto.UUID.generate()
    accounts_payable_account_id = Ecto.UUID.generate()

    payload_attrs = %{
      "vendor_id" => "vnd_123",
      "connection_id" => "conn_123",
      "name" => "Office Supplies Co",
      "email" => "billing@supplies.com",
      "currency" => "USD",
      "company_name" => "Office Supplies Co LLC",
      "default_expense_account_id" => default_expense_account_id,
      "accounts_payable_account_id" => accounts_payable_account_id,
      "category_ids" => ["office"],
      "tax_id_number" => "12-3456789",
      "tax_id_type" => "EIN",
      "address" => %{"line1" => "123 Main St", "city" => "New York", "country" => "US"}
    }

    {:ok, validated_payload} = VendorPayload.validate(payload_attrs)
    canonical = Vendor.from_payload(validated_payload)
    map_for_export = Vendor.to_map(canonical)

    assert :ok = ExJsonSchema.Validator.validate(schema, map_for_export)
    assert map_for_export["source_id"] == "vnd_123"
    assert map_for_export["company_name"] == "Office Supplies Co LLC"
    assert map_for_export["default_expense_account_id"] == default_expense_account_id
    assert map_for_export["accounts_payable_account_id"] == accounts_payable_account_id
    assert map_for_export["category_ids"] == ["office"]
    assert map_for_export["tax_id_number"] == "123456789"
    assert map_for_export["tax_id_type"] == "ein"

    artifact = SchemaArtifacts.read!(:vendor)
    assert artifact["properties"]["default_expense_account_id"]["format"] == "uuid"
    assert artifact["properties"]["accounts_payable_account_id"]["format"] == "uuid"
    assert artifact["properties"]["tax_id_type"]["enum"] == ["ssn", "ein"]
  end

  test "vendor account references must be UUID account IDs" do
    assert {:error, {:invalid_payload, errors}} =
             VendorPayload.validate(%{
               "vendor_id" => "vnd_expense_account_code",
               "name" => "Account Code Vendor",
               "default_expense_account_id" => "6100"
             })

    assert errors.default_expense_account_id == ["is invalid"]

    assert {:error, {:invalid_payload, errors}} =
             VendorPayload.validate(%{
               "vendor_id" => "vnd_ap_account_name",
               "name" => "Account Name Vendor",
               "accounts_payable_account_id" => "Accounts Payable"
             })

    assert errors.accounts_payable_account_id == ["is invalid"]
  end

  test "vendor contract rejects account names and codes for account references" do
    assert {:error, errors} =
             Backfill.Contracts.Canonical.Vendor.validate(%{
               "source_id" => "vnd_bad_account_refs",
               "name" => "Bad Account Refs",
               "default_expense_account_id" => "6100",
               "accounts_payable_account_id" => "Accounts Payable"
             })

    assert errors["default_expense_account_id"] == ["invalid uuid: 6100"]
    assert errors["accounts_payable_account_id"] == ["invalid uuid: Accounts Payable"]
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.Records do
  @moduledoc false
  # REST representations are distinct from the canonical ingest contracts.
  alias Backfill.Contracts.Surface

  @date_time %{"type" => "string", "format" => "date-time"}
  @timestamps %{"created_at" => @date_time, "updated_at" => @date_time}

  # ControllerHelpers.serialize_record uses Types.serialize for every non-system
  # field, including maps, lists and booleans. Nulls are emitted, not omitted.
  def serialized(contract, non_null) do
    properties =
      contract.json_schema()["properties"]
      |> Map.new(fn {key, schema} ->
        serialized = serialized_field(key, schema)
        {key, if(key in non_null, do: serialized, else: nullable(serialized))}
      end)
      |> Map.merge(@timestamps)

    record(properties)
  end

  defp serialized_field(_, %{"type" => type} = schema) when type in ["object", "array"] do
    %{
      "type" => "string",
      "contentMediaType" => "application/json",
      "contentSchema" => schema,
      "example" => if(type == "array", do: "[]", else: "{}")
    }
  end

  # The customer resource stores tax_exempt as a string.
  defp serialized_field("tax_exempt", _), do: %{"type" => "string"}

  defp serialized_field(_, %{"type" => "boolean"}),
    do: %{"type" => "string", "enum" => ["true", "false"]}

  defp serialized_field(_, schema), do: schema

  def customer do
    serialized(Surface.Customer, ~w(customer_id name tax_exempt_status))
    |> put_in(["properties", "tax_ids"], %{
      "type" => "null",
      "description" => "Customer tax IDs are write-only. Responses always return null."
    })
    |> put_in(["properties", "tax_exemption_certificate"], %{
      "type" => "null",
      "description" =>
        "Customer exemption certificates are write-only. Responses always return null."
    })
  end

  def vendor do
    serialized(Surface.Vendor, ~w(vendor_id name))
    |> put_in(["properties", "tax_ids"], %{
      "type" => "null",
      "description" => "Vendor tax IDs are write-only. Responses always return null."
    })
  end

  def projected(schema, contract) do
    schema
    |> update_in(["properties"], &Map.merge(&1, @timestamps))
    |> projected_fields(contract)
  end

  # Projection drops nil values on records without a document date. The
  # corresponding write contracts still require their dates.
  defp projected_fields(schema, contract) when contract in [Surface.PurchaseOrder, Surface.Quote],
    do: optional(schema, "issued_at")

  defp projected_fields(schema, Surface.VendorCredit), do: optional(schema, "credit_date")
  defp projected_fields(schema, Surface.RefundReceipt), do: optional(schema, "refund_date")

  defp projected_fields(schema, Backfill.Contracts.Canonical.VendorBill) do
    # A line with no typed detail is serialized as an empty object. A populated
    # detail still needs the canonical type discriminator.
    update_in(schema, ["properties", "lines", "items", "properties", "detail"], fn detail ->
      %{"oneOf" => [detail, %{"type" => "object", "maxProperties" => 0}]}
    end)
  end

  defp projected_fields(schema, _), do: schema

  defp optional(schema, key), do: Map.update!(schema, "required", &List.delete(&1, key))

  def bank_account do
    Surface.BankAccount.json_schema()["properties"]
    |> Map.delete("metadata")
    |> nullable_fields(~w(mask gl_account_id gl_account_code current_balance available_balance
                          balance_as_of last_import_at last_transaction_date))
    |> Map.put("created_at", @date_time)
    |> Map.put("pending_transactions", %{"type" => "integer"})
    |> record()
  end

  def bank_transaction do
    Surface.BankTransaction.json_schema()["properties"]
    |> Map.delete("metadata")
    |> Map.put("transaction_type", transaction_type())
    |> Map.put("excluded_reason", %{"type" => "string"})
    |> Map.put("reconciled_at", @date_time)
    |> nullable_fields(~w(description merchant_name category transaction_type expense_account_id
      expense_account_code revenue_account_id revenue_account_code transfer_account_id
      transfer_account_code customer_id vendor_id check_number reference_number running_balance
      excluded_reason reconciled_at))
    |> Map.put("created_at", @date_time)
    |> record()
  end

  def transaction_type do
    Surface.BankTransaction.json_schema()["properties"]["transaction_type"]
    |> Map.update!("enum", &Enum.uniq(&1 ++ ["other"]))
  end

  defp nullable_fields(properties, keys) do
    Enum.reduce(keys, properties, fn key, acc -> Map.update!(acc, key, &nullable/1) end)
  end

  defp nullable(%{"enum" => values} = schema) do
    schema |> Map.put("enum", values ++ [nil]) |> Map.put("type", ["string", "null"])
  end

  defp nullable(schema), do: Map.update!(schema, "type", &[&1, "null"])

  def record(properties),
    do: %{
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties))
    }
end

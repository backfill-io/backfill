# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.JournalEntry do
  @moduledoc false

  alias Backfill.Contracts.Canonical.JournalEntry

  @string %{"type" => "string"}
  @optional_string %{"type" => ["string", "null"]}
  @uuid %{"type" => "string", "format" => "uuid"}
  @optional_uuid %{"type" => ["string", "null"], "format" => "uuid"}
  @optional_date %{"type" => ["string", "null"], "format" => "date"}
  @optional_object %{"type" => ["object", "null"]}
  @period_password %{
    "type" => "string",
    "format" => "password",
    "writeOnly" => true,
    "description" => "Period unlock password for writing to a locked accounting period."
  }

  def idempotency_parameter do
    %{
      "name" => "Idempotency-Key",
      "in" => "header",
      "required" => true,
      "schema" => %{
        "type" => "string",
        "minLength" => 1,
        "maxLength" => 255,
        "pattern" => "^[!-~]+$"
      },
      "description" =>
        "Stable command key. Send the same key when retrying the same journal write."
    }
  end

  def confirm_request_body do
    %{
      "required" => false,
      "content" => %{
        "application/json" => %{
          "schema" => %{
            "type" => "object",
            "properties" => %{"period_unlock_password" => @period_password}
          }
        }
      }
    }
  end

  def input_schema do
    properties = JournalEntry.json_schema()["properties"]

    %{
      "type" => "object",
      "required" => ["entry_date", "lines"],
      "properties" =>
        properties
        |> Map.take(~w(entry_number entry_date document_date effective_date posting_period
                       approval_status memo currency primary_transaction_currency reverses_entry_id
                       dimensions metadata))
        |> Map.put("status", %{
          "type" => "string",
          "enum" => ["draft", "posted"],
          "default" => "draft"
        })
        |> Map.put("lines", input_lines(properties["lines"]))
        |> Map.put("period_unlock_password", @period_password),
      "example" => %{
        "entry_date" => "2026-07-02",
        "lines" => [
          %{"account_id" => "7f9c2e8a-4d3b-4f6a-9a71-2f4c9c6c2b1a", "debit_amount" => "100.00"},
          %{"account_id" => "17f99cc8-9161-45ac-a524-616f0c4a25c5", "credit_amount" => "100.00"}
        ]
      }
    }
  end

  def update_input_schema do
    input_schema()
    |> Map.put("required", [])
    |> Map.put("example", %{"memo" => "Updated journal memo"})
    |> Map.update!(
      "properties",
      &Map.drop(&1, ~w(status reverses_entry_id primary_transaction_currency))
    )
  end

  defp input_lines(lines) do
    amount = %{
      "type" => ["string", "number"],
      "description" => "A nonnegative decimal amount.",
      "minLength" => 1,
      "pattern" => "^[+]?(?:[0-9]+(?:[.][0-9]*)?|[.][0-9]+)(?:[eE][+-]?[0-9]+)?$",
      "minimum" => 0
    }

    properties =
      lines["items"]["properties"]
      |> Map.take(
        ~w(line_number line_ref account_id account_code description class_id location_id dimensions metadata)
      )
      |> Map.update!("account_id", &Map.put(&1, "format", "uuid"))
      |> Map.merge(%{"credit_amount" => amount, "debit_amount" => amount})

    %{
      "type" => "array",
      "minItems" => 2,
      "description" =>
        "Supply a positive debit or credit per line. The debit and credit totals must balance.",
      "items" => %{
        "type" => "object",
        "properties" => properties,
        "required" => ["account_id"],
        "anyOf" => [%{"required" => ["debit_amount"]}, %{"required" => ["credit_amount"]}]
      }
    }
  end

  # The REST serializer always includes these keys, with null amounts for the
  # unused side of a line and for unavailable legacy currency valuations.
  def record_schema do
    properties = JournalEntry.json_schema()["properties"]

    record(%{
      "currency_contract_version" => %{"type" => "integer", "enum" => [1]},
      "legacy_amount_semantics" => %{
        "type" => "string",
        "enum" => ["source_amounts_compatibility"]
      },
      "entry_date" => properties["entry_date"],
      "entry_number" => @optional_string,
      "memo" => @optional_string,
      "status" => properties["status"],
      "posted_at" => %{"type" => ["string", "null"], "format" => "date-time"},
      "currency" => @optional_string,
      "functional_currency" => @optional_string,
      "primary_transaction_currency" => @optional_string,
      "rate_date" => @optional_date,
      "rate_provenance" => @optional_object,
      "currency_schema_version" => %{"type" => ["integer", "null"]},
      "currency_conversion_status" => nullable_enum(properties["currency_conversion_status"]),
      "lines" => %{
        "type" => "array",
        "items" => line_record(properties["lines"]["items"]["properties"])
      },
      "totals" => totals(),
      "transaction_totals" => %{"type" => "array", "items" => totals(%{"currency" => @string})},
      "functional_totals" => functional_totals(),
      "created_at" => %{"type" => "string", "format" => "date-time"},
      "updated_at" => %{"type" => "string", "format" => "date-time"}
    })
  end

  defp line_record(properties) do
    record(%{
      "id" => @uuid,
      "line_ref" => @string,
      "line_number" => %{"type" => "integer"},
      "account_id" => @uuid,
      "account_code" => @optional_string,
      "account_name" => @optional_string,
      "debit_amount" => @optional_string,
      "credit_amount" => @optional_string,
      "transaction_currency" => @optional_string,
      "transaction_debit_amount" => @optional_string,
      "transaction_credit_amount" => @optional_string,
      "functional_currency" => @optional_string,
      "functional_debit_amount" => @optional_string,
      "functional_credit_amount" => @optional_string,
      "exchange_rate" => @optional_string,
      "exchange_rate_date" => @optional_date,
      "exchange_rate_source" => @optional_string,
      "exchange_rate_metadata" => @optional_object,
      "valuation_basis" => nullable_enum(properties["valuation_basis"]),
      "class_id" => @optional_uuid,
      "location_id" => @optional_uuid,
      "dimensions" => %{"type" => "object"},
      "memo" => @optional_string
    })
  end

  defp totals(extra \\ %{}) do
    record(
      Map.merge(extra, %{
        "debits" => @string,
        "credits" => @string,
        "balanced" => %{"type" => "boolean"}
      })
    )
  end

  defp functional_totals do
    %{
      "oneOf" => [
        totals(%{"currency" => @optional_string}),
        record(%{
          "currency" => @optional_string,
          "debits" => %{"type" => "null"},
          "credits" => %{"type" => "null"},
          "balanced" => %{"type" => "null"},
          "available" => %{"type" => "boolean", "enum" => [false]},
          "reason" => @string
        })
      ]
    }
  end

  defp nullable_enum(schema), do: Map.put(@optional_string, "enum", schema["enum"] ++ [nil])

  defp record(properties) do
    %{
      "additionalProperties" => false,
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties))
    }
  end
end

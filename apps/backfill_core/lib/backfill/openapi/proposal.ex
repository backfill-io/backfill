# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.Proposal do
  @moduledoc false

  @uuid %{"type" => "string", "format" => "uuid"}
  @date %{"type" => "string", "format" => "date"}
  @currency %{
    "type" => "string",
    "pattern" => "^[A-Z]{3}$",
    "description" => "Use the company's functional currency and its minor units for amounts."
  }
  @amount %{
    "type" => "string",
    "description" => "Positive decimal string.",
    "maxLength" => 24,
    "pattern" => "^[0-9]+(?:[.][0-9]+)?$"
  }

  def input_schema do
    %{
      "oneOf" => submissions(),
      "example" => %{
        "action" => "import_invoice",
        "batch_id" => "june",
        "payload" => %{
          "customer_id" => "0e73e21b-a625-4bde-9221-65745653dae7",
          "document_number" => "INV-42",
          "document_date" => "2026-06-01",
          "due_date" => "2026-06-30",
          "currency" => "USD",
          "total_amount" => "75.00",
          "lines" => [
            %{
              "description" => "Support",
              "account_id" => "642eb29a-db1c-4580-b93c-e75a3f02ec94",
              "amount" => "75.00"
            }
          ]
        },
        "evidence" => [
          %{
            "filename" => "issued.pdf",
            "content_type" => "application/pdf",
            "base64_content" => Base.encode64("%PDF-1.4\nInvoice 42\n%%EOF")
          }
        ]
      }
    }
  end

  defp submissions do
    [
      submission("import_invoice", invoice(), ["application/pdf"]),
      submission("record_payment", payment(), ["image/png", "image/jpeg"])
    ]
  end

  def batch_submissions do
    Enum.map(submissions(), fn schema ->
      schema =
        schema
        |> update_in(["properties"], &Map.delete(&1, "batch_id"))

      if schema["properties"]["action"]["enum"] == ["record_payment"] do
        put_in(
          schema,
          ["properties", "payload", "description"],
          "Reference one existing invoice or the ID of an invoice item in this batch."
        )
      else
        schema
      end
    end)
  end

  defp submission(action, payload, content_types) do
    object(
      %{
        "action" => %{"type" => "string", "enum" => [action]},
        "batch_id" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 120,
          "description" => "Optional client grouping label."
        },
        "payload" => payload,
        "evidence" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 1,
          "description" =>
            "Optional. One original invoice PDF or bank screenshot, up to 5 MB decoded. " <>
              "Omit it when there is no original file.",
          "items" =>
            object(%{
              "filename" => %{
                "type" => "string",
                "minLength" => 1,
                "maxLength" => 180,
                "description" => "Filename of at most 180 UTF-8 bytes."
              },
              "content_type" => %{"type" => "string", "enum" => content_types},
              "base64_content" => %{
                "type" => "string",
                "minLength" => 1,
                "maxLength" => 6_666_668,
                "contentEncoding" => "base64",
                "writeOnly" => true
              }
            })
        }
      },
      ["batch_id", "evidence"]
    )
  end

  defp invoice do
    object(%{
      "customer_id" => @uuid,
      "document_number" => %{"type" => "string", "minLength" => 1, "maxLength" => 255},
      "document_date" => @date,
      "due_date" => @date,
      "currency" => @currency,
      "total_amount" => @amount,
      "lines" => %{
        "type" => "array",
        "minItems" => 1,
        "maxItems" => 1000,
        "description" => "Use active revenue accounts. Line amounts must sum to the total.",
        "items" => invoice_line()
      }
    })
  end

  defp invoice_line do
    line = %{
      "description" => %{"type" => "string", "minLength" => 1, "maxLength" => 2000},
      "account_id" => @uuid,
      "amount" => @amount,
      "item_id" =>
        Map.put(@uuid, "description", "Optional. An active product or service that is sold.")
    }

    %{
      "description" => "When provided, quantity times unit_price must equal amount.",
      "oneOf" => [
        object(line, ["item_id"]),
        object(Map.merge(line, %{"quantity" => @amount, "unit_price" => @amount}), ["item_id"])
      ]
    }
  end

  defp payment do
    object(
      %{
        "amount" => @amount,
        "currency" => @currency,
        "payment_date" => @date,
        "deposit_account_id" => @uuid,
        "reference" => %{"type" => "string", "minLength" => 1, "maxLength" => 255},
        "invoice_id" => @uuid,
        "invoice_proposal_id" => @uuid
      },
      ~w(reference invoice_id invoice_proposal_id)
    )
    |> Map.put(
      "description",
      "Reference one existing invoice or an invoice import proposed by this API client."
    )
    |> Map.put("oneOf", [
      %{"required" => ["invoice_id"]},
      %{"required" => ["invoice_proposal_id"]}
    ])
  end

  def response_schema do
    object(%{
      "id" => @uuid,
      "object" => %{"type" => "string", "enum" => ["proposal"]},
      "data" => %{"$ref" => "#/components/schemas/ProposalRecord"}
    })
  end

  def record_schema do
    object(%{
      "action" => %{"type" => "string", "enum" => ~w(import_invoice record_payment)},
      "batch_id" => %{"type" => ["string", "null"]},
      "status" => %{"type" => "string", "enum" => ~w(pending_review applied dismissed)},
      "inbox_task_id" => %{"type" => ["string", "null"], "format" => "uuid"},
      "document_id" => %{"type" => ["string", "null"], "format" => "uuid"}
    })
  end

  defp object(properties, optional \\ []) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties) -- optional)
    }
  end
end

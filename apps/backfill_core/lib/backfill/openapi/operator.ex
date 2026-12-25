# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.Operator do
  @moduledoc false

  alias Backfill.OpenAPI.{Proposal, RouteRegistry}

  @uuid %{"type" => "string", "format" => "uuid"}
  @string %{"type" => "string"}
  @title %{"type" => "string", "minLength" => 1, "maxLength" => 240}
  @revision %{"type" => "integer", "minimum" => 0}
  @digest %{"type" => "string", "pattern" => "^[a-f0-9]{64}$"}
  @amount %{"type" => "string", "pattern" => "^[0-9]{1,12}(?:[.][0-9]{1,2})?$"}
  @memo %{"type" => "string", "maxLength" => 4096}
  @usd %{"type" => "string", "enum" => ["USD"]}
  @selection %{
    "revision" => @revision,
    "ids" => %{
      "type" => "array",
      "minItems" => 1,
      "maxItems" => 100,
      "uniqueItems" => true,
      "items" => @uuid
    }
  }
  @batch %{"$ref" => "#/components/schemas/ProposalBatch"}
  @item %{"$ref" => "#/components/schemas/ProposalBatchItem"}
  @evidence %{"filename" => @string, "content_type" => @string, "sha256" => @digest}
  @errors %{
    "400" => "Invalid request or idempotency key",
    "401" => "Invalid credentials, expired session or authenticator code required",
    "403" => "Proposal review access denied",
    "404" => "Batch, proposal or evidence unavailable",
    "409" => "Stale review, duplicate or idempotency conflict",
    "422" => "Invalid request",
    "500" => "Operation failed"
  }

  def paths do
    id = path_parameter("id")
    key = RouteRegistry.required_idempotency_parameter()

    %{
      "/v1/operator/session" => %{
        "post" =>
          operation("createOperatorSession", "Sign in for 15 minutes of human review",
            body: login(),
            success: "201",
            response: session(),
            security: []
          ),
        "delete" =>
          operation("deleteOperatorSession", "Revoke this operator session",
            response: envelope(%{"revoked" => %{"type" => "boolean", "enum" => [true]}})
          )
      },
      "/v1/proposal_batches" => %{
        "get" => operation("listProposalBatches", "List review batches", response: list(@batch)),
        "post" =>
          operation("createProposalBatch", "Start a review batch",
            parameters: [key],
            body: object(%{"title" => @title}),
            success: "201",
            response: @batch
          )
      },
      "/v1/proposal_batches/inbox" => %{
        "get" =>
          operation("listProposalBatchInbox", "List proposals available to include",
            response: list(@item)
          )
      },
      "/v1/proposal_batches/{id}" => %{
        "get" =>
          operation("getProposalBatch", "Inspect a review batch",
            parameters: [id],
            response: @batch
          )
      },
      "/v1/proposal_batches/{id}/evidence/{item_id}" => %{
        "get" =>
          operation("getProposalBatchEvidence", "Read one item's original evidence",
            parameters: [id, path_parameter("item_id")],
            response:
              object(
                Map.put(
                  @evidence,
                  "base64_content",
                  Map.put(@string, "contentEncoding", "base64")
                )
              )
          )
      },
      "/v1/proposal_batches/{id}/changes" => %{
        "post" =>
          operation("changeProposalBatch", "Stage, include or dismiss review items",
            parameters: [id, key],
            body:
              object(%{
                "revision" => @revision,
                "changes" =>
                  Map.put(
                    array(%{"$ref" => "#/components/schemas/ProposalBatchChange"}, 1),
                    "maxItems",
                    100
                  )
              }),
            response: @batch
          )
      },
      "/v1/proposal_batches/{id}/preview" => %{
        "post" =>
          operation("previewProposalBatch", "Preview ledger effects of the selected items",
            parameters: [id],
            body: object(@selection),
            response: %{"$ref" => "#/components/schemas/ProposalBatchPreview"}
          )
      },
      "/v1/proposal_batches/{id}/execute" => %{
        "post" =>
          operation("executeProposalBatch", "Apply the exact selection reviewed by the operator",
            parameters: [id, key],
            body: execution(),
            response: @batch
          )
      }
    }
  end

  def schemas do
    %{
      "ProposalBatch" =>
        object(
          %{
            "id" => @uuid,
            "title" => @string,
            "revision" => @revision,
            "items" => array(@item),
            "resume" => Map.put(execution(), "type", ["object", "null"])
          },
          ["resume"]
        ),
      "ProposalBatchItem" => item(),
      "ProposalBatchChange" => change(),
      "ProposalBatchPreview" => preview()
    }
  end

  defp operation(id, summary, opts) do
    success = Keyword.get(opts, :success, "200")
    security = Keyword.get(opts, :security, [%{"OperatorSession" => []}])

    errors =
      if id in ["createOperatorSession", "deleteOperatorSession"],
        do: ~w(401 403 500),
        else: ~w(400 401 403 404 409 422 500)

    responses =
      Map.new(errors, fn status ->
        {status,
         %{
           "description" => Map.fetch!(@errors, status),
           "content" => content(%{"$ref" => "#/components/schemas/ErrorResponse"})
         }}
      end)

    operation = %{
      "tags" => ["Operator"],
      "operationId" => id,
      "summary" => summary,
      "security" => security,
      "parameters" => Keyword.get(opts, :parameters, []),
      "responses" =>
        Map.put(responses, success, %{
          "description" => summary,
          "content" => content(Keyword.fetch!(opts, :response))
        })
    }

    case Keyword.get(opts, :body) do
      nil -> operation
      body -> Map.put(operation, "requestBody", %{"required" => true, "content" => content(body)})
    end
  end

  defp login do
    object(
      %{
        "email" => Map.put(@string, "format", "email"),
        "password" => %{"type" => "string", "writeOnly" => true, "format" => "password"},
        "tenant_id" => @uuid,
        "code" => %{
          "type" => "string",
          "writeOnly" => true,
          "pattern" => "^[0-9]{6}$",
          "description" =>
            "Send the current authenticator code if login returns 401 mfa_required."
        }
      },
      ["code"]
    )
  end

  defp session do
    envelope(%{
      "token" => %{"type" => "string", "pattern" => "^bfo_[a-zA-Z0-9_-]{43}$"},
      "tenant_id" => @uuid,
      "user_id" => @uuid,
      "expires_at" => %{"type" => "string", "format" => "date-time"}
    })
  end

  defp envelope(data) do
    object(%{"object" => literal("operator_session"), "data" => object(data)})
  end

  defp item do
    object(
      %{
        "id" => @uuid,
        "action" => %{
          "type" => "string",
          "enum" => ~w(import_invoice record_payment create_journal apply_deposit categorize)
        },
        "revision" => @string,
        "draft_key" => Map.put(draft_key(), "type", ["string", "null"]),
        "original_accounts" => Map.put(array(@uuid, 1), "type", ["array", "null"]),
        "customer_id" => Map.put(@uuid, "type", ["string", "null"]),
        "customer_name" => %{"type" => ["string", "null"]},
        "item_names" => %{
          "type" => ["object", "null"],
          "additionalProperties" => @string,
          "description" => "Names of the products and services on an invoice, by item ID."
        },
        "payload" => %{"type" => "object", "additionalProperties" => true},
        "status" => %{
          "type" => "string",
          "enum" => ~w(pending_review applied dismissed failed held)
        },
        "document_id" => %{"type" => ["string", "null"], "format" => "uuid"},
        "message" => %{"type" => ["string", "null"]},
        "evidence" => Map.put(object(@evidence), "type", ["object", "null"])
      },
      ~w(document_id message evidence draft_key original_accounts customer_id customer_name item_names)
    )
  end

  defp draft_key, do: %{"type" => "string", "pattern" => "^[0-9a-f]{128}$"}

  defp change do
    drafts =
      Proposal.batch_submissions() ++
        [
          object(%{"action" => literal("create_journal"), "payload" => journal()}),
          object(%{"action" => literal("apply_deposit"), "payload" => deposit()}),
          object(%{"action" => literal("categorize"), "payload" => category()})
        ]

    %{
      "oneOf" =>
        Enum.map(drafts, &put_in(&1, ["properties", "draft_key"], draft_key())) ++
          [
            object(%{"action" => literal("rename"), "title" => @title})
            |> Map.put("description", "Allowed only as the first change in a request."),
            object(%{"action" => literal("include"), "id" => @uuid}),
            object(%{"action" => literal("dismiss"), "id" => @uuid}),
            object(%{
              "action" => literal("set_invoice_accounts"),
              "id" => @uuid,
              "account_ids" => Map.put(array(@uuid, 1), "maxItems", 1000)
            })
          ]
    }
  end

  defp journal do
    line =
      object(
        %{
          "account_id" => @uuid,
          "memo" => @memo,
          "debit_amount" => @amount,
          "credit_amount" => @amount
        },
        ~w(memo debit_amount credit_amount)
      )
      |> exactly_one("debit_amount", "credit_amount")

    object(
      %{
        "entry_date" => %{"type" => "string", "format" => "date"},
        "memo" => @memo,
        "currency" => @usd,
        "lines" => Map.put(array(line, 2), "maxItems", 100)
      },
      ["memo"]
    )
  end

  defp deposit do
    bank_fields()
    |> Map.merge(%{
      "invoice_id" => @uuid,
      "invoice_proposal_id" => @uuid,
      "customer_id" => @uuid,
      "deposit_to_account_id" => @uuid,
      "amount" => @amount
    })
    |> object(~w(invoice_id invoice_proposal_id))
    |> exactly_one("invoice_id", "invoice_proposal_id")
  end

  defp category do
    bank_fields()
    |> Map.merge(%{
      "expense_account_id" => @uuid,
      "amount" => %{"type" => "string", "pattern" => "^-[0-9]{1,12}(?:[.][0-9]{1,2})?$"}
    })
    |> object()
  end

  defp bank_fields do
    %{
      "bank_transaction_id" => @uuid,
      "bank_account_id" => @uuid,
      "currency" => @usd,
      "posted_at" => %{"type" => "string", "format" => "date-time"}
    }
  end

  defp execution, do: object(Map.put(@selection, "fingerprint", @digest))

  defp preview do
    line =
      object(%{
        "account_id" => @uuid,
        "account_name" => @string,
        "account_type" => @string,
        "debit" => @string,
        "credit" => @string
      })

    effect =
      object(%{
        "id" => @uuid,
        "kind" => @string,
        "digest" => @digest,
        "fingerprint" => @digest,
        "checks" => %{
          "type" => "object",
          "additionalProperties" => %{"type" => "string", "enum" => ["passed", "failed"]}
        },
        "semantic_hash" => Map.put(@digest, "type", ["string", "null"]),
        "read_set_fingerprint" => Map.put(@digest, "type", ["string", "null"]),
        "blockers" => array(@string),
        "warnings" => array(@string),
        "lines" => array(line),
        "currency" => @string,
        "debits" => @string,
        "credits" => @string
      })

    totals =
      Map.new(~w(currency debits credits assets liabilities equity net_income), &{&1, @string})

    object(%{
      "fingerprint" => @digest,
      "ready" => %{"type" => "boolean"},
      "items" => array(effect),
      "totals" => array(object(totals))
    })
  end

  defp path_parameter(name),
    do: %{"name" => name, "in" => "path", "required" => true, "schema" => @uuid}

  defp content(schema), do: %{"application/json" => %{"schema" => schema}}
  defp literal(value), do: %{"type" => "string", "enum" => [value]}
  defp list(item), do: object(%{"data" => array(item)})
  defp array(item, min \\ 0), do: %{"type" => "array", "items" => item, "minItems" => min}

  defp exactly_one(schema, first, second) do
    Map.put(schema, "oneOf", [%{"required" => [first]}, %{"required" => [second]}])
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

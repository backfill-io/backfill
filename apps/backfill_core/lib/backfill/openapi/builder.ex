# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.Builder do
  @moduledoc false
  # Builds the OpenAPI 3.1 spec map from the route registry and data contracts.
  # Called at compile time by `Backfill.OpenAPI`.

  alias Backfill.OpenAPI.Operator
  alias Backfill.OpenAPI.Proposal
  alias Backfill.OpenAPI.Records
  alias Backfill.OpenAPI.RouteRegistry

  @generated_input_fields MapSet.new(~w(
    id
    object
    source_id
    source_system
    connection_id
    tenant_id
    created_at
    updated_at
    deleted
  ))

  @example_uuid "7f9c2e8a-4d3b-4f6a-9a71-2f4c9c6c2b1a"

  def build_spec do
    entries = RouteRegistry.entries()
    schemas = build_component_schemas(entries)

    %{
      "openapi" => "3.1.0",
      "info" => %{
        "title" => "Backfill API",
        "version" => "1.0.0",
        "description" =>
          "REST API for Backfill — the modern bookkeeping platform. " <>
            "API clients use bearer tokens. Human proposal review requires a separate operator session. " <>
            "Resource endpoints use Stripe-style record/list envelopes; " <>
            "errors use status/code/message envelopes with request_id correlation."
      },
      "servers" => [
        %{"url" => "/", "description" => "This Backfill instance"}
      ],
      "security" => [%{"BearerAuth" => []}],
      "paths" => build_paths(entries, schemas),
      "components" => %{
        "securitySchemes" => %{
          "BearerAuth" => %{
            "type" => "http",
            "scheme" => "bearer",
            "description" => "API key passed as Bearer token"
          },
          "OperatorSession" => %{
            "type" => "http",
            "scheme" => "bearer",
            "description" =>
              "Fifteen-minute human review token from POST /v1/operator/session. API keys are rejected."
          }
        },
        "schemas" => schemas
      },
      "tags" => build_tags(entries)
    }
  end

  # ── Paths ─────────────────────────────────────────────────────────

  defp build_paths(entries, component_schemas) do
    contract_paths =
      entries
      |> Enum.flat_map(&paths_for_entry(&1, component_schemas))
      |> Enum.reduce(%{}, fn {path, ops}, acc ->
        Map.update(acc, path, ops, &Map.merge(&1, ops))
      end)

    contract_paths
    |> Map.merge(RouteRegistry.manual_paths())
    |> Map.merge(Operator.paths())
    |> Map.new(fn {path, operations} ->
      {path,
       Map.new(operations, fn {method, operation} ->
         {method, operation |> common_contract(method) |> restricted_scopes(path, method)}
       end)}
    end)
  end

  # A constrained request can use an explicit set of narrower grants.
  # Keep ordinary required scopes accurate for the full operation.
  @restricted %{
    "/v1/invoices" => :invoice_create,
    "/v1/invoices/{id}/post" => :invoice_post,
    "/v1/invoices/{id}/submit" => :invoice_submit,
    "/v1/invoices/{id}/approve" => :invoice_approve,
    "/v1/attachments" => :invoice_pdf,
    "/v1/payments" => :payment_create,
    "/v1/journal_entries" => :journal_create,
    "/v1/bank/transactions/batch" => :bank_expenses,
    "/v1/bank/transactions/{id}/apply_payment" => :invoice_deposit
  }
  defp restricted_scopes(operation, path, "post") when is_map_key(@restricted, path) do
    scopes = Backfill.BookkeepingAccess.required_scopes(Map.fetch!(@restricted, path))
    Map.put(operation, "x-backfill-restricted-scopes", scopes)
  end

  defp restricted_scopes(operation, _path, _method), do: operation

  defp paths_for_entry(entry, component_schemas) do
    collection_ops =
      entry.operations
      |> Enum.filter(&(&1 in [:index, :create]))
      |> Map.new(&operation_for(&1, entry, component_schemas))

    item_ops =
      entry.operations
      |> Enum.filter(&(&1 in [:show, :update, :delete]))
      |> Map.new(&operation_for(&1, entry, component_schemas))

    custom_ops =
      Enum.map(entry.custom_actions, fn action ->
        {
          "#{entry.path_prefix}/{#{entry.id_param}}/#{action.action}",
          %{
            to_string(action.method) =>
              %{
                "tags" => [entry.tag],
                "summary" => action.description,
                "operationId" => operation_id(camel_action(action.action), entry),
                "parameters" =>
                  [id_parameter(entry.id_param)] ++
                    command_idempotency_parameters(entry),
                "responses" => %{
                  "200" => action_response(action, entry, component_schemas),
                  "401" => error_ref("Unauthorized"),
                  "403" => error_ref("Forbidden"),
                  "404" => error_ref("Not found"),
                  "409" => error_ref("Conflict"),
                  "422" => error_ref("Validation error"),
                  "500" => error_ref("Failed to fetch record or perform action")
                },
                "security" => [%{"BearerAuth" => []}]
              }
              |> maybe_put("requestBody", action.request_body)
              |> maybe_put("deprecated", action.deprecated)
              |> put_previous_id(operation_id(action.action, entry))
              |> put_scope_metadata(
                action.required_scopes || entry.write_scopes,
                action.scope_mode || entry.write_scope_mode
              )
          }
        }
      end)

    pairs = []

    pairs =
      if map_size(collection_ops) > 0,
        do: [{entry.path_prefix, collection_ops} | pairs],
        else: pairs

    pairs =
      if map_size(item_ops) > 0,
        do: [{"#{entry.path_prefix}/{#{entry.id_param}}", item_ops} | pairs],
        else: pairs

    pairs ++ custom_ops
  end

  defp operation_for(:index, entry, component_schemas) do
    params =
      RouteRegistry.pagination_parameters(entry.page_size_limit) ++
        Enum.map(entry.query_params, fn qp ->
          %{
            "name" => qp.name,
            "in" => "query",
            "schema" => qp.schema,
            "description" => qp.description
          }
        end)

    {"get",
     %{
       "tags" => [entry.tag],
       "summary" => "List #{entry.tag |> String.downcase()}",
       "operationId" => "list" <> Macro.camelize(collection_name(entry)),
       "parameters" => params,
       "responses" => %{
         "200" => list_response(entry, component_schemas),
         "401" => error_ref("Unauthorized"),
         "403" => error_ref("Forbidden"),
         "422" => error_ref("Invalid filter or pagination parameter")
       },
       "security" => [%{"BearerAuth" => []}]
     }
     |> put_previous_id(operation_id("list", entry))
     |> put_scope_metadata(entry.read_scopes)}
  end

  defp operation_for(:show, entry, component_schemas) do
    {"get",
     %{
       "tags" => [entry.tag],
       "summary" => "Get a #{singular_name(entry)}",
       "operationId" => operation_id("get", entry),
       "parameters" => [id_parameter(entry.id_param)],
       "responses" => %{
         "200" => detail_response(entry, component_schemas),
         "401" => error_ref("Unauthorized"),
         "403" => error_ref("Forbidden"),
         "404" => error_ref("Not found"),
         "500" => error_ref("Failed to fetch record")
       },
       "security" => [%{"BearerAuth" => []}]
     }
     |> put_scope_metadata(entry.read_scopes)}
  end

  defp operation_for(:create, entry, component_schemas) do
    input_schema = entry_input_schema(entry)

    {"post",
     %{
       "tags" => [entry.tag],
       "summary" => "Create a #{singular_name(entry)}",
       "operationId" => operation_id("create", entry),
       "parameters" => command_idempotency_parameters(entry),
       "requestBody" => %{
         "required" => true,
         "content" => %{
           "application/json" => %{
             "schema" => %{"$ref" => "#/components/schemas/#{schema_name(entry)}Input"},
             "example" => schema_example(input_schema, nil, component_schemas)
           }
         }
       },
       "responses" => %{
         "201" => record_response(entry, "Created", component_schemas),
         "401" => error_ref("Unauthorized"),
         "403" => error_ref("Forbidden"),
         "422" => error_ref("Validation error")
       },
       "security" => [%{"BearerAuth" => []}]
     }
     |> put_scope_metadata(entry.create_scopes || entry.write_scopes, entry.write_scope_mode)}
  end

  defp operation_for(:update, entry, component_schemas) do
    input_schema = entry_update_input_schema(entry)

    {"put",
     %{
       "tags" => [entry.tag],
       "summary" => "Update a #{singular_name(entry)}",
       "operationId" => operation_id("update", entry),
       "parameters" => [id_parameter(entry.id_param)] ++ command_idempotency_parameters(entry),
       "requestBody" => %{
         "required" => true,
         "content" => %{
           "application/json" => %{
             "schema" => %{"$ref" => "#/components/schemas/#{schema_name(entry)}UpdateInput"},
             "example" => schema_example(input_schema, nil, component_schemas)
           }
         }
       },
       "responses" => %{
         "200" => show_response(entry, component_schemas),
         "401" => error_ref("Unauthorized"),
         "403" => error_ref("Forbidden"),
         "404" => error_ref("Not found"),
         "500" => error_ref("Failed to fetch or update record"),
         "422" => error_ref("Validation error")
       },
       "security" => [%{"BearerAuth" => []}]
     }
     |> put_scope_metadata(entry.write_scopes, entry.write_scope_mode)}
  end

  defp operation_for(:delete, entry, component_schemas) do
    {"delete",
     %{
       "tags" => [entry.tag],
       "summary" => "Delete a #{singular_name(entry)}",
       "operationId" => operation_id("delete", entry),
       "parameters" => [id_parameter(entry.id_param)] ++ command_idempotency_parameters(entry),
       "responses" => %{
         "200" => %{
           "description" => "Deleted",
           "content" => %{
             "application/json" => %{
               "schema" => delete_schema(entry, component_schemas)
             }
           }
         },
         "401" => error_ref("Unauthorized"),
         "403" => error_ref("Forbidden"),
         "404" => error_ref("Not found"),
         "500" => error_ref("Failed to fetch or delete record")
       },
       "security" => [%{"BearerAuth" => []}]
     }
     |> maybe_put("description", entry.delete_description)
     |> put_scope_metadata(entry.write_scopes, entry.write_scope_mode)}
  end

  defp delete_schema(%{object_name: "invoice"}, schemas) do
    schemas["DeletedEnvelope"]
    |> put_in(["properties", "object"], %{"type" => "string", "enum" => ["invoice"]})
    |> update_in(["properties"], &Map.delete(&1, "voided"))
    |> Map.update!("required", &["tombstoned" | &1])
  end

  defp delete_schema(%{contract: Backfill.Contracts.Canonical.BillPayment}, schemas) do
    schemas["DeletedEnvelope"]["properties"]
    |> Map.take(~w(id deleted))
    |> Map.put("object", %{"type" => "string", "enum" => ["bill_payment"]})
    |> Map.put("deletion_mode", %{"type" => "string", "enum" => ["tombstoned"]})
    |> Records.record()
  end

  defp delete_schema(_entry, _schemas), do: %{"$ref" => "#/components/schemas/DeletedEnvelope"}

  # ── Component Schemas ─────────────────────────────────────────────

  defp build_component_schemas(entries) do
    resource_schemas =
      entries
      |> Enum.flat_map(fn entry ->
        name = schema_name(entry)
        input_schema = entry_input_schema(entry)
        record_schema = entry_record_schema(entry)

        input = {"#{name}Input", input_schema}

        update_input = {
          "#{name}UpdateInput",
          entry_update_input_schema(entry)
        }

        record = {"#{name}Record", record_schema}

        [input, update_input, record]
      end)
      |> Enum.into(%{})

    schemas = Map.merge(resource_schemas, shared_schemas())

    Map.new(schemas, fn {name, schema} ->
      {name, add_schema_examples(schema, nil, schemas)}
    end)
    |> Map.put("ReportRow", RouteRegistry.report_row_schema())
    |> Map.merge(Operator.schemas())
  end

  defp entry_input_schema(entry) do
    schema = Map.get(entry, :input_schema) || entry.contract.json_schema()

    pruned = prune_generated_input_fields(schema, generated_input_fields(entry))

    # AccountIngest accepts a caller-provided identity only on creation.
    if entry.contract == Backfill.Contracts.Surface.Account do
      put_in(pruned, ["properties", "account_id"], schema["properties"]["account_id"])
    else
      pruned
    end
  end

  defp entry_update_input_schema(entry) do
    schema =
      Map.get(entry, :update_input_schema) ||
        Map.put(entry_input_schema(entry), "required", [])

    prune_generated_input_fields(schema, generated_input_fields(entry))
  end

  defp entry_record_schema(entry) do
    schema =
      Map.get(entry, :record_schema) ||
        entry.contract.json_schema()

    schema
    |> Map.put("type", "object")
    |> Map.put("description", "A #{object_name(entry)} record as returned by the API")
  end

  defp shared_schemas do
    %{
      "ProposalInput" => Proposal.input_schema(),
      "ProposalRecord" => Proposal.record_schema(),
      "RecordEnvelope" => %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string", "format" => "uuid"},
          "object" => %{"type" => "string"},
          "data" => %{"type" => "object"}
        },
        "required" => ["id", "object", "data"]
      },
      "ListEnvelope" => %{
        "type" => "object",
        "properties" => %{
          "object" => %{"type" => "string", "enum" => ["list"]},
          "data" => %{
            "type" => "array",
            "items" => %{"$ref" => "#/components/schemas/RecordEnvelope"}
          },
          "pagination" => %{"$ref" => "#/components/schemas/Pagination"}
        },
        "required" => ["object", "data", "pagination"]
      },
      "DeletedEnvelope" => %{
        "type" => "object",
        "properties" => %{
          "id" => %{"type" => "string", "format" => "uuid"},
          "object" => %{"type" => "string"},
          "deleted" => %{"type" => "boolean", "enum" => [true]},
          "tombstoned" => %{
            "type" => "boolean",
            "enum" => [true],
            "description" =>
              "True when delete preserved the resource and appended a canonical tombstone."
          },
          "voided" => %{
            "type" => "boolean",
            "enum" => [true],
            "description" =>
              "True when delete reversed a posted resource through its void action."
          }
        },
        "required" => ["id", "object", "deleted"]
      },
      "ErrorResponse" => %{
        "type" => "object",
        "properties" => %{
          "status" => %{"type" => "string", "enum" => ["error"]},
          "code" => %{"type" => "string"},
          "message" => %{"type" => "string"},
          "request_id" => %{"type" => "string"},
          "quarantine_id" => %{"type" => ["string", "null"]},
          "details" => %{"type" => ["object", "array"]},
          "errors" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["field", "code", "message"],
              "properties" => %{
                "field" => %{"type" => ["string", "null"]},
                "code" => %{"type" => "string"},
                "message" => %{
                  "oneOf" => [
                    %{"type" => "string"},
                    %{"type" => "array", "items" => %{"type" => "string"}}
                  ]
                }
              }
            }
          }
        },
        "required" => ["status", "code", "message"]
      },
      "Pagination" => %{
        "type" => "object",
        "properties" => %{
          "page" => %{"type" => "integer"},
          "limit" => %{"type" => "integer"},
          "total_count" => %{"type" => "integer"},
          "has_more" => %{"type" => "boolean"}
        },
        "required" => ["page", "limit", "total_count", "has_more"]
      }
    }
  end

  defp generated_input_fields(entry) do
    contract_fields =
      if function_exported?(entry.contract, :fields, 0) do
        entry.contract.fields()
      else
        []
      end

    contract_fields
    |> Enum.filter(&(&1.identity or &1.computed))
    |> Enum.map(&Atom.to_string(&1.name))
    |> MapSet.new()
    |> MapSet.union(@generated_input_fields)
  end

  defp prune_generated_input_fields(schema, generated_fields) when is_map(schema) do
    prune_generated_input_fields(schema, generated_fields, true)
  end

  defp prune_generated_input_fields(
         %{"properties" => properties} = schema,
         generated_fields,
         root?
       ) do
    {properties, dropped_fields} =
      Enum.reduce(properties, {%{}, []}, fn {name, property_schema}, {properties, dropped} ->
        if generated_input_field?(name, property_schema, generated_fields, root?) do
          {properties, [name | dropped]}
        else
          property_schema =
            prune_generated_input_fields(property_schema, @generated_input_fields, false)

          {Map.put(properties, name, property_schema), dropped}
        end
      end)

    schema
    |> Map.put("properties", properties)
    |> drop_required_fields(dropped_fields)
  end

  defp prune_generated_input_fields(%{"items" => items} = schema, _generated_fields, _root?) do
    Map.put(schema, "items", prune_generated_input_fields(items, @generated_input_fields, false))
  end

  defp prune_generated_input_fields(schema, _generated_fields, _root?), do: schema

  defp generated_input_field?(name, property_schema, generated_fields, true) do
    MapSet.member?(generated_fields, name) or source_identity_field?(property_schema)
  end

  defp generated_input_field?(name, _property_schema, _generated_fields, false) do
    MapSet.member?(@generated_input_fields, name)
  end

  defp source_identity_field?(%{"description" => description}) when is_binary(description) do
    description == "Source ID" or String.contains?(description, "source_id")
  end

  defp source_identity_field?(_property_schema), do: false

  defp drop_required_fields(schema, []), do: schema

  defp drop_required_fields(%{"required" => required} = schema, fields) do
    Map.put(schema, "required", Enum.reject(List.wrap(required), &(&1 in fields)))
  end

  defp drop_required_fields(schema, _fields), do: schema

  # ── Tags ──────────────────────────────────────────────────────────

  defp build_tags(entries) do
    entries
    |> Enum.map(& &1.tag)
    |> Enum.uniq()
    |> Kernel.++([
      "Reports",
      "Datasets",
      "Attachments",
      "Proposals",
      "Operator",
      "Access",
      "Summary"
    ])
    |> Enum.map(&%{"name" => &1})
  end

  # ── Helpers ───────────────────────────────────────────────────────

  # Human operations opt into their own idempotency contract. The API client
  # replay plug must never store a login response or a financial preview.
  defp common_contract(%{"tags" => ["Operator"]} = operation, _method) do
    put_in(operation, ["responses", "429"], rate_limit_response())
  end

  # The replay plug checks all API client POST requests. Other writes only accept a key
  # when the controller passes it to a command or explicitly requires it.
  defp common_contract(operation, method) do
    params = Map.get(operation, "parameters", [])
    key = Enum.find(params, &(&1["name"] == "Idempotency-Key"))

    operation =
      if method == "post" and is_nil(key) do
        Map.put(operation, "parameters", params ++ [optional_idempotency_parameter(:replay)])
      else
        operation
      end

    update_in(operation, ["responses"], fn responses ->
      responses =
        responses
        |> Map.put("429", rate_limit_response())
        |> Map.put_new("422", error_ref("Validation error"))

      if method == "post" or key["required"] == false do
        responses
        |> Map.put_new("400", error_ref("Invalid request or idempotency key"))
        |> Map.put_new("409", error_ref("Conflict"))
      else
        responses
      end
    end)
  end

  defp rate_limit_response do
    Map.put(error_ref("Too many requests"), "headers", %{
      "Retry-After" => %{
        "description" => "Seconds until retry",
        "schema" => %{"type" => "integer"}
      }
    })
  end

  defp command_idempotency_parameters(%{idempotency: :required}),
    do: [RouteRegistry.required_idempotency_parameter()]

  defp command_idempotency_parameters(%{idempotency: :command}),
    do: [optional_idempotency_parameter(:command)]

  defp command_idempotency_parameters(_entry), do: []

  defp optional_idempotency_parameter(mode) do
    description =
      if mode == :command do
        "Stable visible-ASCII command identity. When omitted, Backfill uses the accepted request ID."
      else
        "Optional visible-ASCII key for replaying the same request."
      end

    %{
      "name" => "Idempotency-Key",
      "in" => "header",
      "required" => false,
      "schema" => %{
        "type" => "string",
        "minLength" => 1,
        "maxLength" => 255,
        "pattern" => "^[!-~]+$"
      },
      "description" => description
    }
  end

  defp action_response(%{response_schema: nil}, entry, component_schemas),
    do: record_response(entry, "Success", component_schemas)

  defp action_response(action, _entry, component_schemas),
    do: json_success_response(action.response_schema, "Success", component_schemas)

  defp id_parameter(name) do
    %{
      "name" => name,
      "in" => "path",
      "required" => true,
      "schema" => %{"type" => "string"},
      "description" => "Resource identifier"
    }
  end

  # Specialize the shared envelopes before generating examples and types.
  # Intersecting an unconstrained data object with the specific record in
  # TypeScript would still let clients access arbitrary fields on the record.
  defp record_envelope(entry, schemas) do
    schemas["RecordEnvelope"]
    |> put_in(["properties", "object"], %{"type" => "string", "enum" => [object_name(entry)]})
    |> put_in(["properties", "data"], %{
      "$ref" => "#/components/schemas/#{schema_name(entry)}Record"
    })
  end

  defp record_response(entry, description, schemas) do
    json_success_response(record_envelope(entry, schemas), description, schemas)
  end

  defp detail_response(%{path_prefix: "/v1/invoices"} = entry, schemas) do
    schema =
      update_in(record_envelope(entry, schemas), ["properties", "data"], fn record ->
        %{
          "allOf" => [
            record,
            %{
              "type" => "object",
              "required" => ["approval_revision"],
              "properties" => %{"approval_revision" => RouteRegistry.approval_revision()}
            }
          ]
        }
      end)

    json_success_response(schema, "Success", schemas)
  end

  defp detail_response(entry, schemas), do: show_response(entry, schemas)

  defp show_response(entry, schemas) do
    schema = entry.show_response_schema || record_envelope(entry, schemas)
    json_success_response(schema, "Success", schemas)
  end

  defp list_response(entry, schemas) do
    schema =
      entry.index_response_schema ||
        put_in(
          schemas["ListEnvelope"],
          ["properties", "data", "items"],
          record_envelope(entry, schemas)
        )

    json_success_response(schema, "Success", schemas)
  end

  defp json_success_response(schema, description, component_schemas) do
    %{
      "description" => description,
      "content" => %{
        "application/json" => %{
          "schema" => schema,
          "example" => schema_example(schema, nil, component_schemas)
        }
      }
    }
  end

  defp put_scope_metadata(operation, nil), do: operation

  defp put_scope_metadata(operation, scopes) do
    put_scope_metadata(operation, scopes, nil)
  end

  defp put_scope_metadata(operation, scopes, scope_mode) do
    operation
    |> Map.put("x-backfill-required-scopes", List.wrap(scopes))
    |> maybe_put("x-backfill-scope-mode", scope_mode)
  end

  defp add_schema_examples(%{"properties" => properties} = schema, _field_name, component_schemas) do
    properties =
      Map.new(properties, fn {name, property_schema} ->
        {name, add_schema_examples(property_schema, name, component_schemas)}
      end)

    schema
    |> Map.put("properties", properties)
    |> maybe_add_schema_items_examples(component_schemas)
  end

  defp add_schema_examples(%{"items" => items} = schema, _field_name, component_schemas) do
    Map.put(schema, "items", add_schema_examples(items, nil, component_schemas))
  end

  defp add_schema_examples(%{"allOf" => schemas} = schema, _field_name, component_schemas) do
    Map.put(schema, "allOf", Enum.map(schemas, &add_schema_examples(&1, nil, component_schemas)))
  end

  defp add_schema_examples(schema, field_name, component_schemas) when is_map(schema) do
    schema = maybe_add_schema_items_examples(schema, component_schemas)

    case schema_example(schema, field_name, component_schemas) do
      nil -> schema
      example -> Map.put_new(schema, "example", example)
    end
  end

  defp maybe_add_schema_items_examples(%{"items" => items} = schema, component_schemas) do
    Map.put(schema, "items", add_schema_examples(items, nil, component_schemas))
  end

  defp maybe_add_schema_items_examples(schema, _component_schemas), do: schema

  defp schema_example(%{"writeOnly" => true}, _, _), do: nil
  defp schema_example(%{"example" => value}, _, _), do: value

  defp schema_example(%{"oneOf" => [first | _]}, field, schemas),
    do: schema_example(first, field, schemas)

  defp schema_example(
         %{"$ref" => "#/components/schemas/" <> schema_name},
         field_name,
         component_schemas
       ) do
    case Map.get(component_schemas, schema_name) do
      nil -> nil
      schema -> schema_example(schema, field_name, component_schemas)
    end
  end

  defp schema_example(%{"allOf" => schemas}, field_name, component_schemas) do
    schemas
    |> Enum.map(&schema_example(&1, field_name, component_schemas))
    |> Enum.reject(&is_nil/1)
    |> merge_schema_examples()
  end

  defp schema_example(%{"properties" => properties}, _field_name, component_schemas) do
    properties
    |> Enum.map(fn {name, property_schema} ->
      {name, schema_example(property_schema, name, component_schemas)}
    end)
    |> Enum.reject(fn {name, example} ->
      is_nil(example) and properties[name]["type"] != "null"
    end)
    |> case do
      [] -> nil
      pairs -> Map.new(pairs)
    end
  end

  defp schema_example(%{"items" => items}, field_name, component_schemas) do
    case schema_example(items, singular_field_name(field_name), component_schemas) do
      nil -> nil
      item_example -> [item_example]
    end
  end

  defp schema_example(%{"enum" => [first | _]}, _field_name, _component_schemas), do: first

  defp schema_example(%{"type" => types} = schema, field_name, component_schemas)
       when is_list(types) do
    types
    |> Enum.reject(&(&1 == "null"))
    |> List.first()
    |> case do
      nil -> nil
      type -> schema_example(Map.put(schema, "type", type), field_name, component_schemas)
    end
  end

  defp schema_example(%{"format" => "uuid"}, _field_name, _component_schemas), do: @example_uuid
  defp schema_example(%{"format" => "date"}, _field_name, _component_schemas), do: "2026-07-02"

  defp schema_example(%{"format" => "date-time"}, _field_name, _component_schemas),
    do: "2026-07-02T12:00:00Z"

  defp schema_example(%{"format" => "uri"}, _field_name, _component_schemas),
    do: "https://example.com/webhooks/backfill"

  defp schema_example(%{"type" => "string"}, name, _)
       when name in ~w(quantity quantity_on_hand return_quantity reorder_point), do: "2"

  defp schema_example(%{"type" => "string"}, name, _)
       when name in ~w(tax_rate historical_rate), do: "0.05"

  defp schema_example(%{"type" => "string"}, field_name, _component_schemas) do
    cond do
      id_field?(field_name) -> @example_uuid
      money_field?(field_name) -> "123.45"
      field_name in ~w(currency settlement_currency document_currency) -> "USD"
      field_name == "email" -> "developer@example.com"
      field_name == "url" -> "https://example.com/webhooks/backfill"
      field_name == "status" -> "draft"
      field_name == "object" -> "customer"
      true -> "Example"
    end
  end

  defp schema_example(%{"type" => "integer"}, _field_name, _component_schemas), do: 1
  defp schema_example(%{"type" => "number"}, _field_name, _component_schemas), do: 0.95
  defp schema_example(%{"type" => "boolean"}, _field_name, _component_schemas), do: true
  defp schema_example(%{"type" => "object"}, _field_name, _component_schemas), do: %{}
  defp schema_example(_schema, _field_name, _component_schemas), do: nil

  defp merge_schema_examples([]), do: nil

  defp merge_schema_examples(examples) do
    if Enum.all?(examples, &is_map/1) do
      Enum.reduce(examples, %{}, fn example, acc -> Map.merge(acc, example) end)
    else
      List.first(examples)
    end
  end

  defp money_field?(field_name) when is_binary(field_name) do
    String.contains?(field_name, "amount") or String.contains?(field_name, "balance") or
      String.contains?(field_name, "total") or String.contains?(field_name, "price") or
      field_name == "purchase_cost"
  end

  defp money_field?(_field_name), do: false

  defp id_field?(field_name) when is_binary(field_name) do
    field_name == "id" or String.ends_with?(field_name, "_id")
  end

  defp id_field?(_field_name), do: false

  defp singular_field_name(field_name) when is_binary(field_name) do
    String.trim_trailing(field_name, "s")
  end

  defp singular_field_name(field_name), do: field_name

  defp maybe_put(map, _key, value) when value in [nil, false], do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp error_ref(description) do
    %{
      "description" => description,
      "content" => %{
        "application/json" => %{
          "schema" => %{"$ref" => "#/components/schemas/ErrorResponse"}
        }
      }
    }
  end

  defp schema_name(entry) do
    Map.get(entry, :schema_name) ||
      entry.contract
      |> Module.split()
      |> List.last()
  end

  defp singular_name(entry) do
    object_name(entry)
    |> String.replace("_", " ")
  end

  defp collection_name(%{path_prefix: "/v1/" <> path}), do: String.replace(path, "/", "_")

  defp camel_action(action) do
    [verb | parts] = String.split(action, "_")
    verb <> Enum.map_join(parts, &String.capitalize/1)
  end

  defp put_previous_id(%{"operationId" => id} = operation, id), do: operation

  defp put_previous_id(operation, id),
    do: Map.put(operation, "x-backfill-previous-operation-id", id)

  defp operation_id(action, entry) do
    object = object_name(entry)
    "#{action}#{Macro.camelize(object)}"
  end

  defp object_name(entry) do
    Map.get(entry, :object_name) || entry.contract.object_name()
  end
end

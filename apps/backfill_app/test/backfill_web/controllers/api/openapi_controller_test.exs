# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.OpenAPIControllerTest do
  use BackfillWeb.ConnCase, async: true

  alias Backfill.Inbound.Payloads

  @undocumented_router_operations MapSet.new()

  @example_uuid "7f9c2e8a-4d3b-4f6a-9a71-2f4c9c6c2b1a"

  test "API tests dispatch through the contract validator" do
    assert @endpoint == BackfillWeb.OpenAPIContract
    assert @endpoint.path("/v1/invoices") == BackfillWeb.Endpoint.path("/v1/invoices")
  end

  test "invoice responses allow a stored date or an original timestamp" do
    due_at =
      Backfill.OpenAPI.spec()["components"]["schemas"]["InvoiceRecord"]["properties"]["due_at"]

    schema = ExJsonSchema.Schema.resolve(due_at)
    assert :ok = ExJsonSchema.Validator.validate(schema, "2026-07-23")
    assert :ok = ExJsonSchema.Validator.validate(schema, "2026-07-23T12:00:00Z")
    assert {:error, _} = ExJsonSchema.Validator.validate(schema, "not a date")
  end

  describe "GET /openapi.json" do
    test "returns valid OpenAPI 3.1 spec", %{conn: conn} do
      conn = get(conn, "/openapi.json")

      assert %{
               "openapi" => "3.1.0",
               "info" => %{"title" => "Backfill API", "version" => "1.0.0"},
               "servers" => [%{"url" => "/"}],
               "paths" => paths,
               "components" => %{"schemas" => schemas, "securitySchemes" => _},
               "tags" => tags
             } = json_response(conn, 200)

      assert is_map(paths)
      assert is_map(schemas)
      assert is_list(tags)
    end

    test "includes all route registry paths", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      # Contract-backed routes
      assert Map.has_key?(paths, "/v1/customers")
      assert Map.has_key?(paths, "/v1/customers/{id}")
      assert Map.has_key?(paths, "/v1/vendors")
      assert Map.has_key?(paths, "/v1/items")
      assert Map.has_key?(paths, "/v1/invoices")
      assert Map.has_key?(paths, "/v1/journal_entries")
      assert Map.has_key?(paths, "/v1/expenses")
      assert Map.has_key?(paths, "/v1/sales_receipts")
      assert Map.has_key?(paths, "/v1/vendor_bills")
      assert Map.has_key?(paths, "/v1/recurring_templates")
      assert Map.has_key?(paths, "/v1/credit_memos")
      assert Map.has_key?(paths, "/v1/payments")
      assert Map.has_key?(paths, "/v1/bill_payments")
      assert Map.has_key?(paths, "/v1/bank_transfers")
      assert Map.has_key?(paths, "/v1/deposits")
      assert Map.has_key?(paths, "/v1/accounts")
      assert Map.has_key?(paths, "/v1/accounts/bulk")
      assert Map.has_key?(paths, "/v1/quotes")
      assert Map.has_key?(paths, "/v1/purchase_orders")
      assert Map.has_key?(paths, "/v1/vendor_credits")
      assert Map.has_key?(paths, "/v1/refund_receipts")
      assert Map.has_key?(paths, "/v1/sales_orders")
      assert Map.has_key?(paths, "/v1/bank/accounts")
      assert Map.has_key?(paths, "/v1/bank/transactions")

      # Manual report paths
      assert Map.has_key?(paths, "/v1/reports/trial_balance")
      assert Map.has_key?(paths, "/v1/reports/income_statement")
      assert Map.has_key?(paths, "/v1/reports/balance_sheet")
      assert Map.has_key?(paths, "/v1/reports/trial_balance/export")
      assert Map.has_key?(paths, "/v1/reports/income_statement/export")
      assert Map.has_key?(paths, "/v1/reports/balance_sheet/export")
      assert Map.has_key?(paths, "/v1/reports/income_statement/export_pdf")
      assert Map.has_key?(paths, "/v1/reports/balance_sheet/export_pdf")
      assert Map.has_key?(paths, "/v1/reports/cash_flow")
      assert Map.has_key?(paths, "/v1/reports/cash_flow/export")
      assert Map.has_key?(paths, "/v1/reports/cash_flow/export_pdf")

      # Attachments
      assert Map.has_key?(paths, "/v1/attachments")
      assert Map.has_key?(paths, "/v1/attachments/{id}")
      assert Map.has_key?(paths, "/v1/attachments/{id}/download")

      # Outbound webhooks
      assert Map.has_key?(paths, "/v1/webhook_endpoints")
      assert Map.has_key?(paths, "/v1/webhook_endpoints/{id}")

      # Dataset and custom journal paths
      assert Map.has_key?(paths, "/v1/datasets")
      assert Map.has_key?(paths, "/v1/datasets/{id}")
      assert Map.has_key?(paths, "/v1/datasets/{id}/data")
      assert Map.has_key?(paths, "/v1/datasets/{id}/export")
      assert Map.has_key?(paths, "/v1/journal_entries/{id}/memo")
    end

    test "documents every static /v1 api-host router route", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      spec_operations =
        paths
        |> Enum.flat_map(fn {path, operations} ->
          operations
          |> Map.keys()
          |> Enum.map(&{&1, path})
        end)
        |> MapSet.new()

      router_operations =
        BackfillWeb.Router.__routes__()
        |> Enum.filter(&String.starts_with?(&1.path, "/v1"))
        |> Enum.map(fn route ->
          {normalize_router_verb(route.verb), normalize_router_path(route.path)}
        end)
        |> MapSet.new()

      missing_operations =
        router_operations
        |> MapSet.difference(spec_operations)
        |> MapSet.difference(@undocumented_router_operations)
        |> MapSet.to_list()
        |> Enum.sort()

      assert missing_operations == []
      assert MapSet.difference(spec_operations, router_operations) == MapSet.new()

      ids =
        for {_path, methods} <- paths,
            {_method, operation} <- methods,
            do: operation["operationId"]

      assert Enum.all?(ids, &is_binary/1)
      assert Enum.uniq(ids) == ids
    end

    test "includes correct CRUD operations for full-CRUD resources", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      # Customers: full CRUD
      assert Map.has_key?(paths["/v1/customers"], "get")
      assert Map.has_key?(paths["/v1/customers"], "post")
      assert Map.has_key?(paths["/v1/customers/{id}"], "get")
      assert Map.has_key?(paths["/v1/customers/{id}"], "put")
      assert Map.has_key?(paths["/v1/customers/{id}"], "delete")

      assert Map.has_key?(paths["/v1/accounts/{id}"], "get")
      assert Map.has_key?(paths["/v1/accounts/{id}"], "put")
      refute Map.has_key?(paths["/v1/accounts/{id}"], "delete")

      for path <- [
            "/v1/bill_payments/{id}",
            "/v1/bank_transfers/{id}",
            "/v1/deposits/{id}",
            "/v1/quotes/{id}",
            "/v1/purchase_orders/{id}",
            "/v1/vendor_credits/{id}",
            "/v1/refund_receipts/{id}",
            "/v1/sales_orders/{id}"
          ] do
        assert Map.has_key?(paths[path], "get"), path
        assert Map.has_key?(paths[path], "put"), path
        assert Map.has_key?(paths[path], "delete"), path
      end

      assert Map.has_key?(paths["/v1/webhook_endpoints"], "get")
      assert Map.has_key?(paths["/v1/webhook_endpoints"], "post")
      assert Map.has_key?(paths["/v1/webhook_endpoints/{id}"], "delete")
    end

    test "read-only resources omit create/update/delete", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      # Bank accounts: read only + custom sync
      bank_accounts = paths["/v1/bank/accounts"]
      assert Map.has_key?(bank_accounts, "get")
      refute Map.has_key?(bank_accounts, "post")
    end

    test "custom actions generate separate paths", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      assert paths["/v1/book"]["get"]["x-backfill-required-scopes"] == ["finance:read"]

      assert paths["/v1/invoices/{id}/settlement"]["get"]["x-backfill-required-scopes"] == [
               "finance:read"
             ]

      assert paths["/v1/invoices/{id}/post"]["post"]["x-backfill-required-scopes"] == [
               "finance:write"
             ]

      assert Map.has_key?(paths, "/v1/invoices/{id}/confirm")
      assert Map.has_key?(paths, "/v1/invoices/{id}/mark_paid")
      assert Map.has_key?(paths, "/v1/invoices/{id}/submit")
      assert Map.has_key?(paths, "/v1/invoices/{id}/approve")
      assert Map.has_key?(paths, "/v1/invoices/{id}/reject")
      assert Map.has_key?(paths, "/v1/invoices/{id}/void")
      assert Map.has_key?(paths, "/v1/expenses/{id}/submit")
      assert Map.has_key?(paths, "/v1/sales_receipts/{id}/approve")
      assert Map.has_key?(paths, "/v1/vendor_bills/{id}/reject")
      assert Map.has_key?(paths, "/v1/credit_memos/{id}/void")
      assert Map.has_key?(paths, "/v1/journal_entries/{id}/confirm")
      assert Map.has_key?(paths, "/v1/bank/accounts/{id}/sync")
      assert Map.has_key?(paths, "/v1/bank/transactions/{id}/reconcile")
      assert Map.has_key?(paths, "/v1/bank/transactions/{id}/unreconcile")
      assert Map.has_key?(paths, "/v1/bank/transactions/{id}/matches")

      assert Map.has_key?(paths["/v1/invoices/{id}/approve"]["post"]["responses"], "409")

      assert Map.has_key?(
               paths["/v1/bank/transactions/{id}/reconcile"]["post"]["responses"],
               "409"
             )

      assert Map.has_key?(paths["/v1/bank/transactions/{id}/matches"], "get")

      assert get_in(paths, ["/v1/invoices/{id}/confirm", "post", "deprecated"]) == true
      assert get_in(paths, ["/v1/invoices/{id}/mark_paid", "post", "summary"]) =~ "draft"

      deletion = get_in(paths, ["/v1/invoices/{id}", "delete", "description"])
      assert deletion =~ "409 Conflict"
      assert deletion =~ "partially paid"
      assert deletion =~ "payments or credits"
      assert deletion =~ "remains readable"

      assert get_in(paths, ["/v1/invoices/{id}/confirm", "post", "x-backfill-required-scopes"]) ==
               [
                 "finance:write"
               ]

      for {path, method} <- [
            {"/v1/invoices/{id}/post", "post"},
            {"/v1/invoices/{id}/submit", "post"},
            {"/v1/invoices/{id}/approve", "post"},
            {"/v1/invoices/{id}/reject", "post"},
            {"/v1/invoices/{id}/void", "post"},
            {"/v1/invoices/{id}/mark_paid", "post"},
            {"/v1/invoices/{id}/confirm", "post"},
            {"/v1/invoices/{id}", "delete"}
          ] do
        operation = get_in(paths, [path, method])

        assert Enum.any?(operation["parameters"], fn parameter ->
                 parameter["name"] == "Idempotency-Key" and parameter["in"] == "header"
               end)

        assert Map.has_key?(operation["responses"], "400")
        assert Map.has_key?(operation["responses"], "409")
      end
    end

    test "documents required scopes per operation", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      assert paths["/v1/items"]["post"]["x-backfill-required-scopes"] == ["finance:write"]

      assert paths["/v1/invoices/{id}/post"]["post"]["x-backfill-restricted-scopes"] == [
               "finance:read",
               "receivables:write"
             ]

      assert paths["/v1/journal_entries"]["post"]["x-backfill-restricted-scopes"] == [
               "finance:read",
               "journals:create"
             ]

      assert paths["/v1/bank/transactions/batch"]["post"]["x-backfill-restricted-scopes"] == [
               "finance:read",
               "banking:categorize"
             ]

      payment = paths["/v1/bank/transactions/{id}/apply_payment"]["post"]
      assert payment["x-backfill-scope-mode"] == "all"
      assert payment["x-backfill-required-scopes"] == ~w(finance:read banking:read finance:write)

      assert payment["x-backfill-restricted-scopes"] ==
               ~w(finance:read banking:read banking:apply_payment)

      approve = paths["/v1/invoices/{id}/approve"]["post"]
      assert approve["x-backfill-restricted-scopes"] == ~w(finance:read receivables:approve)
      assert approve["requestBody"]["required"] == false

      assert approve["requestBody"]["content"]["application/json"]["schema"]["properties"][
               "expected_revision"
             ]["pattern"] == "^[0-9a-f]{64}$"

      for method <- ~w(put delete) do
        operation = paths["/v1/items/{id}"][method]
        assert operation["x-backfill-required-scopes"] == ["finance:read", "finance:write"]
        assert operation["x-backfill-scope-mode"] == "all"
      end

      assert get_in(paths, ["/v1/invoices", "get", "x-backfill-required-scopes"]) == [
               "finance:read"
             ]

      assert get_in(paths, ["/v1/invoices", "post", "x-backfill-required-scopes"]) == [
               "finance:write"
             ]

      assert get_in(paths, ["/v1/recurring_templates", "get", "x-backfill-required-scopes"]) ==
               [
                 "finance:read"
               ]

      assert get_in(paths, ["/v1/recurring_templates", "post", "x-backfill-required-scopes"]) ==
               [
                 "finance:write"
               ]

      assert get_in(paths, ["/v1/bank/accounts", "get", "x-backfill-required-scopes"]) == [
               "banking:read"
             ]

      assert get_in(paths, ["/v1/bank/accounts/{id}/sync", "post", "x-backfill-required-scopes"]) ==
               [
                 "banking:write"
               ]

      assert get_in(paths, ["/v1/reports/trial_balance", "get", "x-backfill-required-scopes"]) ==
               [
                 "reports:read"
               ]

      assert get_in(paths, ["/v1/webhook_endpoints", "post", "x-backfill-required-scopes"]) == [
               "connectors:write"
             ]

      refute Enum.any?(Map.keys(paths), &String.starts_with?(&1, "/v1/extensions"))
    end

    test "only human sessions can review batches and login cannot be replayed", %{conn: conn} do
      spec = conn |> get("/openapi.json") |> json_response(200)
      assert spec["components"]["securitySchemes"]["OperatorSession"]["scheme"] == "bearer"
      paths = spec["paths"]
      session = paths["/v1/operator/session"]
      assert session["post"]["security"] == []
      assert session["post"]["parameters"] == []
      assert session["delete"]["security"] == [%{"OperatorSession" => []}]

      for {"/v1/proposal_batches" <> suffix, methods} <- paths, {verb, op} <- methods do
        assert op["security"] == [%{"OperatorSession" => []}]
        refute Map.has_key?(op, "x-backfill-required-scopes")
        key = Enum.find(op["parameters"], &(&1["name"] == "Idempotency-Key"))

        if verb == "post" and suffix != "/{id}/preview" do
          assert key["required"]
        else
          refute key
        end
      end
    end

    test "summary contracts constrain exact grants, dates and disclosed fields", %{conn: conn} do
      root = conn |> get("/openapi.json") |> json_response(200) |> ExJsonSchema.Schema.resolve()
      paths = root.schema["paths"]
      assert paths["/v1/access"]["get"]["security"] == [%{"BearerAuth" => []}]

      for {"/v1/summary/" <> name, %{"get" => op}} <- paths do
        scope =
          if String.starts_with?(name, "reports/"),
            do: "reports:summary",
            else: "finance:activity"

        assert op["x-backfill-required-scopes"] == [scope]
        assert op["x-backfill-scope-mode"] == "exact"

        assert op["responses"]["200"]["content"]["application/json"]["schema"][
                 "additionalProperties"
               ] == false

        names = for param <- op["parameters"], param["required"], do: param["name"]

        if name in ~w(reports/balance_sheet reports/trial_balance) do
          assert names == ["as_of_date"]
        else
          assert names == ["start_date", "end_date"]
        end
      end

      schema =
        paths["/v1/summary/activity/journals"]["get"]["responses"]["200"]["content"][
          "application/json"
        ]["schema"]

      item = schema["properties"]["data"]["items"]
      journal = %{"row" => 1, "available" => false, "date" => "2026-06-30", "status" => "draft"}
      assert ExJsonSchema.Validator.valid_fragment?(root, item, journal)

      refute ExJsonSchema.Validator.valid_fragment?(
               root,
               item,
               Map.put(journal, "id", @example_uuid)
             )

      refute ExJsonSchema.Validator.valid_fragment?(
               root,
               item,
               Map.put(journal, "memo", "sensitive")
             )

      refute ExJsonSchema.Validator.valid_fragment?(root, item, %{journal | "available" => true})
    end

    test "proposals expose only submission and status for the explicitly scoped client", %{
      conn: conn
    } do
      root = conn |> get("/openapi.json") |> json_response(200) |> ExJsonSchema.Schema.resolve()
      paths = root.schema["paths"]
      assert ["post"] == Map.keys(paths["/v1/proposals"])
      assert ["get"] == Map.keys(paths["/v1/proposals/{id}"])
      create = paths["/v1/proposals"]["post"]
      show = paths["/v1/proposals/{id}"]["get"]
      assert create["x-backfill-required-scopes"] == ["proposals:write"]
      assert show["x-backfill-required-scopes"] == ["proposals:write"]
      assert create["x-backfill-scope-mode"] == "exact"
      assert show["x-backfill-scope-mode"] == "exact"

      assert [%{"name" => "Idempotency-Key", "in" => "header", "required" => true}] =
               create["parameters"]

      schema = create["requestBody"]["content"]["application/json"]["schema"]

      body = %{
        "action" => "record_payment",
        "payload" => %{
          "deposit_account_id" => @example_uuid,
          "invoice_id" => @example_uuid,
          "payment_date" => "2026-06-10",
          "amount" => "30.00",
          "currency" => "USD"
        },
        "evidence" => [
          %{
            "filename" => "bank.jpg",
            "content_type" => "image/jpeg",
            "base64_content" => "/9j/2Q=="
          }
        ]
      }

      assert ExJsonSchema.Validator.valid_fragment?(root, schema, body)
      assert ExJsonSchema.Validator.valid_fragment?(root, schema, Map.delete(body, "evidence"))

      for invalid <- [
            put_in(body, ["payload", "invoice_proposal_id"], @example_uuid),
            update_in(body, ["payload"], &Map.delete(&1, "invoice_id")),
            put_in(body, ["payload", "amount"], 30),
            put_in(body, ["evidence", Access.at(0), "content_type"], "application/pdf"),
            Map.put(body, "evidence", []),
            Map.put(body, "evidence", body["evidence"] ++ body["evidence"]),
            Map.put(body, "status", "applied")
          ] do
        refute ExJsonSchema.Validator.valid_fragment?(root, schema, invalid)
      end

      line = %{"description" => "Work", "account_id" => @example_uuid, "amount" => "75.00"}
      priced = Map.merge(line, %{"quantity" => "3", "unit_price" => "25.00"})

      for {line, valid?} <- [
            {line, true},
            {Map.put(line, "item_id", @example_uuid), true},
            {Map.put(priced, "item_id", @example_uuid), true},
            {Map.put(line, "item_id", nil), false},
            {Map.put(line, "product", "Work"), false}
          ] do
        invoice = %{
          "action" => "import_invoice",
          "payload" => %{
            "customer_id" => @example_uuid,
            "document_number" => "INV-42",
            "document_date" => "2026-06-01",
            "due_date" => "2026-06-30",
            "currency" => "USD",
            "total_amount" => "75.00",
            "lines" => [line]
          }
        }

        assert ExJsonSchema.Validator.valid_fragment?(root, schema, invoice) == valid?
      end

      change = %{"$ref" => "#/components/schemas/ProposalBatchChange"}
      assert ExJsonSchema.Validator.valid_fragment?(root, change, body)
      assert ExJsonSchema.Validator.valid_fragment?(root, change, Map.delete(body, "evidence"))
      refute ExJsonSchema.Validator.valid_fragment?(root, change, Map.put(body, "evidence", []))
    end

    test "documents optional command identity on Expense and Invoice writes",
         %{
           conn: conn
         } do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      for resource <- ["expenses", "invoices"] do
        create = paths["/v1/#{resource}"]["post"]
        update = paths["/v1/#{resource}/{id}"]["put"]

        for operation <- [create, update] do
          idempotency =
            Enum.find(operation["parameters"], &(&1["name"] == "Idempotency-Key"))

          assert idempotency["in"] == "header"
          assert idempotency["required"] == false
          assert idempotency["schema"]["minLength"] == 1
          assert idempotency["schema"]["maxLength"] == 255
          assert idempotency["schema"]["pattern"] == "^[!-~]+$"
          assert idempotency["description"] =~ "visible-ASCII"
          assert idempotency["description"] =~ "request ID"
          assert Map.has_key?(operation["responses"], "409")
        end
      end

      assert Enum.any?(
               paths["/v1/expenses/{id}/submit"]["post"]["parameters"] || [],
               &(&1["name"] == "Idempotency-Key")
             )
    end

    test "all five manual journal writes require a key and only period-sensitive writes accept an unlock password",
         %{conn: conn} do
      spec = conn |> get("/openapi.json") |> json_response(200)
      paths = spec["paths"]
      schemas = spec["components"]["schemas"]
      create = paths["/v1/journal_entries"]["post"]
      update = paths["/v1/journal_entries/{id}"]["put"]
      delete = paths["/v1/journal_entries/{id}"]["delete"]
      confirm = paths["/v1/journal_entries/{id}/confirm"]["post"]
      memo = paths["/v1/journal_entries/{id}/memo"]["patch"]

      for operation <- [create, update, delete, confirm, memo] do
        assert operation["x-backfill-required-scopes"] == ["finance:write", "ledger:write"]
        assert operation["x-backfill-scope-mode"] == "any"

        assert [
                 %{
                   "in" => "header",
                   "required" => true,
                   "schema" => %{"minLength" => 1, "maxLength" => 255}
                 }
               ] =
                 Enum.filter(operation["parameters"], &(&1["name"] == "Idempotency-Key"))

        assert operation["responses"]["422"]
      end

      assert confirm["requestBody"]["required"] == false
      confirm_schema = confirm["requestBody"]["content"]["application/json"]["schema"]

      for schema <- [
            schemas["JournalEntryInput"],
            schemas["JournalEntryUpdateInput"],
            confirm_schema
          ] do
        assert %{"type" => "string", "writeOnly" => true} =
                 schema["properties"]["period_unlock_password"]

        refute Map.has_key?(schema["example"] || %{}, "period_unlock_password")
      end

      memo_schema = memo["requestBody"]["content"]["application/json"]["schema"]
      assert memo_schema["properties"]["memo"]["type"] == ["string", "null"]
      refute memo_schema["properties"]["period_unlock_password"]
      refute delete["requestBody"]
      assert memo["responses"]["404"]
      record = schemas["JournalEntryRecord"]
      refute record["properties"]["period_unlock_password"]
      refute record["properties"]["source_id"]
      refute record["properties"]["source_system"]
      assert "functional_totals" in record["required"]
      assert "line_ref" in record["properties"]["lines"]["items"]["required"]
    end

    test "journal and invoice create examples pass the same payload validators as the controllers",
         %{conn: conn} do
      spec = conn |> get("/openapi.json") |> json_response(200)
      schemas = spec["components"]["schemas"]

      journal =
        spec["paths"]["/v1/journal_entries"]["post"]["requestBody"]["content"]["application/json"]

      invoice =
        spec["paths"]["/v1/invoices"]["post"]["requestBody"]["content"]["application/json"]

      assert {:ok, %{status: "draft"}} =
               Payloads.JournalEntry.validate(journal["example"])

      assert schemas["JournalEntryInput"]["required"] == ["entry_date", "lines"]
      assert schemas["JournalEntryInput"]["properties"]["status"]["enum"] == ["draft", "posted"]
      assert schemas["JournalEntryInput"]["properties"]["lines"]["minItems"] == 2
      refute schemas["JournalEntryUpdateInput"]["properties"]["status"]

      assert {:ok, _} = Payloads.Invoice.validate(invoice["example"])

      assert {:error, {:invalid_payload, %{invoice_id: _}}} =
               Payloads.Invoice.validate(Map.delete(invoice["example"], "invoice_id"))

      assert "invoice_id" in schemas["InvoiceInput"]["required"]
    end

    test "attachment lists distinguish legacy inline files from downloadable records", %{
      conn: conn
    } do
      root = conn |> get("/openapi.json") |> json_response(200) |> ExJsonSchema.Schema.resolve()
      response = root.schema["paths"]["/v1/attachments"]["get"]["responses"]["200"]
      items = response["content"]["application/json"]["schema"]["properties"]["data"]["items"]

      legacy =
        BackfillWeb.Attachments.entry(%{
          legacy: true,
          kind: "receipt",
          filename: nil,
          content_type: nil,
          storage_path: "example/receipt"
        })

      assert ExJsonSchema.Validator.valid_fragment?(root, items, legacy)
      refute ExJsonSchema.Validator.valid_fragment?(root, items, Map.delete(legacy, "legacy"))
    end

    test "item write examples include decimal costs and inventory", %{conn: conn} do
      paths = get(conn, "/openapi.json") |> json_response(200) |> Map.fetch!("paths")

      for operation <- [paths["/v1/items"]["post"], paths["/v1/items/{id}"]["put"]] do
        example = operation["requestBody"]["content"]["application/json"]["example"]
        [location] = example["locations"]

        for item <- [example, location], key <- ~w(quantity_on_hand reorder_point) do
          assert {%Decimal{}, ""} = Decimal.parse(item[key])
        end

        assert {%Decimal{}, ""} = Decimal.parse(example["purchase_cost"])
      end
    end

    test "operation examples match their published JSON schemas", %{conn: conn} do
      spec = conn |> get("/openapi.json") |> json_response(200)
      root = ExJsonSchema.Schema.resolve(spec)

      for {path, methods} <- root.schema["paths"],
          {method, operation} <- methods,
          message <- [operation["requestBody"] | Map.values(operation["responses"])],
          %{"example" => example, "schema" => schema} <- [message["content"]["application/json"]] do
        result = ExJsonSchema.Validator.validate_fragment(root, schema, example)
        assert result == :ok, "#{method} #{path} example: #{inspect(result)}"
      end
    end

    test "write schemas reject missing identifiers, amounts and dates", %{conn: conn} do
      root = conn |> get("/openapi.json") |> json_response(200) |> ExJsonSchema.Schema.resolve()
      schemas = root.schema["components"]["schemas"]
      journal = schemas["JournalEntryInput"]
      line = %{"account_id" => @example_uuid}

      refute ExJsonSchema.Validator.valid_fragment?(root, journal, %{
               "entry_date" => "2026-07-02",
               "lines" => [line, line]
             })

      invoice = schemas["InvoiceInput"]
      invalid = Map.delete(invoice["example"], "invoice_id")
      refute ExJsonSchema.Validator.valid_fragment?(root, invoice, invalid)

      for {resource, date} <- [
            {"VendorCredit", "credit_date"},
            {"RefundReceipt", "refund_date"},
            {"Quote", "issued_at"},
            {"PurchaseOrder", "issued_at"}
          ] do
        assert date in schemas[resource <> "Input"]["required"]
        refute date in schemas[resource <> "Record"]["required"]
      end
    end

    test "report queries and exports specify period, comparison and dimension filters", %{
      conn: conn
    } do
      %{"paths" => paths} = conn |> get("/openapi.json") |> json_response(200)

      for {"/v1/reports/" <> report, methods} <- paths, {_method, operation} <- methods do
        params = Map.new(operation["parameters"], &{&1["name"], &1})

        dates =
          if String.starts_with?(report, ["trial_balance", "balance_sheet"]),
            do: ["as_of_date"],
            else: ["start_date", "end_date"]

        for date <- dates do
          assert %{"in" => "query", "required" => true, "schema" => %{"format" => "date"}} =
                   params[date]

          assert %{"required" => false, "schema" => %{"format" => "date"}} =
                   params["comparative_" <> date]
        end

        assert params["method"]["schema"]["enum"] == ["accrual"]
        assert %{"style" => "deepObject", "explode" => true} = params["dimensions"]
      end
    end

    test "documented required scopes satisfy route-level controller plugs", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      checked_operations =
        BackfillWeb.Router.__routes__()
        |> Enum.filter(&String.starts_with?(&1.path, "/v1"))
        |> Enum.flat_map(fn route ->
          method = normalize_router_verb(route.verb)
          path = normalize_router_path(route.path)
          documented_scopes = get_in(paths, [path, method, "x-backfill-required-scopes"])

          cond do
            {method, path} in @undocumented_router_operations ->
              []

            is_nil(documented_scopes) ->
              []

            true ->
              [{route, method, path, documented_scopes}]
          end
        end)

      failures =
        Enum.flat_map(checked_operations, fn {route, method, path, documented_scopes} ->
          case route_scope_failure(route, method, path, documented_scopes) do
            nil -> []
            message -> [message]
          end
        end)

      assert failures == []

      assert Enum.any?(checked_operations, fn {_route, method, path, _scopes} ->
               {method, path} == {"patch", "/v1/journal_entries/{id}/memo"}
             end)
    end

    test "bank transaction batch schema uses account_id fields instead of account_code", %{
      conn: conn
    } do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      properties =
        get_in(paths, [
          "/v1/bank/transactions/batch",
          "post",
          "requestBody",
          "content",
          "application/json",
          "schema",
          "properties",
          "transactions",
          "items",
          "properties"
        ])

      assert Map.has_key?(properties, "expense_account_id")
      assert Map.has_key?(properties, "revenue_account_id")
      assert Map.has_key?(properties, "transfer_account_id")
      refute Map.has_key?(properties, "account_code")
      assert get_in(properties, ["expense_account_id", "format"]) == "uuid"
    end

    test "accounts path documents its balance-oriented custom response shape", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      account_list = get_in(paths, ["/v1/accounts", "get"])
      account_show = get_in(paths, ["/v1/accounts/{id}", "get"])

      assert Enum.map(account_list["parameters"], & &1["name"]) == [
               "limit",
               "page",
               "sort",
               "as_of_date",
               "type",
               "active"
             ]

      list_schema =
        get_in(account_list, [
          "responses",
          "200",
          "content",
          "application/json",
          "schema"
        ])

      assert get_in(list_schema, ["properties", "as_of_date", "format"]) == "date"

      item_data_properties =
        get_in(list_schema, ["properties", "data", "items", "properties", "data", "properties"])

      assert Map.has_key?(item_data_properties, "balance")
      assert Map.has_key?(item_data_properties, "normal_balance")
      refute Map.has_key?(item_data_properties, "created_at")

      show_data_properties =
        get_in(account_show, [
          "responses",
          "200",
          "content",
          "application/json",
          "schema",
          "properties",
          "data",
          "properties"
        ])

      assert Map.has_key?(show_data_properties, "description")
      assert Map.has_key?(show_data_properties, "balance")
      assert get_in(show_data_properties, ["balance", "type"]) == ["string", "null"]
    end

    test "manual OpenAPI paths share secured responses and parameters", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      trial_balance = get_in(paths, ["/v1/reports/trial_balance", "get"])
      pending = get_in(paths, ["/v1/bank/transactions/pending", "get"])
      batch = get_in(paths, ["/v1/bank/transactions/batch", "post"])
      account_bulk = get_in(paths, ["/v1/accounts/bulk", "post"])

      assert trial_balance["security"] == [%{"BearerAuth" => []}]
      assert get_in(trial_balance, ["responses", "401", "description"]) == "Unauthorized"
      assert get_in(trial_balance, ["parameters", Access.at(0), "schema", "format"]) == "date"

      assert Enum.map(pending["parameters"], & &1["name"]) == [
               "limit",
               "page",
               "sort",
               "bank_account_id"
             ]

      assert get_in(batch, ["requestBody", "required"]) == true
      assert get_in(batch, ["responses", "200", "description"]) == "Batch result"

      assert account_bulk["security"] == [%{"BearerAuth" => []}]
      assert get_in(account_bulk, ["requestBody", "required"]) == true
    end

    test "includes request and response examples", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths, "components" => %{"schemas" => schemas}} = json_response(conn, 200)

      assert %{"data" => %{"tax_ids" => nil}} =
               get_in(paths, ~w(/v1/vendors post responses 201 content application/json example))

      invoice_create_example =
        get_in(paths, [
          "/v1/invoices",
          "post",
          "requestBody",
          "content",
          "application/json",
          "example"
        ])

      assert invoice_create_example["customer_id"] ==
               @example_uuid

      invoice_list_example =
        get_in(paths, [
          "/v1/invoices",
          "get",
          "responses",
          "200",
          "content",
          "application/json",
          "example"
        ])

      assert get_in(invoice_list_example, ["pagination", "has_more"]) == true

      assert get_in(invoice_list_example, ["data", Access.at(0), "object"]) == "invoice"

      assert get_in(invoice_list_example, ["data", Access.at(0), "data", "customer", "id"]) ==
               @example_uuid

      assert get_in(invoice_list_example, ["data", Access.at(0), "data", "subtotal"]) == "123.45"

      invoice_show_example =
        get_in(paths, [
          "/v1/invoices/{id}",
          "get",
          "responses",
          "200",
          "content",
          "application/json",
          "example"
        ])

      assert invoice_show_example["object"] == "invoice"
      assert get_in(invoice_show_example, ["data", "customer", "id"]) == @example_uuid

      assert get_in(schemas, ["InvoiceInput", "properties", "customer_id", "example"]) ==
               @example_uuid

      assert get_in(schemas, ["CustomerInput", "properties", "price_level_id", "example"]) ==
               @example_uuid

      assert get_in(schemas, ["Pagination", "properties", "total_count", "example"]) == 1
    end

    test "manual OpenAPI paths document response schemas and created exports", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths, "tags" => tags} = json_response(conn, 200)

      trial_balance_schema =
        get_in(paths, [
          "/v1/reports/trial_balance",
          "get",
          "responses",
          "200",
          "content",
          "application/json",
          "schema"
        ])

      assert get_in(trial_balance_schema, [
               "properties",
               "rows",
               "items",
               "properties",
               "account_id",
               "format"
             ]) ==
               "uuid"

      export_response = get_in(paths, ["/v1/reports/trial_balance/export", "post", "responses"])
      assert Map.has_key?(export_response, "201")
      refute Map.has_key?(export_response, "200")

      assert get_in(export_response, [
               "201",
               "content",
               "application/json",
               "schema",
               "properties",
               "download_url",
               "type"
             ]) ==
               "string"

      dataset_data_content =
        get_in(paths, ["/v1/datasets/{id}/data", "get", "responses", "200", "content"])

      assert Map.has_key?(dataset_data_content, "application/json")
      assert dataset_data_content["text/csv"]["schema"]["type"] == "string"

      params =
        Map.new(paths["/v1/datasets/{id}/data"]["get"]["parameters"], &{&1["name"], &1["schema"]})

      assert %{"enum" => ["json", "csv"], "default" => "json"} = params["format"]
      assert %{"minimum" => 1, "maximum" => 1000, "default" => 100} = params["limit"]
      assert %{"minimum" => 0, "default" => 0} = params["offset"]

      dataset_export_response = get_in(paths, ["/v1/datasets/{id}/export", "post", "responses"])
      assert Map.has_key?(dataset_export_response, "201")

      tag_names = Enum.map(tags, & &1["name"])
      assert "Reports" in tag_names
      assert "Datasets" in tag_names
      assert "Attachments" in tag_names
      refute "Extensions" in tag_names
    end

    test "omits retired extension field include parameters", %{
      conn: conn
    } do
      conn = get(conn, "/openapi.json")
      %{"paths" => paths} = json_response(conn, 200)

      invoice_list_params = get_in(paths, ["/v1/invoices", "get", "parameters"])
      invoice_show_params = get_in(paths, ["/v1/invoices/{id}", "get", "parameters"])
      payment_list_params = get_in(paths, ["/v1/payments", "get", "parameters"])

      refute Enum.any?(invoice_list_params, &(&1["name"] == "include"))
      refute Enum.any?(invoice_show_params, &(&1["name"] == "include"))
      refute Enum.any?(payment_list_params, &(&1["name"] == "include"))
    end

    test "generates Input, UpdateInput, and Record schemas per contract", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"components" => %{"schemas" => schemas}} = json_response(conn, 200)

      # Customer schemas
      assert Map.has_key?(schemas, "CustomerInput")
      assert Map.has_key?(schemas, "CustomerUpdateInput")
      assert Map.has_key?(schemas, "CustomerRecord")
      assert Map.has_key?(schemas, "CreditMemoInput")
      assert Map.has_key?(schemas, "CreditMemoRecord")
      assert Map.has_key?(schemas, "QuoteInput")
      assert Map.has_key?(schemas, "QuoteRecord")
      assert Map.has_key?(schemas, "PurchaseOrderInput")
      assert Map.has_key?(schemas, "PurchaseOrderRecord")
      assert Map.has_key?(schemas, "VendorCreditInput")
      assert Map.has_key?(schemas, "VendorCreditRecord")
      assert Map.has_key?(schemas, "RefundReceiptInput")
      assert Map.has_key?(schemas, "RefundReceiptRecord")
      assert Map.has_key?(schemas, "SalesOrderInput")
      assert Map.has_key?(schemas, "SalesOrderRecord")

      # UpdateInput has no required fields
      assert schemas["CustomerUpdateInput"]["required"] == []

      # Input has required fields from contract
      assert is_list(schemas["CustomerInput"]["required"])
      assert "name" in schemas["CustomerInput"]["required"]

      refute "memo_id" in List.wrap(schemas["CreditMemoInput"]["required"])
      assert Map.has_key?(schemas["CreditMemoRecord"]["properties"], "source_id")
      refute Map.has_key?(schemas["InvoiceRecord"]["properties"], "totals")
      refute Map.has_key?(schemas["SalesReceiptRecord"]["properties"], "totals")
      assert Map.has_key?(schemas["InvoiceRecord"]["properties"], "subtotal")
      assert Map.has_key?(schemas["SalesReceiptRecord"]["properties"], "subtotal")
    end

    test "customer and vendor updates omit tax fields accepted only on create", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"components" => %{"schemas" => schemas}} = json_response(conn, 200)

      for {entity, create_only} <- [
            {"Customer",
             ~w(tax_exempt_status tax_exempt_reason tax_exemption_certificate tax_ids)},
            {"Vendor", ~w(tax_ids)}
          ] do
        create = schemas["#{entity}Input"]["properties"]
        update = schemas["#{entity}UpdateInput"]
        record = schemas["#{entity}Record"]["properties"]

        for field <- create_only do
          assert Map.has_key?(create, field)
          assert Map.has_key?(record, field)
        end

        assert update["properties"] == Map.drop(create, create_only)
        assert update["required"] == []
      end

      assert schemas["CustomerUpdateInput"]["properties"]["tax_exempt"]["type"] == "boolean"
      assert schemas["CustomerInput"]["properties"]["tax_ids"]["type"] == "array"

      assert schemas["CustomerInput"]["properties"]["tax_exemption_certificate"]["type"] ==
               "object"

      for field <- ~w(tax_ids tax_exemption_certificate) do
        assert schemas["CustomerRecord"]["properties"][field]["type"] == "null"
        assert field in schemas["CustomerRecord"]["required"]
      end

      assert schemas["VendorInput"]["properties"]["tax_ids"]["type"] == "array"
      assert schemas["VendorRecord"]["properties"]["tax_ids"]["type"] == "null"
      assert "tax_ids" in schemas["VendorRecord"]["required"]
    end

    test "CreditMemo write schemas expose only root correction authority", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"components" => %{"schemas" => schemas}} = json_response(conn, 200)

      create = schemas["CreditMemoInput"]
      update = schemas["CreditMemoUpdateInput"]

      assert get_in(create, ["properties", "status", "enum"]) == ["open"]

      refute "void" in get_in(create, ["properties", "approval_status", "enum"])
      refute Map.has_key?(create["properties"], "invoice_id")

      assert "string" in create["properties"]["memo"]["type"]
      assert update["properties"]["memo"]["type"] == ["string", "null"]
      refute Map.has_key?(update["properties"], "status")
      refute Map.has_key?(update["properties"], "approval_status")
      refute Map.has_key?(update["properties"], "invoice_id")
      assert update["required"] == []
    end

    test "input schemas omit generated fields while keeping relationship ids", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"components" => %{"schemas" => schemas}} = json_response(conn, 200)

      customer_properties = schemas["CustomerInput"]["properties"]
      invoice_properties = schemas["InvoiceInput"]["properties"]
      invoice_update_properties = schemas["InvoiceUpdateInput"]["properties"]
      expense_properties = schemas["ExpenseInput"]["properties"]
      item_properties = schemas["ItemInput"]["properties"]

      refute Map.has_key?(customer_properties, "customer_id")
      refute Map.has_key?(customer_properties, "balance")
      refute "customer_id" in List.wrap(schemas["CustomerInput"]["required"])

      assert Map.has_key?(invoice_properties, "invoice_id")
      refute Map.has_key?(invoice_update_properties, "invoice_id")
      assert Map.has_key?(invoice_properties, "customer_id")

      refute Map.has_key?(expense_properties, "expense_id")
      assert Map.has_key?(expense_properties, "expense_account_id")

      refute Map.has_key?(item_properties, "product_id")
      refute Map.has_key?(item_properties, "connection_id")
      assert Map.has_key?(item_properties, "revenue_account_id")

      journal_line_schema =
        get_in(schemas, [
          "JournalEntryInput",
          "properties",
          "lines",
          "items"
        ])

      journal_line_properties = journal_line_schema["properties"]
      assert Map.has_key?(journal_line_properties, "account_id")
      assert Map.has_key?(journal_line_properties, "account_code")
      assert "account_id" in List.wrap(journal_line_schema["required"])
      refute "account_code" in List.wrap(journal_line_schema["required"])
    end

    test "projection-backed record schemas document snake_case response keys", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"components" => %{"schemas" => schemas}} = json_response(conn, 200)

      record_names = ~w(
        BankTransferRecord
        BillPaymentRecord
        CreditMemoRecord
        DepositRecord
        ExpenseRecord
        InvoiceRecord
        ItemRecord
        PaymentRecord
        PurchaseOrderRecord
        QuoteRecord
        RefundReceiptRecord
        SalesOrderRecord
        SalesReceiptRecord
        VendorBillRecord
        VendorCreditRecord
      )

      violations =
        record_names
        |> Enum.flat_map(fn name ->
          schemas
          |> Map.fetch!(name)
          |> uppercase_property_paths([name])
        end)

      assert violations == []
      assert Map.has_key?(schemas["InvoiceRecord"]["properties"], "source_id")
      refute Map.has_key?(schemas["InvoiceRecord"]["properties"], "sourceId")

      invoice_line_properties =
        get_in(schemas, [
          "InvoiceRecord",
          "properties",
          "lines",
          "items",
          "properties"
        ])

      assert Map.has_key?(invoice_line_properties, "line_number")
      refute Map.has_key?(invoice_line_properties, "lineNumber")
      assert "line_item" in invoice_line_properties["line_type"]["enum"]
      assert "product" in invoice_line_properties["line_type"]["enum"]
    end

    test "includes shared envelope schemas", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"components" => %{"schemas" => schemas}} = json_response(conn, 200)

      assert Map.has_key?(schemas, "RecordEnvelope")
      assert Map.has_key?(schemas, "ListEnvelope")
      assert Map.has_key?(schemas, "DeletedEnvelope")
      assert get_in(schemas, ["DeletedEnvelope", "properties", "tombstoned", "enum"]) == [true]
      assert Map.has_key?(schemas, "ErrorResponse")
      assert Map.has_key?(schemas, "Pagination")
    end

    test "spec has BearerAuth security scheme", %{conn: conn} do
      conn = get(conn, "/openapi.json")
      %{"components" => %{"securitySchemes" => schemes}} = json_response(conn, 200)

      assert %{"type" => "http", "scheme" => "bearer"} = schemes["BearerAuth"]
    end

    test "returns application/json content type", %{conn: conn} do
      conn = get(conn, "/openapi.json")

      assert {"content-type", content_type} =
               Enum.find(conn.resp_headers, fn {k, _} -> k == "content-type" end)

      assert content_type =~ "application/json"
    end
  end

  describe "GET /docs/api" do
    test "returns API reference HTML page", %{conn: conn} do
      conn = get(conn, "/docs/api")

      assert conn.status == 200
      assert get_resp_header(conn, "content-security-policy") != []
      assert conn.resp_body =~ "Backfill API Reference"
      assert conn.resp_body =~ "Customers"
      assert conn.resp_body =~ "/v1/customers"
    end
  end

  defp uppercase_property_paths(%{"properties" => properties} = schema, path) do
    property_violations =
      properties
      |> Enum.flat_map(fn {key, value} ->
        key_path = path ++ [key]

        key_violations =
          if key =~ ~r/[A-Z]/ do
            [Enum.join(key_path, ".")]
          else
            []
          end

        key_violations ++ uppercase_property_paths(value, key_path)
      end)

    property_violations ++ uppercase_property_paths(Map.get(schema, "items"), path)
  end

  defp uppercase_property_paths(%{"items" => items}, path) do
    uppercase_property_paths(items, path)
  end

  defp uppercase_property_paths(%{} = schema, path) do
    schema
    |> Map.values()
    |> Enum.flat_map(&uppercase_property_paths(&1, path))
  end

  defp uppercase_property_paths(values, path) when is_list(values) do
    Enum.flat_map(values, &uppercase_property_paths(&1, path))
  end

  defp uppercase_property_paths(_value, _path), do: []

  defp normalize_router_verb(verb) do
    verb
    |> to_string()
    |> String.downcase()
  end

  defp normalize_router_path(path) do
    path = Regex.replace(~r/:([A-Za-z_][A-Za-z0-9_]*)/, path, "{\\1}")

    Regex.replace(~r/\*([A-Za-z_][A-Za-z0-9_]*)/, path, "{\\1}")
  end

  defp route_scope_failure(route, method, path, documented_scopes) do
    conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.assign(
        :actor,
        Backfill.Actor.for_api_client(%{id: @example_uuid},
          scopes: documented_scopes
        )
      )

    case route.plug.call(conn, route.plug_opts) do
      %Plug.Conn{halted: true, status: 403, resp_body: body} ->
        message =
          case Jason.decode(body) do
            {:ok, %{"message" => message}} -> message
            _ -> body
          end

        "#{method |> String.upcase()} #{path} documents #{inspect(documented_scopes)}, " <>
          "but #{inspect(route.plug)}.#{route.plug_opts} rejected them: #{message}"

      _conn ->
        nil
    end
  rescue
    _error -> nil
  catch
    _kind, _reason -> nil
  end
end

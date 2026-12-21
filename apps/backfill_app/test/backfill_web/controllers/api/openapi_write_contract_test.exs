# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Api.OpenAPIWriteContractTest do
  use ExUnit.Case, async: true

  alias Backfill.Contracts.Surface.Payment
  alias Backfill.OpenAPI
  alias Backfill.Resources.Finance
  alias BackfillWeb.Api
  alias ExJsonSchema.Validator

  test "vendor bills and sales receipts are created as drafts" do
    for name <- ~w(VendorBillInput SalesReceiptInput) do
      create = schema(name)
      assert create["description"] =~ "draft"
      assert Map.take(create["properties"], ~w(status approval_status)) == %{}
      assert Enum.all?(create["required"], &Map.has_key?(create["properties"], &1))
    end
  end

  test "vendor bill corrections retain dates and totals and reject lifecycle fields" do
    params =
      update_example(
        "vendor_bills",
        "VendorBill",
        ~w(dimensions form_1099_type is_1099_eligible lines purchase_order_id),
        ~w(bill_date document_date effective_date due_date total_amount vendor_id)
      )

    assert :ok = Api.VendorBills.Params.validate_update_params(params)
    assert_retained(params, Api.VendorBills.Params.normalize_update_params(params))

    for key <- ~w(status approval_status) do
      assert {:error, {:invalid_payload, _}} =
               Api.VendorBills.Params.validate_update_params(%{key => "draft"})
    end
  end

  test "credit memo corrections retain lines and memo without lifecycle authority" do
    params =
      update_example(
        "credit_memos",
        "CreditMemo",
        ~w(status approval_status),
        ~w(lines dimensions memo reason_code total_amount)
      )

    assert schema("CreditMemoInput")["properties"]["status"]["enum"] == ["open"]
    record = %{approval_status: :draft, application_status: :open}
    assert {:ok, ^params} = Api.CreditMemos.Params.normalize_rest_update_params(record, params)

    for restricted <- [%{"approval_status" => "approved"}, %{"status" => "applied"}] do
      assert {:error, {:invalid_payload, _}} =
               Api.CreditMemos.Params.normalize_rest_update_params(record, restricted)
    end
  end

  test "refund receipt changes retain refund details without changing status" do
    params =
      update_example(
        "refund_receipts",
        "RefundReceipt",
        ~w(status),
        ~w(refund_date refund_method reason dimensions lines)
      )

    assert_retained(params, Api.RefundReceipts.Params.normalize_update_attrs(params))
  end

  test "item creates and updates accept root inventory, locations and posting accounts" do
    params =
      update_example(
        "items",
        "Item",
        [],
        ~w(quantity_on_hand reorder_point locations revenue_account_id expense_account_id
           asset_account_id cogs_account_id)
      )

    assert {:ok, attrs} = Api.Items.Params.normalize_update_params(params)
    assert_retained(params, attrs)
  end

  test "sales receipt corrections route the deposit account, memo and lines to the workflow" do
    params =
      update_example(
        "sales_receipts",
        "SalesReceipt",
        ~w(deposit_to_account_code dimensions document_date document_number effective_date
           location_id payment_method register_id),
        ~w(deposit_to_account_id revenue_account_id receipt_date memo line_items)
      )

    payload =
      Api.SalesReceipts.Params.normalize_update_payload(%Finance.SalesReceipt{}, %{}, params)

    assert_retained(params, payload, %{"line_items" => "lines"})
  end

  test "expense corrections retain amounts, accounts, payment method and 1099 fields" do
    params =
      update_example(
        "expenses",
        "Expense",
        ~w(dimensions lines payment_method_details payment_method_type status),
        ~w(amount tax_amount payment_method payment_account_id expense_account_id
           form_1099_type is_1099_eligible)
      )

    assert_retained(params, Api.Expenses.Params.normalize_update_params(params))
  end

  test "deposits accept line dimensions but no root dimensions or edits alongside a void" do
    refute Map.has_key?(schema("DepositInput")["properties"], "dimensions")

    params =
      update_example(
        "deposits",
        "Deposit",
        ~w(cashback_account_id cashback_memo deposit_to_account_code),
        ~w(deposit_to_account_id cashback_amount deposit_date lines memo status)
      )

    assert [%{"dimensions" => _}] = params["lines"]
    payload = Api.Deposits.Params.normalize_update_payload(%Finance.Deposit{}, %{}, params)
    assert_retained(params, payload)

    update = schema("DepositUpdateInput")
    assert length(update["oneOf"]) == 2
    assert Validator.valid?(update, %{"memo" => "Bank deposit"})
    assert Validator.valid?(update, %{"status" => "deposited", "memo" => "Bank deposit"})
    assert Validator.valid?(update, %{"status" => "void"})
    refute Validator.valid?(update, %{"status" => "void", "memo" => "Ignored"})
    refute Validator.valid?(update, %{"status" => "void", "lines" => []})
  end

  test "quote edits retain customer details, amount and expiration without changing status" do
    params =
      update_example(
        "quotes",
        "Quote",
        ~w(status),
        ~w(customer_id customer_name total_amount expires_at)
      )

    assert_retained(params, Api.Quotes.Params.normalize_update_attrs(params))
  end

  test "customer and vendor category changes remain available when tax inputs are create-only" do
    update_example(
      "customers",
      "Customer",
      ~w(tax_exempt_status tax_exempt_reason tax_exemption_certificate tax_ids),
      ~w(category_ids tax_exempt)
    )

    update_example("vendors", "Vendor", ~w(tax_ids), ~w(category_ids))
  end

  test "single and bulk account creation allow a caller-supplied account ID" do
    create = schema("AccountInput")
    assert create["properties"]["account_id"]["type"] == "string"
    refute "account_id" in create["required"]
    refute Map.has_key?(create["properties"], "parent_name")

    ref = %{"$ref" => "#/components/schemas/AccountInput"}
    assert request("/v1/accounts", "post")["schema"] == ref
    bulk = request("/v1/accounts/bulk", "post")["schema"]
    assert bulk["properties"]["accounts"]["items"] == ref

    update = schema("AccountUpdateInput")["properties"]
    assert Map.take(update, ~w(account_id parent_name)) == %{}
    assert Map.has_key?(update, "parent_account_id")
  end

  test "bill payment creation accepts an optional payment account" do
    create = schema("BillPaymentInput")
    assert create["properties"]["payment_account_id"]["format"] == "uuid"
    refute "payment_account_id" in create["required"]
    update = schema("BillPaymentUpdateInput")
    refute Map.has_key?(update["properties"], "payment_account_id")
    assert Validator.valid?(update, %{})
    refute Validator.valid?(update, %{"allocations" => []})

    params = %{"payment_account_id" => Ash.UUID.generate()}
    assert_retained(params, Api.BillPayments.Params.normalize_create_payload(params, "api"))
  end

  test "payment creation requires the occurrence timestamp even for pending payments" do
    create = schema("PaymentInput")
    assert "occurred_at" in create["required"]
    assert create["properties"]["occurred_at"]["format"] == "date-time"
    assert schema("PaymentUpdateInput")["required"] == []

    params = %{"amount" => "12.00", "currency" => "USD", "status" => "pending"}
    refute Validator.valid?(create, params)
    assert {:error, %{"occurred_at" => _}} = Payment.validate(Map.put(params, "payment_id", "p1"))

    complete = Map.put(params, "occurred_at", "2026-07-23T12:00:00Z")
    assert Validator.valid?(create, complete)
    assert {:ok, _} = Payment.validate(Map.put(complete, "payment_id", "p1"))
  end

  test "bill payment deletion returns a required tombstone mode" do
    deleted = response("/v1/bill_payments/{id}", "delete", "200")
    assert Enum.sort(deleted["required"]) == ~w(deleted deletion_mode id object)
    assert deleted["properties"]["object"]["enum"] == ["bill_payment"]
    assert deleted["properties"]["deleted"]["enum"] == [true]
    assert deleted["properties"]["deletion_mode"]["enum"] == ["tombstoned"]
  end

  test "recurring templates require their data keys even when scheduling values are null" do
    fields =
      ~w(id name entity_type mode schedule schedule_label payload next_run_at last_run_at
                start_date end_type end_date max_occurrences occurrence_count active created_at updated_at)

    for data <- [created_data("/v1/recurring_templates"), listed_data("/v1/recurring_templates")] do
      assert Enum.sort(data["required"]) == Enum.sort(fields)

      for key <- ~w(next_run_at last_run_at end_date max_occurrences) do
        assert "null" in data["properties"][key]["type"]
      end
    end
  end

  test "webhook data requires delivery timestamps and returns the secret only on creation" do
    fields = ~w(url description event_types secret_prefix status last_success_at last_failure_at
                created_at updated_at)

    created = created_data("/v1/webhook_endpoints")
    listed = listed_data("/v1/webhook_endpoints")
    assert Enum.sort(created["required"]) == Enum.sort(["secret" | fields])
    assert Enum.sort(listed["required"]) == Enum.sort(fields)
    refute Map.has_key?(listed["properties"], "secret")

    for data <- [created, listed], key <- ~w(description last_success_at last_failure_at) do
      assert "null" in data["properties"][key]["type"]
    end
  end

  # Use the published request example to exercise every advertised update field.
  defp update_example(resource, name, create_only, shared) do
    create = schema(name <> "Input")
    update = schema(name <> "UpdateInput")

    edits =
      if update["oneOf"], do: Enum.find(update["oneOf"], &(&1["required"] == [])), else: update

    assert edits["required"] == []

    create_keys = Map.keys(create["properties"])
    update_keys = Map.keys(edits["properties"])
    assert Enum.sort(create_keys -- update_keys) == Enum.sort(create_only)
    assert update_keys -- create_keys == []
    assert shared -- update_keys == []

    body = request("/v1/#{resource}/{id}", "put")
    assert body["schema"]["$ref"] == "#/components/schemas/#{name}UpdateInput"
    assert Enum.sort(Map.keys(body["example"])) == Enum.sort(update_keys)
    assert :ok = Validator.validate(update, body["example"])
    body["example"]
  end

  defp assert_retained(params, attrs, aliases \\ %{}) do
    normalized = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    for {key, value} <- params do
      assert Map.fetch!(normalized, Map.get(aliases, key, key)) == value
    end
  end

  defp schema(name), do: OpenAPI.spec()["components"]["schemas"][name]

  defp request(path, method) do
    OpenAPI.spec()["paths"][path][method]["requestBody"]["content"]["application/json"]
  end

  defp response(path, method, status) do
    OpenAPI.spec()["paths"][path][method]["responses"][status]["content"]["application/json"][
      "schema"
    ]
  end

  defp created_data(path), do: response(path, "post", "201")["properties"]["data"]

  defp listed_data(path) do
    response(path, "get", "200")["properties"]["data"]["items"]["properties"]["data"]
  end
end

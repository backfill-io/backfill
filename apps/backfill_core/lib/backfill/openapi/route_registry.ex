# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.OpenAPI.RouteRegistry do
  @moduledoc """
  Declarative mapping of data contracts to API route prefixes and supported operations.

  Each entry defines which contract backs a route group, what CRUD operations are available,
  any custom actions, and route-specific query parameters. The OpenAPI spec generator
  iterates this registry to produce paths and schemas.
  """

  alias Backfill.Attachments.ContentTypes
  alias Backfill.Contracts.Canonical.BankTransfer, as: CanonicalBankTransferContract
  alias Backfill.Contracts.Canonical.BillPayment, as: CanonicalBillPaymentContract
  alias Backfill.Contracts.Canonical.CreditMemo, as: CanonicalCreditMemoContract
  alias Backfill.Contracts.Canonical.Deposit, as: CanonicalDepositContract
  alias Backfill.Contracts.Canonical.Expense, as: CanonicalExpenseContract
  alias Backfill.Contracts.Canonical.Invoice, as: CanonicalInvoiceContract
  alias Backfill.Contracts.Canonical.JournalEntry, as: CanonicalJournalEntryContract
  alias Backfill.Contracts.Canonical.Payment, as: CanonicalPaymentContract
  alias Backfill.Contracts.Canonical.SalesReceipt, as: CanonicalSalesReceiptContract
  alias Backfill.Contracts.Canonical.VendorBill, as: CanonicalVendorBillContract
  alias Backfill.Contracts.Projection
  alias Backfill.Contracts.Surface, as: SurfaceContracts
  alias Backfill.Contracts.Surface.BankTransferProjections
  alias Backfill.Contracts.Surface.BillPaymentProjections
  alias Backfill.Contracts.Surface.CreditMemoProjections
  alias Backfill.Contracts.Surface.DepositProjections
  alias Backfill.Contracts.Surface.ExpenseProjections
  alias Backfill.Contracts.Surface.InvoiceProjections
  alias Backfill.Contracts.Surface.Item, as: ItemContract
  alias Backfill.Contracts.Surface.ItemProjections
  alias Backfill.Contracts.Surface.PaymentProjections
  alias Backfill.Contracts.Surface.PurchaseOrder, as: PurchaseOrderContract
  alias Backfill.Contracts.Surface.PurchaseOrderProjections
  alias Backfill.Contracts.Surface.Quote, as: QuoteContract
  alias Backfill.Contracts.Surface.QuoteProjections
  alias Backfill.Contracts.Surface.RefundReceipt, as: RefundReceiptContract
  alias Backfill.Contracts.Surface.RefundReceiptProjections
  alias Backfill.Contracts.Surface.SalesOrder, as: SalesOrderContract
  alias Backfill.Contracts.Surface.SalesOrderProjections
  alias Backfill.Contracts.Surface.SalesReceiptProjections
  alias Backfill.Contracts.Surface.VendorBillProjections
  alias Backfill.Contracts.Surface.VendorCredit, as: VendorCreditContract
  alias Backfill.Contracts.Surface.VendorCreditProjections
  alias Backfill.OpenAPI.JournalEntry
  alias Backfill.OpenAPI.Proposal
  alias Backfill.OpenAPI.Records
  alias Backfill.OpenAPI.Summary

  @type operation :: :index | :show | :create | :update | :delete

  @type custom_action :: %{
          action: String.t(),
          method: :post | :get,
          description: String.t(),
          required_scopes: [String.t()] | nil,
          scope_mode: String.t() | nil,
          request_body: map() | nil,
          response_schema: map() | nil,
          deprecated: boolean()
        }

  @type query_param :: %{
          name: String.t(),
          schema: map(),
          description: String.t()
        }

  @type entry :: %{
          contract: module() | nil,
          path_prefix: String.t(),
          tag: String.t(),
          operations: [operation()],
          custom_actions: [custom_action()],
          query_params: [query_param()],
          id_param: String.t(),
          input_schema: map() | nil,
          update_input_schema: map() | nil,
          record_schema: map() | nil,
          index_response_schema: map() | nil,
          show_response_schema: map() | nil,
          schema_name: String.t() | nil,
          object_name: String.t() | nil,
          idempotency: :command | :required | nil,
          page_size_limit: pos_integer(),
          write_scope_mode: String.t() | nil,
          delete_description: String.t() | nil,
          read_scopes: [String.t()],
          create_scopes: [String.t()] | nil,
          write_scopes: [String.t()]
        }

  @full_crud_ops [:index, :show, :create, :update, :delete]
  @read_create_ops [:index, :show, :create]
  @read_only_ops [:index, :show]
  @entry_defaults %{
    custom_actions: [],
    query_params: [],
    id_param: "id",
    input_schema: nil,
    update_input_schema: nil,
    record_schema: nil,
    index_response_schema: nil,
    show_response_schema: nil,
    schema_name: nil,
    object_name: nil,
    idempotency: nil,
    page_size_limit: 200,
    write_scope_mode: nil,
    delete_description: nil,
    read_scopes: ["finance:read"],
    create_scopes: nil,
    write_scopes: ["finance:write"]
  }

  @doc "Returns all route registry entries for contract-backed API resources."
  @spec entries() :: [entry()]
  def entries do
    [
      # ── Full CRUD ──────────────────────────────────────────────────
      full_crud_entry(
        SurfaceContracts.Customer,
        "/v1/customers",
        "Customers",
        update_input_schema:
          update_input_schema(
            SurfaceContracts.Customer,
            ~w(tax_exempt_status tax_exempt_reason tax_exemption_certificate tax_ids)
          ),
        record_schema:
          Records.serialized(SurfaceContracts.Customer, ~w(customer_id name tax_exempt_status)),
        query_params: [query_param("name", "string", "Filter by name (contains)")]
      ),
      full_crud_entry(
        SurfaceContracts.Vendor,
        "/v1/vendors",
        "Vendors",
        update_input_schema: update_input_schema(SurfaceContracts.Vendor, ~w(tax_ids)),
        record_schema: Records.serialized(SurfaceContracts.Vendor, ~w(vendor_id name)),
        query_params: [query_param("name", "string", "Filter by name (contains)")]
      ),
      full_crud_entry(
        ItemContract,
        "/v1/items",
        "Items",
        projection_entry_opts(ItemContract, ItemProjections,
          create_scopes: ["finance:write"],
          write_scopes: ["finance:read", "finance:write"],
          write_scope_mode: "all",
          query_params: [
            query_param("name", "string", "Filter by name (contains)"),
            query_param("type", "string", "Filter by item type")
          ]
        )
      ),
      full_crud_entry(
        CanonicalExpenseContract,
        "/v1/expenses",
        "Expenses",
        projection_entry_opts(CanonicalExpenseContract, ExpenseProjections,
          update_fields: ~w(amount category currency description document_date effective_date
            expense_account_code expense_account_id expense_date metadata payment_account_id
            payment_method tax_amount vendor_id vendor_name),
          custom_actions: document_lifecycle_actions(),
          idempotency: :command,
          query_params: [
            query_param("status", "string", "Filter by approval status"),
            query_param("start_date", "string", "Filter by expense_date >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by expense_date <= (YYYY-MM-DD)")
          ]
        )
      ),
      full_crud_entry(
        CanonicalSalesReceiptContract,
        "/v1/sales_receipts",
        "Sales Receipts",
        projection_entry_opts(CanonicalSalesReceiptContract, SalesReceiptProjections,
          input_schema:
            draft_input_schema(CanonicalSalesReceiptContract, SalesReceiptProjections),
          update_fields: ~w(currency customer_id deposit_to_account_id line_items memo metadata
            receipt_date revenue_account_id sales_rep_id ship_method total_amount),
          idempotency: :command,
          custom_actions: document_lifecycle_actions(),
          query_params: [query_param("status", "string", "Filter by status")]
        )
      ),
      full_crud_entry(
        CanonicalVendorBillContract,
        "/v1/vendor_bills",
        "Vendor Bills",
        projection_entry_opts(CanonicalVendorBillContract, VendorBillProjections,
          input_schema: draft_input_schema(CanonicalVendorBillContract, VendorBillProjections),
          update_fields: ~w(bill_date currency document_date document_number due_date
            effective_date metadata total_amount vendor_id),
          idempotency: :command,
          custom_actions: document_lifecycle_actions(),
          query_params: [query_param("status", "string", "Filter by approval status")]
        )
      ),
      full_crud_entry(
        CanonicalCreditMemoContract,
        "/v1/credit_memos",
        "Credit Memos",
        projection_entry_opts(CanonicalCreditMemoContract, CreditMemoProjections,
          idempotency: :command,
          custom_actions: document_lifecycle_actions(),
          input_schema: credit_memo_create_input_schema(),
          update_fields: ~w(currency customer_id dimensions document_date document_number
            effective_date issued_at lines memo metadata reason_code total_amount),
          query_params: [
            query_param("status", "string", "Filter by application status"),
            query_param("approval_status", "string", "Filter by approval status")
          ]
        )
      ),
      full_crud_entry(
        CanonicalInvoiceContract,
        "/v1/invoices",
        "Invoices",
        projection_entry_opts(CanonicalInvoiceContract, InvoiceProjections,
          custom_actions:
            document_lifecycle_actions(invoice_approval_body()) ++
              [
                custom_action("mark_paid", "Mark a draft invoice paid"),
                custom_action(
                  "confirm",
                  "Deprecated alias for marking a draft invoice paid",
                  :post,
                  deprecated: true
                )
              ],
          idempotency: :command,
          delete_description:
            "Tombstones an invoice and may reverse posted journal entries. The invoice remains readable " <>
              "with status `void`. A new command returns `409 Conflict` for an already void, paid or " <>
              "partially paid invoice, a positive amount paid, or active payments or credits. " <>
              "These settlement checks also apply to approved invoices and the void action.",
          query_params: [
            query_param("status", "string", "Filter by approval or payment status"),
            query_param(
              "customer_id",
              "string",
              "Retained for compatibility. The list ignores this parameter."
            ),
            query_param("start_date", "string", "Filter by document_date >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by document_date <= (YYYY-MM-DD)")
          ],
          input_schema: invoice_input_schema(:create),
          update_input_schema: invoice_input_schema(:update),
          record_schema: invoice_record_schema(),
          schema_name: "Invoice",
          object_name: "invoice"
        )
      ),
      full_crud_entry(
        CanonicalJournalEntryContract,
        "/v1/journal_entries",
        "Journal Entries",
        custom_actions: [
          custom_action("confirm", "Post a draft manual journal entry", :post,
            request_body: JournalEntry.confirm_request_body()
          )
        ],
        query_params: [
          query_param("status", "string", "Filter by journal entry status"),
          query_param("start_date", "string", "Filter by entry_date >= (YYYY-MM-DD)"),
          query_param("end_date", "string", "Filter by entry_date <= (YYYY-MM-DD)")
        ],
        idempotency: :required,
        write_scopes: ["finance:write", "ledger:write"],
        write_scope_mode: "any",
        delete_description: "Deletes a draft manual journal entry.",
        input_schema: JournalEntry.input_schema(),
        update_input_schema: JournalEntry.update_input_schema(),
        record_schema: JournalEntry.record_schema()
      ),

      # ── Read + Create ──────────────────────────────────────────────
      entry(
        SurfaceContracts.Account,
        "/v1/accounts",
        "Accounts",
        [:index, :create, :show, :update],
        input_schema: account_input_schema(),
        record_schema:
          Records.serialized(SurfaceContracts.Account, ~w(account_id name type active)),
        query_params: [
          query_param("as_of_date", date_schema(), "Balance as of date (YYYY-MM-DD)"),
          query_param(
            "type",
            SurfaceContracts.Account.json_schema()["properties"]["type"],
            "Filter by account type"
          ),
          query_param(
            "active",
            %{"type" => "boolean", "default" => true},
            "Filter by active status"
          )
        ],
        update_input_schema: account_update_input_schema(),
        index_response_schema: account_index_response_schema(),
        show_response_schema: account_show_response_schema()
      ),
      full_crud_entry(
        QuoteContract,
        "/v1/quotes",
        "Quotes",
        projection_entry_opts(QuoteContract, QuoteProjections,
          update_fields: ~w(currency customer_id customer_name description document_number
            expires_at issued_at metadata total_amount),
          query_params: [
            query_param("status", "string", "Filter by status"),
            query_param("approval_status", "string", "Filter by approval status"),
            query_param("customer_id", "string", "Filter by customer UUID"),
            query_param("start_date", "string", "Filter by issued_at >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by issued_at <= (YYYY-MM-DD)")
          ]
        )
      ),
      full_crud_entry(
        PurchaseOrderContract,
        "/v1/purchase_orders",
        "Purchase Orders",
        projection_entry_opts(PurchaseOrderContract, PurchaseOrderProjections,
          query_params: [
            query_param("approval_status", "string", "Filter by approval status"),
            query_param("vendor_id", "string", "Filter by vendor UUID"),
            query_param("start_date", "string", "Filter by issued_at >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by issued_at <= (YYYY-MM-DD)")
          ]
        )
      ),
      full_crud_entry(
        VendorCreditContract,
        "/v1/vendor_credits",
        "Vendor Credits",
        projection_entry_opts(VendorCreditContract, VendorCreditProjections,
          idempotency: :command,
          query_params: [
            query_param("status", "string", "Filter by display status"),
            query_param("approval_status", "string", "Filter by approval status"),
            query_param("application_status", "string", "Filter by application status"),
            query_param("vendor_id", "string", "Filter by vendor UUID"),
            query_param("start_date", "string", "Filter by credit_date >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by credit_date <= (YYYY-MM-DD)")
          ]
        )
      ),
      full_crud_entry(
        RefundReceiptContract,
        "/v1/refund_receipts",
        "Refund Receipts",
        projection_entry_opts(RefundReceiptContract, RefundReceiptProjections,
          update_input_schema:
            create_input_schema(RefundReceiptContract, RefundReceiptProjections)
            |> update_in(["properties"], &Map.delete(&1, "status"))
            |> Map.put("required", []),
          idempotency: :command,
          query_params: [
            query_param("status", "string", "Filter by status"),
            query_param("customer_id", "string", "Filter by customer UUID"),
            query_param("payment_id", "string", "Filter by payment reference"),
            query_param("start_date", "string", "Filter by refund_date >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by refund_date <= (YYYY-MM-DD)")
          ]
        )
      ),
      full_crud_entry(
        SalesOrderContract,
        "/v1/sales_orders",
        "Sales Orders",
        projection_entry_opts(SalesOrderContract, SalesOrderProjections,
          query_params: [
            query_param("status", "string", "Filter by status"),
            query_param("customer_id", "string", "Filter by customer UUID"),
            query_param("start_date", "string", "Filter by issued_at >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by issued_at <= (YYYY-MM-DD)")
          ]
        )
      ),
      full_crud_entry(
        CanonicalBankTransferContract,
        "/v1/bank_transfers",
        "Bank Transfers",
        projection_entry_opts(CanonicalBankTransferContract, BankTransferProjections,
          idempotency: :command,
          query_params: [
            query_param("status", "string", "Filter by status"),
            query_param("start_date", "string", "Filter by transfer_date >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by transfer_date <= (YYYY-MM-DD)"),
            query_param("from_account_id", "string", "Filter by source account ID"),
            query_param("to_account_id", "string", "Filter by destination account ID")
          ]
        )
      ),
      full_crud_entry(
        CanonicalBillPaymentContract,
        "/v1/bill_payments",
        "Bill Payments",
        projection_entry_opts(CanonicalBillPaymentContract, BillPaymentProjections,
          input_schema:
            create_input_schema(CanonicalBillPaymentContract, BillPaymentProjections)
            |> put_in(["properties", "payment_account_id"], uuid_schema()),
          update_input_schema:
            create_input_schema(CanonicalBillPaymentContract, BillPaymentProjections)
            |> put_in(["properties", "allocations", "minItems"], 1)
            |> Map.put("required", []),
          idempotency: :command,
          query_params: [query_param("status", "string", "Filter by status")]
        )
      ),
      full_crud_entry(
        CanonicalDepositContract,
        "/v1/deposits",
        "Deposits",
        projection_entry_opts(CanonicalDepositContract, DepositProjections,
          input_schema:
            create_input_schema(CanonicalDepositContract, DepositProjections)
            |> update_in(["properties"], &Map.delete(&1, "dimensions")),
          update_input_schema: deposit_update_schema(),
          idempotency: :command,
          query_params: [
            query_param("status", "string", "Filter by status"),
            query_param("start_date", "string", "Filter by deposit_date >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by deposit_date <= (YYYY-MM-DD)")
          ]
        )
      ),
      read_create_entry(
        CanonicalPaymentContract,
        "/v1/payments",
        "Payments",
        projection_entry_opts(CanonicalPaymentContract, PaymentProjections,
          input_schema:
            create_input_schema(CanonicalPaymentContract, PaymentProjections)
            |> Map.update!("required", &Enum.uniq(["occurred_at" | &1])),
          idempotency: :command,
          custom_actions: [custom_action("confirm", "Confirm a draft payment")],
          query_params: [
            query_param("status", "string", "Filter by status"),
            query_param("invoice_id", "string", "Filter by invoice reference"),
            query_param("start_date", "string", "Filter by occurred_at >= (YYYY-MM-DD)"),
            query_param("end_date", "string", "Filter by occurred_at <= (YYYY-MM-DD)")
          ]
        )
      ),

      # ── Read Only ──────────────────────────────────────────────────
      read_only_entry(
        SurfaceContracts.BankAccount,
        "/v1/bank/accounts",
        "Banking",
        record_schema: Records.bank_account(),
        show_response_schema: bank_account_detail_schema(),
        page_size_limit: 100,
        query_params: [
          query_param(
            "status",
            %{"type" => "string", "enum" => ~w(active inactive closed)},
            "Filter by status"
          ),
          query_param("active", "boolean", "Filter by active or inactive status")
        ],
        custom_actions: [
          custom_action("sync", "Trigger a sync for this bank account", :post,
            response_schema: bank_account_sync_schema(),
            required_scopes: ["banking:write"]
          )
        ],
        read_scopes: ["banking:read"],
        write_scopes: ["banking:write"]
      ),
      read_only_entry(
        SurfaceContracts.BankTransaction,
        "/v1/bank/transactions",
        "Banking",
        record_schema: Records.bank_transaction(),
        custom_actions: [
          custom_action("categorize", "Categorize a bank transaction", :post,
            request_body: json_request_body(categorization_schema())
          ),
          custom_action("reconcile", "Reconcile a bank transaction"),
          custom_action("unreconcile", "Unreconcile a bank transaction")
        ],
        query_params: [
          query_param("bank_account_id", "string", "Filter by bank account ID"),
          query_param("start_date", "string", "Earliest posting date or ISO 8601 timestamp"),
          query_param("end_date", "string", "Latest posting date or ISO 8601 timestamp"),
          query_param(
            "status",
            %{"type" => "string", "enum" => ~w(pending posted reconciled excluded)},
            "Filter by status"
          )
        ]
      )
    ]
  end

  defp full_crud_entry(contract, path_prefix, tag, opts) do
    entry(contract, path_prefix, tag, @full_crud_ops, opts)
  end

  defp read_create_entry(contract, path_prefix, tag, opts) do
    entry(contract, path_prefix, tag, @read_create_ops, opts)
  end

  defp read_only_entry(contract, path_prefix, tag, opts) do
    entry(contract, path_prefix, tag, @read_only_ops, opts)
  end

  defp entry(contract, path_prefix, tag, operations, opts) do
    @entry_defaults
    |> Map.merge(%{
      contract: contract,
      path_prefix: path_prefix,
      tag: tag,
      operations: operations
    })
    |> Map.merge(Map.new(opts))
  end

  defp custom_action(action, description, method \\ :post, opts \\ []) do
    %{
      action: action,
      method: method,
      description: description,
      required_scopes: Keyword.get(opts, :required_scopes),
      scope_mode: Keyword.get(opts, :scope_mode),
      request_body: Keyword.get(opts, :request_body),
      response_schema: Keyword.get(opts, :response_schema),
      deprecated: Keyword.get(opts, :deprecated, false)
    }
  end

  def approval_revision,
    do: %{
      "type" => "string",
      "pattern" => "^[0-9a-f]{64}$",
      "example" => String.duplicate("a", 64)
    }

  defp invoice_approval_body do
    %{"type" => "object", "properties" => %{"expected_revision" => approval_revision()}}
    |> json_request_body()
    |> Map.put("required", false)
    |> Map.put(
      "description",
      "Operator keys with receivables:approve require the reviewed invoice's approval_revision as expected_revision and an Idempotency-Key. Broad writers may omit both. A changed review returns 409."
    )
  end

  defp document_lifecycle_actions(approval_body \\ nil) do
    [
      custom_action("submit", "Submit a document for approval"),
      custom_action("approve", "Approve a pending document", :post, request_body: approval_body),
      custom_action("reject", "Reject a pending document"),
      custom_action("void", "Void a document")
    ]
  end

  defp query_param(name, type, description) when is_binary(type),
    do: query_param(name, %{"type" => type}, description)

  defp query_param(name, schema, description) do
    %{name: name, schema: schema, description: description}
  end

  @doc "Returns manual path definitions for non-contract routes (reports, etc.)."
  @spec manual_paths() :: map()
  def manual_paths do
    %{
      "/v1/access" => %{
        "get" =>
          secured_operation("Access", "Check this key's profile and capabilities", "getAccess",
            authorization_note: "Any valid API key. No financial read grant is required.",
            success_description: "Fixed access flags and optional reader settings",
            success_schema: Summary.access()
          )
      },
      "/v1/book" => %{
        "get" =>
          secured_operation(
            "Accounts",
            "Identify the current company and its posting settings",
            "getBook",
            required_scopes: ["finance:read"],
            success_description: "Company bound to the authenticated key",
            success_schema:
              record_envelope(
                "book",
                Records.record(%{
                  "name" => %{"type" => "string"},
                  "functional_currency" => %{"type" => "string"},
                  "invoice_approval_required" => %{"type" => "boolean"},
                  "scopes" => %{"type" => "array", "items" => %{"type" => "string"}},
                  "capabilities" => %{"type" => "array", "items" => %{"type" => "string"}}
                })
              )
          )
      },
      "/v1/invoices/{id}/settlement" => %{
        "get" =>
          secured_operation(
            "Invoices",
            "Read invoice approval and payment state",
            "getInvoiceSettlement",
            parameters: [path_param("id", "Invoice ID")],
            required_scopes: ["finance:read"],
            success_description: "Payment status and balance in invoice currency",
            success_schema:
              record_envelope(
                "invoice_settlement",
                Records.record(%{
                  "customer_id" => nullable_uuid_schema(),
                  "document_number" => nullable_string_schema(),
                  "approval_status" => %{"type" => "string"},
                  "payment_status" => nullable_string_schema(),
                  "currency" => %{"type" => "string"},
                  "total_amount" => decimal_string_schema(),
                  "amount_paid" => decimal_string_schema(),
                  "balance_due" => decimal_string_schema(),
                  "updated_at" => %{"type" => "string", "format" => "date-time"}
                })
              )
          )
      },
      "/v1/invoices/{id}/post" => %{
        "post" =>
          secured_operation(
            "Invoices",
            "Submit and approve a reviewed invoice draft",
            "postInvoiceDraft",
            parameters: [path_param("id", "Invoice ID")],
            required_scopes: ["finance:write"],
            request_body:
              json_request_body(
                Records.record(%{
                  "expected_updated_at" => %{"type" => "string", "format" => "date-time"}
                })
              ),
            additional_errors: %{
              "409" => "Draft changed, requires separate approval, or posting conflicted"
            },
            success_description: "Approved invoice",
            success_schema:
              record_envelope("invoice", %{"$ref" => "#/components/schemas/InvoiceRecord"})
          )
      },
      "/v1/reports/trial_balance" => %{
        "get" =>
          secured_operation("Reports", "Get trial balance report", "getTrialBalance",
            parameters: report_parameters(:as_of),
            success_description: "Trial balance data",
            success_schema: trial_balance_response_schema()
          )
      },
      "/v1/reports/trial_balance/export" => %{
        "post" =>
          secured_operation("Reports", "Export trial balance CSV", "exportTrialBalance",
            parameters: report_parameters(:as_of),
            success_description: "Trial balance export",
            success_status: "201",
            success_schema: export_response_schema()
          )
      },
      "/v1/reports/income_statement" => %{
        "get" =>
          secured_operation(
            "Reports",
            "Get income statement (profit & loss)",
            "getIncomeStatement",
            parameters: report_parameters(:range),
            success_description: "Income statement data",
            success_schema: income_statement_response_schema()
          )
      },
      "/v1/reports/income_statement/export" => %{
        "post" =>
          secured_operation("Reports", "Export income statement CSV", "exportIncomeStatement",
            parameters: report_parameters(:range),
            success_description: "Income statement export",
            success_status: "201",
            success_schema: export_response_schema()
          )
      },
      "/v1/reports/income_statement/export_pdf" => %{
        "post" =>
          secured_operation(
            "Reports",
            "Export income statement PDF",
            "exportIncomeStatementPdf",
            parameters: report_parameters(:range),
            success_description: "Income statement PDF export",
            success_status: "201",
            success_schema: export_response_schema()
          )
      },
      "/v1/reports/balance_sheet" => %{
        "get" =>
          secured_operation("Reports", "Get balance sheet", "getBalanceSheet",
            parameters: report_parameters(:as_of),
            success_description: "Balance sheet data",
            success_schema: balance_sheet_response_schema()
          )
      },
      "/v1/reports/balance_sheet/export" => %{
        "post" =>
          secured_operation("Reports", "Export balance sheet CSV", "exportBalanceSheet",
            parameters: report_parameters(:as_of),
            success_description: "Balance sheet export",
            success_status: "201",
            success_schema: export_response_schema()
          )
      },
      "/v1/reports/balance_sheet/export_pdf" => %{
        "post" =>
          secured_operation("Reports", "Export balance sheet PDF", "exportBalanceSheetPdf",
            parameters: report_parameters(:as_of),
            success_description: "Balance sheet PDF export",
            success_status: "201",
            success_schema: export_response_schema()
          )
      },
      "/v1/reports/cash_flow" => %{
        "get" =>
          secured_operation("Reports", "Get cash-flow statement", "getCashFlow",
            parameters: report_parameters(:range),
            success_description: "Cash-flow statement data",
            success_schema: cash_flow_response_schema()
          )
      },
      "/v1/reports/cash_flow/export" => %{
        "post" =>
          secured_operation("Reports", "Export cash-flow statement CSV", "exportCashFlow",
            parameters: report_parameters(:range),
            success_description: "Cash-flow statement export",
            success_status: "201",
            success_schema: export_response_schema()
          )
      },
      "/v1/reports/cash_flow/export_pdf" => %{
        "post" =>
          secured_operation(
            "Reports",
            "Export cash-flow statement PDF",
            "exportCashFlowPdf",
            parameters: report_parameters(:range),
            success_description: "Cash-flow statement PDF export",
            success_status: "201",
            success_schema: export_response_schema()
          )
      },
      "/v1/proposals" => %{
        "post" =>
          secured_operation(
            "Proposals",
            "Submit an issued invoice or payment for human review",
            "createProposal",
            scope_mode: "exact",
            parameters: [required_idempotency_parameter()],
            request_body: json_request_body(%{"$ref" => "#/components/schemas/ProposalInput"}),
            additional_errors: %{
              "409" => "Duplicate invoice, duplicate payment or idempotency conflict",
              "500" => "Unable to save proposal"
            },
            success_description:
              "Proposal queued for review. No invoice or payment has been posted.",
            success_status: "201",
            success_schema: Proposal.response_schema()
          )
      },
      "/v1/proposals/{id}" => %{
        "get" =>
          secured_operation(
            "Proposals",
            "Get the status of this client's proposal",
            "getProposal",
            scope_mode: "exact",
            parameters: [path_param("id", "Proposal ID")],
            additional_errors: %{"500" => "Unable to fetch proposal"},
            success_description: "Current review status",
            success_schema: Proposal.response_schema()
          )
      },
      "/v1/recurring_templates" => %{
        "get" =>
          secured_operation("Recurring", "List recurring templates", "listRecurringTemplates",
            parameters:
              pagination_parameters() ++
                [
                  query_parameter("entity_type", "string", "Filter by invoice or vendor_bill"),
                  query_parameter("active", "boolean", "Filter by active status")
                ],
            success_description: "Recurring template list",
            success_schema: recurring_template_list_response_schema(),
            required_scopes: ["finance:read"]
          ),
        "post" =>
          secured_operation("Recurring", "Create recurring template", "createRecurringTemplate",
            request_body: json_request_body(recurring_template_create_schema()),
            success_description: "Created recurring template",
            success_status: "201",
            success_schema: recurring_template_response_schema(),
            required_scopes: ["finance:write"]
          )
      },
      "/v1/attachments" => %{
        "get" =>
          secured_operation("Attachments", "List record attachments", "listAttachments",
            parameters: attachment_record_params() ++ pagination_parameters(),
            success_description: "Attachment list",
            success_schema: attachment_list_response_schema()
          ),
        "post" =>
          secured_operation("Attachments", "Create record attachment", "createAttachment",
            request_body: json_request_body(attachment_create_schema()),
            success_description: "Created attachment",
            success_status: "201",
            success_schema: record_envelope("attachment", attachment_entry_schema())
          )
      },
      "/v1/attachments/{id}" => %{
        "get" =>
          secured_operation("Attachments", "Get record attachment", "getAttachment",
            parameters:
              [path_param("id", "Attachment ID")] ++
                attachment_record_params() ++
                [query_parameter("include_content", "boolean", "Include base64 file content")],
            success_description: "Attachment",
            success_schema: attachment_response_schema()
          ),
        "delete" =>
          secured_operation("Attachments", "Delete record attachment", "deleteAttachment",
            parameters: [path_param("id", "Attachment ID")] ++ attachment_record_params(),
            success_description: "Deleted attachment",
            success_schema: attachment_deleted_response_schema()
          )
      },
      "/v1/attachments/{id}/download" => %{
        "get" =>
          secured_operation("Attachments", "Download record attachment", "downloadAttachment",
            parameters: [path_param("id", "Attachment ID")] ++ attachment_record_params(),
            success_description: "Attachment bytes",
            success_content: attachment_download_content()
          )
      },
      "/v1/webhook_endpoints" => %{
        "get" =>
          secured_operation("Webhooks", "List outbound webhook endpoints", "listWebhookEndpoints",
            parameters: pagination_parameters(),
            success_description: "Webhook endpoint list",
            success_schema: webhook_endpoint_list_response_schema()
          ),
        "post" =>
          secured_operation(
            "Webhooks",
            "Create outbound webhook endpoint",
            "createWebhookEndpoint",
            request_body: json_request_body(webhook_endpoint_create_schema()),
            success_description: "Created webhook endpoint",
            success_status: "201",
            success_schema: webhook_endpoint_response_schema(include_secret?: true)
          )
      },
      "/v1/webhook_endpoints/{id}" => %{
        "delete" =>
          secured_operation(
            "Webhooks",
            "Delete outbound webhook endpoint",
            "deleteWebhookEndpoint",
            parameters: [path_param("id", "Webhook endpoint ID")],
            success_description: "Deleted webhook endpoint",
            success_schema: webhook_endpoint_deleted_response_schema()
          )
      },
      "/v1/datasets" => %{
        "get" =>
          secured_operation("Datasets", "List datasets", "listDatasets",
            parameters: [query_parameter("scope", "string", "Filter by dataset scope")],
            success_description: "Dataset list",
            success_schema: dataset_list_response_schema()
          )
      },
      "/v1/datasets/{id}" => %{
        "get" =>
          secured_operation("Datasets", "Get dataset metadata", "getDataset",
            parameters: [path_param("id", "Dataset ID")],
            success_description: "Dataset metadata",
            success_schema: dataset_response_schema()
          )
      },
      "/v1/datasets/{id}/data" => %{
        "get" =>
          secured_operation("Datasets", "Query dataset data", "queryDatasetData",
            parameters: [
              path_param("id", "Dataset ID"),
              query_parameter(
                "format",
                %{"type" => "string", "enum" => ~w(json csv), "default" => "json"},
                "Response format"
              ),
              query_parameter(
                "limit",
                %{"type" => "integer", "minimum" => 1, "maximum" => 1000, "default" => 100},
                "Maximum number of rows"
              ),
              query_parameter(
                "offset",
                %{"type" => "integer", "minimum" => 0, "default" => 0},
                "Number of rows to skip"
              )
            ],
            success_description:
              "JSON page or CSV text with a header row. Allow application/json in Accept for both formats.",
            success_content: dataset_query_response_content()
          )
      },
      "/v1/datasets/{id}/export" => %{
        "post" =>
          secured_operation("Datasets", "Export dataset CSV", "exportDataset",
            parameters: [path_param("id", "Dataset ID")],
            additional_errors: %{"500" => "Unable to export dataset"},
            success_description: "Dataset export",
            success_status: "201",
            success_schema: dataset_export_response_schema()
          )
      },
      "/v1/journal_entries/{id}/memo" => %{
        "patch" =>
          secured_operation(
            "Journal Entries",
            "Update or clear the memo on a manual journal entry",
            "updateJournalEntryMemo",
            parameters: [
              path_param("id", "Journal entry ID"),
              required_idempotency_parameter()
            ],
            scope_mode: "any",
            request_body:
              json_request_body(%{
                "type" => "object",
                "required" => ["memo"],
                "properties" => %{"memo" => nullable_string_schema()}
              }),
            additional_errors: %{"500" => "Journal entry lookup or memo update failed"},
            success_description: "Journal entry",
            success_schema: journal_entry_response_schema()
          )
      },
      "/v1/accounts/bulk" => %{
        "post" =>
          secured_operation(
            "Accounts",
            "Bulk create chart of accounts entries",
            "bulkCreateAccounts",
            request_body: json_request_body(bulk_accounts_request_schema()),
            success_description: "Bulk account creation result",
            success_schema: bulk_accounts_response_schema()
          )
      },
      "/v1/bank/transactions/pending" => %{
        "get" =>
          secured_operation(
            "Banking",
            "List pending bank transactions",
            "listPendingBankTransactions",
            parameters:
              pagination_parameters() ++
                [query_parameter("bank_account_id", "string", "Filter by bank account ID")],
            success_description: "List of pending transactions",
            success_schema: bank_transaction_list_response_schema()
          )
      },
      "/v1/bank/transactions/batch" => %{
        "post" =>
          secured_operation(
            "Banking",
            "Batch categorize bank transactions",
            "batchCategorizeBankTransactions",
            request_body: json_request_body(batch_categorize_transactions_schema()),
            success_description: "Batch result",
            success_schema: batch_result_response_schema()
          )
      },
      "/v1/bank/transactions/{id}/apply_payment" => %{
        "post" =>
          secured_operation(
            "Banking",
            "Apply a pending USD deposit to one unpaid customer invoice in full",
            "applyInvoiceDeposit",
            parameters: [
              path_param("id", "Bank transaction ID"),
              %{
                "in" => "header",
                "name" => "Idempotency-Key",
                "required" => true,
                "schema" => %{"type" => "string"}
              }
            ],
            required_scopes: ["finance:read", "banking:read", "finance:write"],
            scope_mode: "all",
            request_body:
              json_request_body(
                Records.record(%{
                  "invoice_id" => uuid_schema(),
                  "customer_id" => uuid_schema(),
                  "bank_account_id" => uuid_schema(),
                  "deposit_to_account_id" => uuid_schema(),
                  "amount" => decimal_string_schema(),
                  "currency" => %{"type" => "string", "enum" => ["USD"]},
                  "posted_at" => %{"type" => "string", "format" => "date-time"},
                  "expected_invoice_updated_at" => %{"type" => "string", "format" => "date-time"}
                })
              ),
            additional_errors: %{"409" => "Deposit or invoice changed or cannot be applied"},
            success_description: "Linked customer payment identified by its payment UUID",
            success_schema:
              record_envelope(
                "bank_invoice_payment",
                Records.record(%{
                  "invoice_id" => uuid_schema(),
                  "bank_transaction_id" => uuid_schema(),
                  "amount" => decimal_string_schema(),
                  "currency" => %{"type" => "string"}
                })
              )
          )
      },
      "/v1/bank/transactions/{id}/matches" => %{
        "get" =>
          secured_operation(
            "Banking",
            "List bank transaction match suggestions",
            "listBankTransactionMatches",
            parameters: [path_param("id", "Bank transaction ID")],
            success_description: "List of suggested document matches",
            success_schema: bank_transaction_match_list_response_schema()
          )
      }
    }
    |> Map.merge(summary_paths())
  end

  defp summary_paths do
    for {path, operation_id, title, scope, params, schema} <- Summary.routes(), into: %{} do
      operation =
        secured_operation("Summary", title, operation_id,
          required_scopes: [scope],
          scope_mode: "exact",
          authorization_note: "Requires the private_agent profile and the exact grant.",
          parameters: params,
          success_description: "Reduced financial data with fixed fields",
          success_schema: schema,
          additional_errors: %{"500" => "Unable to prepare summary"}
        )

      {path, %{"get" => operation}}
    end
  end

  @doc "Common pagination and sort parameters for collection endpoints."
  def pagination_parameters(maximum \\ 200) do
    [
      %{
        "name" => "limit",
        "in" => "query",
        "schema" => %{"type" => "integer", "default" => 50, "minimum" => 1, "maximum" => maximum},
        "description" => "Maximum number of records to return"
      },
      %{
        "name" => "page",
        "in" => "query",
        "schema" => %{"type" => "integer", "default" => 1, "minimum" => 1},
        "description" => "Page number"
      },
      %{
        "name" => "sort",
        "in" => "query",
        "schema" => %{"type" => "string"},
        "description" =>
          "Sort by a whitelisted field. Prefix with '-' for descending order, e.g. '-created_at'."
      }
    ]
  end

  defp secured_operation(tag, summary, operation_id, opts) do
    required_scopes =
      Keyword.get(opts, :required_scopes) || manual_required_scopes(tag, operation_id)

    scope_mode = Keyword.get(opts, :scope_mode)
    authorization_note = Keyword.get(opts, :authorization_note) || manual_authorization_note(tag)

    %{
      "tags" => [tag],
      "summary" => summary,
      "operationId" => operation_id,
      "responses" =>
        standard_responses(
          Keyword.fetch!(opts, :success_description),
          Keyword.get(opts, :success_status, "200"),
          Keyword.get(opts, :success_schema),
          Keyword.get(opts, :success_content)
        ),
      "security" => [%{"BearerAuth" => []}]
    }
    |> put_manual_errors(tag, opts)
    |> maybe_put("parameters", Keyword.get(opts, :parameters))
    |> maybe_put("requestBody", Keyword.get(opts, :request_body))
    |> put_scope_metadata(required_scopes, scope_mode)
    |> maybe_put("x-backfill-authorization-note", authorization_note)
  end

  defp put_manual_errors(operation, tag, opts) do
    member? = Enum.any?(Keyword.get(opts, :parameters, []), &(&1["in"] == "path"))
    errors = Keyword.get(opts, :additional_errors, %{})

    errors =
      if tag == "Attachments",
        do: Map.put(errors, "500", "Attachment storage error"),
        else: errors

    errors =
      if member? or tag == "Attachments", do: Map.put(errors, "404", "Not found"), else: errors

    update_in(
      operation,
      ["responses"],
      &Map.merge(
        &1,
        Map.new(errors, fn {status, description} ->
          {status, error_response(description)}
        end)
      )
    )
  end

  defp standard_responses(success_description, success_status, success_schema, success_content) do
    success_response =
      cond do
        is_map(success_content) ->
          %{"description" => success_description, "content" => success_content}

        is_map(success_schema) ->
          %{
            "description" => success_description,
            "content" => json_content(success_schema)
          }

        true ->
          %{"description" => success_description}
      end

    %{
      to_string(success_status) => success_response,
      "401" => error_response("Unauthorized"),
      "403" => error_response("Forbidden"),
      "422" => error_response("Validation error")
    }
  end

  defp manual_required_scopes("Reports", _operation_id), do: ["reports:read"]
  defp manual_required_scopes("Proposals", _operation_id), do: ["proposals:write"]
  defp manual_required_scopes("Datasets", _operation_id), do: ["reports:read"]
  defp manual_required_scopes("Accounts", _operation_id), do: ["finance:write"]

  defp manual_required_scopes("Journal Entries", _operation_id),
    do: ["finance:write", "ledger:write"]

  defp manual_required_scopes("Attachments", _operation_id), do: nil

  defp manual_required_scopes("Banking", operation_id)
       when operation_id in ["listPendingBankTransactions", "listBankTransactionMatches"],
       do: ["finance:read"]

  defp manual_required_scopes("Banking", _operation_id), do: ["finance:write"]

  defp manual_required_scopes("Webhooks", "listWebhookEndpoints"), do: ["connectors:read"]
  defp manual_required_scopes("Webhooks", _operation_id), do: ["connectors:write"]

  defp manual_required_scopes(_tag, _operation_id), do: nil

  defp manual_authorization_note("Attachments") do
    "Requires read or write access to the owning record identified by record_type and record_id."
  end

  defp manual_authorization_note("Proposals") do
    "Requires an explicit proposals:write grant. Only the submitting API client can check status. " <>
      "A human reviewer must apply or dismiss it in the Inbox or a review batch."
  end

  defp manual_authorization_note(_tag), do: nil

  defp put_scope_metadata(operation, nil, _scope_mode), do: operation

  defp put_scope_metadata(operation, scopes, scope_mode) do
    operation
    |> Map.put("x-backfill-required-scopes", List.wrap(scopes))
    |> maybe_put("x-backfill-scope-mode", scope_mode)
  end

  defp json_content(schema) do
    %{
      "application/json" => %{
        "schema" => schema
      }
    }
  end

  defp error_response(description) do
    %{
      "description" => description,
      "content" => json_content(%{"$ref" => "#/components/schemas/ErrorResponse"})
    }
  end

  defp report_parameters(:as_of) do
    [
      date_query_param("as_of_date", "Report as-of date", true),
      date_query_param("comparative_as_of_date", "Comparison as-of date", false)
      | common_report_parameters()
    ]
  end

  defp report_parameters(:range) do
    [
      date_query_param("start_date", "Period start date", true),
      date_query_param("end_date", "Period end date", true),
      date_query_param("comparative_start_date", "Supply with comparative_end_date", false),
      date_query_param("comparative_end_date", "Supply with comparative_start_date", false)
      | common_report_parameters()
    ]
  end

  defp common_report_parameters do
    [
      query_parameter(
        "method",
        %{"type" => "string", "enum" => ["accrual"], "default" => "accrual"},
        "Accounting method"
      ),
      %{
        "name" => "dimensions",
        "in" => "query",
        "style" => "deepObject",
        "explode" => true,
        "schema" => dimensions_schema(),
        "description" =>
          "Filter by dimension, e.g. dimensions[location]=west. The dimension_location alias is also accepted."
      }
    ]
  end

  defp dimensions_schema,
    do: %{"type" => "object", "additionalProperties" => %{"type" => "string"}}

  defp date_query_param(name, description, required) do
    %{
      "name" => name,
      "in" => "query",
      "required" => required,
      "schema" => date_schema(),
      "description" => description
    }
  end

  defp query_parameter(name, type, description) when is_binary(type),
    do: query_parameter(name, %{"type" => type}, description)

  defp query_parameter(name, schema, description) do
    %{
      "name" => name,
      "in" => "query",
      "schema" => schema,
      "description" => description
    }
  end

  defp path_param(name, description) do
    %{
      "name" => name,
      "in" => "path",
      "required" => true,
      "schema" => %{"type" => "string"},
      "description" => description
    }
  end

  def required_idempotency_parameter do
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
      "description" => "Stable command key. Reuse it only when retrying the same request."
    }
  end

  defp json_request_body(schema) do
    %{
      "required" => true,
      "content" => %{
        "application/json" => %{
          "schema" => schema
        }
      }
    }
  end

  defp attachment_record_params do
    [
      Map.put(query_parameter("record_type", "string", "Attached record type"), "required", true),
      Map.put(query_parameter("record_id", uuid_schema(), "Attached record ID"), "required", true)
    ]
  end

  defp attachment_download_content do
    Map.new(ContentTypes.allowed(), fn mime ->
      {mime, %{"schema" => %{"type" => "string", "format" => "binary"}}}
    end)
  end

  defp recurring_template_create_schema do
    %{
      "type" => "object",
      "required" => ["name", "entity_type", "document_payload"],
      "properties" => %{
        "name" => %{"type" => "string"},
        "entity_type" => %{"type" => "string", "enum" => ["invoice", "vendor_bill"]},
        "mode" => %{"type" => "string", "enum" => ["scheduled", "reminder"]},
        "frequency" => %{"type" => "string", "enum" => ["daily", "weekly", "monthly", "yearly"]},
        "time_of_day" => %{"type" => "string", "description" => "UTC time in HH:MM"},
        "day_of_week" => %{"type" => "string"},
        "day_of_month" => %{"type" => "integer", "minimum" => 1, "maximum" => 31},
        "month" => %{"type" => "string"},
        "schedule" => %{"type" => "string", "description" => "Advanced cron expression override"},
        "start_date" => %{"type" => "string", "format" => "date"},
        "end_type" => %{"type" => "string", "enum" => ["never", "on_date", "after_count"]},
        "end_date" => %{"type" => "string", "format" => "date"},
        "max_occurrences" => %{"type" => "integer", "minimum" => 1},
        "document_payload" => %{
          "type" => "object",
          "description" => "Canonical invoice or vendor bill payload",
          "additionalProperties" => true
        }
      }
    }
  end

  defp recurring_template_data_schema do
    Records.record(%{
      "id" => uuid_schema(),
      "name" => %{"type" => "string"},
      "entity_type" => %{"type" => "string", "enum" => ["invoice", "vendor_bill"]},
      "mode" => %{"type" => "string", "enum" => ["scheduled", "reminder"]},
      "schedule" => %{"type" => "string"},
      "schedule_label" => %{"type" => "string"},
      "payload" => %{"type" => "object", "additionalProperties" => true},
      "next_run_at" => nullable_datetime_schema(),
      "last_run_at" => nullable_datetime_schema(),
      "start_date" => nullable_date_schema(),
      "end_type" => %{"type" => "string", "enum" => ["never", "on_date", "after_count"]},
      "end_date" => nullable_date_schema(),
      "max_occurrences" => %{"type" => ["integer", "null"]},
      "occurrence_count" => %{"type" => "integer"},
      "active" => %{"type" => "boolean"},
      "created_at" => nullable_datetime_schema(),
      "updated_at" => nullable_datetime_schema()
    })
    |> Map.put("additionalProperties", false)
  end

  defp recurring_template_response_schema do
    %{
      "type" => "object",
      "required" => ["id", "object", "data"],
      "properties" => %{
        "id" => uuid_schema(),
        "object" => %{"type" => "string", "enum" => ["recurring_template"]},
        "data" => recurring_template_data_schema()
      }
    }
  end

  defp recurring_template_list_response_schema do
    %{
      "type" => "object",
      "required" => ["object", "data", "pagination"],
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["list"]},
        "data" => %{"type" => "array", "items" => recurring_template_response_schema()},
        "pagination" => pagination_schema()
      }
    }
  end

  defp attachment_create_schema do
    %{
      "type" => "object",
      "required" => ["record_type", "record_id", "filename", "content_type", "base64_content"],
      "properties" => %{
        "record_type" => %{"type" => "string"},
        "record_id" => uuid_schema(),
        "filename" => %{"type" => "string"},
        "content_type" => %{"type" => "string"},
        "base64_content" => %{"type" => "string"},
        "kind" => %{"type" => "string"},
        "title" => %{"type" => "string"},
        "description" => %{"type" => "string"},
        "source" => %{"type" => "string"}
      }
    }
  end

  defp attachment_entry_schema do
    Records.record(%{
      "attachment_id" => uuid_schema(),
      "kind" => %{"type" => "string", "enum" => ~w(receipt attachment generated)},
      "filename" => %{"type" => "string"},
      "content_type" => nullable_string_schema(),
      "byte_size" => %{"type" => ["integer", "null"]},
      "storage_path" => %{"type" => "string"},
      "uploaded_by" => nullable_uuid_schema(),
      "inserted_at" => nullable_datetime_schema()
    })
  end

  # Lists may include an inline file saved before the attachment table existed.
  defp legacy_attachment_schema do
    Records.record(%{
      "attachment_id" => %{"type" => "null"},
      "legacy" => %{"type" => "boolean", "enum" => [true]},
      "kind" => %{"type" => "string"},
      "filename" => nullable_string_schema(),
      "content_type" => nullable_string_schema(),
      "storage_path" => %{"type" => "string"}
    })
  end

  defp attachment_response_schema do
    entry =
      put_in(attachment_entry_schema(), ["properties", "base64_content"], %{
        "type" => "string",
        "contentEncoding" => "base64"
      })

    record_envelope("attachment", entry)
  end

  defp attachment_list_response_schema do
    Records.record(%{
      "object" => %{"type" => "string", "enum" => ["list"]},
      "data" => %{
        "type" => "array",
        "items" => %{"oneOf" => [attachment_entry_schema(), legacy_attachment_schema()]}
      },
      "pagination" => pagination_schema(),
      "count" => %{"type" => "integer"}
    })
  end

  defp attachment_deleted_response_schema do
    %{
      "type" => "object",
      "required" => ["id", "object", "deleted"],
      "properties" => %{
        "id" => uuid_schema(),
        "object" => %{"type" => "string", "enum" => ["attachment"]},
        "deleted" => %{"type" => "boolean"}
      }
    }
  end

  defp webhook_endpoint_create_schema do
    %{
      "type" => "object",
      "required" => ["url", "event_types"],
      "properties" => %{
        "url" => %{"type" => "string", "format" => "uri"},
        "description" => nullable_string_schema(),
        "event_types" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Event types to deliver. Use '*' for all supported outbound webhook events."
        }
      }
    }
  end

  defp webhook_endpoint_response_schema(opts \\ []) do
    %{
      "type" => "object",
      "required" => ["id", "object", "data"],
      "properties" => %{
        "id" => uuid_schema(),
        "object" => %{"type" => "string", "enum" => ["webhook_endpoint"]},
        "data" => webhook_endpoint_data_schema(opts)
      }
    }
  end

  defp webhook_endpoint_list_response_schema do
    %{
      "type" => "object",
      "required" => ["object", "data", "pagination"],
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["list"]},
        "data" => %{"type" => "array", "items" => webhook_endpoint_response_schema()},
        "pagination" => pagination_schema()
      }
    }
  end

  defp webhook_endpoint_deleted_response_schema do
    %{
      "type" => "object",
      "required" => ["id", "object", "deleted"],
      "properties" => %{
        "id" => uuid_schema(),
        "object" => %{"type" => "string", "enum" => ["webhook_endpoint"]},
        "deleted" => %{"type" => "boolean"}
      }
    }
  end

  defp webhook_endpoint_data_schema(opts) do
    properties = %{
      "url" => %{"type" => "string", "format" => "uri"},
      "description" => nullable_string_schema(),
      "event_types" => %{"type" => "array", "items" => %{"type" => "string"}},
      "secret_prefix" => %{"type" => "string"},
      "status" => %{"type" => "string"},
      "last_success_at" => nullable_datetime_schema(),
      "last_failure_at" => nullable_datetime_schema(),
      "created_at" => %{"type" => "string", "format" => "date-time"},
      "updated_at" => %{"type" => "string", "format" => "date-time"}
    }

    properties =
      if Keyword.get(opts, :include_secret?, false) do
        Map.put(properties, "secret", %{
          "type" => "string",
          "description" => "Standard Webhooks signing secret. Returned only on creation."
        })
      else
        properties
      end

    Records.record(properties)
  end

  defp bank_account_detail_schema do
    data = Records.bank_account()

    data =
      Records.record(Map.put(data["properties"], "total_transactions", %{"type" => "integer"}))

    record_envelope("bank_account", data)
  end

  defp bank_account_sync_schema do
    data =
      Records.record(%{
        "status" => %{"type" => "string", "enum" => ["sync_initiated"]},
        "message" => %{"type" => "string"},
        "last_import_at" => nullable_datetime_schema()
      })

    record_envelope("bank_account_sync", data)
  end

  defp record_envelope(name, data) do
    Records.record(%{
      "id" => uuid_schema(),
      "object" => %{"type" => "string", "enum" => [name]},
      "data" => data
    })
  end

  defp categorization_schema do
    %{
      "type" => "object",
      "properties" => %{
        "transaction_type" => Records.transaction_type(),
        "category" => %{"type" => "string"},
        "expense_account_id" => uuid_schema(),
        "revenue_account_id" => uuid_schema(),
        "transfer_account_id" => uuid_schema(),
        "customer_id" => uuid_schema(),
        "vendor_id" => uuid_schema()
      }
    }
  end

  defp batch_categorize_transactions_schema do
    properties =
      Map.merge(categorization_schema()["properties"], %{
        "id" => uuid_schema(),
        "action" => %{
          "type" => "string",
          "enum" => ["categorize", "exclude"],
          "default" => "categorize"
        },
        "exclude_reason" => %{"type" => "string"}
      })

    Records.record(%{
      "transactions" => %{
        "type" => "array",
        "items" => %{"type" => "object", "required" => ["id"], "properties" => properties}
      }
    })
  end

  defp update_input_schema(contract, create_only_fields) do
    contract.json_schema()
    |> Map.update!("properties", &Map.drop(&1, create_only_fields))
    |> Map.put("required", [])
  end

  defp account_input_schema do
    SurfaceContracts.Account.json_schema()
    |> update_in(["properties"], &Map.delete(&1, "parent_name"))
  end

  defp account_update_input_schema do
    properties =
      SurfaceContracts.Account.json_schema()["properties"]
      |> Map.drop(~w(account_id parent_name))
      |> Map.merge(%{
        "is_active" => %{"type" => "boolean", "description" => "Alias for active"},
        "metadata" => %{"type" => "object"},
        "parent_account_id" => uuid_schema()
      })

    %{"type" => "object", "properties" => properties}
  end

  defp bulk_accounts_request_schema do
    %{
      "type" => "object",
      "required" => ["accounts"],
      "properties" => %{
        "accounts" => %{
          "type" => "array",
          "minItems" => 1,
          "items" => %{"$ref" => "#/components/schemas/AccountInput"}
        }
      }
    }
  end

  defp bulk_accounts_response_schema do
    %{
      "type" => "object",
      "required" => ["object", "data"],
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["bulk_result"]},
        "data" => %{
          "type" => "object",
          "required" => ["processed", "succeeded", "failed", "results"],
          "properties" => %{
            "processed" => %{"type" => "integer"},
            "succeeded" => %{"type" => "integer"},
            "failed" => %{"type" => "integer"},
            "results" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "required" => ["index", "status"],
                "properties" => %{
                  "index" => %{"type" => "integer"},
                  "status" => %{"type" => "string", "enum" => ["success", "error"]},
                  "account" =>
                    record_envelope("account", %{"$ref" => "#/components/schemas/AccountRecord"}),
                  "reason" => %{"type" => "object"}
                }
              }
            }
          }
        }
      }
    }
  end

  defp trial_balance_response_schema do
    report_schema("trial_balance", %{
      "as_of_date" => date_schema(),
      "rows" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "properties" => %{
            "account_id" => uuid_schema(),
            "account_code" => nullable_string_schema(),
            "account_name" => %{"type" => "string"},
            "account_type" => %{"type" => "string"},
            "debit_total" => decimal_string_schema(),
            "credit_total" => decimal_string_schema(),
            "net_debit" => decimal_string_schema(),
            "net_credit" => decimal_string_schema()
          },
          "required" => [
            "account_id",
            "account_name",
            "account_type",
            "debit_total",
            "credit_total",
            "net_debit",
            "net_credit"
          ]
        }
      },
      "totals" => debit_credit_totals_schema(),
      "balanced" => %{"type" => "boolean"}
    })
  end

  defp income_statement_response_schema do
    report_schema("income_statement", %{
      "start_date" => date_schema(),
      "end_date" => date_schema(),
      "accounting_method" => %{"type" => "string", "enum" => ["accrual"]},
      "income" => report_section_schema(),
      "cogs" => report_section_schema(),
      "gross_profit" => decimal_string_schema(),
      "expenses" => report_section_schema(),
      "net_operating_income" => decimal_string_schema(),
      "other_income" => report_section_schema(),
      "other_expenses" => report_section_schema(),
      "net_other_income" => decimal_string_schema(),
      "net_income" => decimal_string_schema()
    })
  end

  defp balance_sheet_response_schema do
    report_schema("balance_sheet", %{
      "as_of_date" => date_schema(),
      "accounting_method" => %{"type" => "string", "enum" => ["accrual"]},
      "asset_sections" => report_sections_schema(),
      "liability_sections" => report_sections_schema(),
      "equity_sections" => report_sections_schema(),
      "total_assets" => decimal_string_schema(),
      "total_liabilities" => decimal_string_schema(),
      "total_equity" => decimal_string_schema(),
      "balanced" => %{"type" => "boolean"}
    })
  end

  defp cash_flow_response_schema do
    report_schema("cash_flow", %{
      "start_date" => date_schema(),
      "end_date" => date_schema(),
      "accounting_method" => %{"type" => "string", "enum" => ["accrual"]},
      "net_income" => decimal_string_schema(),
      "operating" => %{
        "type" => "object",
        "required" => ~w(adjustments working_capital total),
        "properties" => %{
          "adjustments" => %{"type" => "array", "items" => cash_flow_row_schema()},
          "working_capital" => %{"type" => "array", "items" => cash_flow_row_schema()},
          "total" => decimal_string_schema()
        }
      },
      "investing" => cash_flow_section_schema(),
      "financing" => cash_flow_section_schema(),
      "net_change_in_cash" => decimal_string_schema(),
      "beginning_cash" => decimal_string_schema(),
      "ending_cash" => decimal_string_schema(),
      "actual_change_in_cash" => decimal_string_schema(),
      "reconciled" => %{"type" => "boolean"},
      "reconciliation_difference" => decimal_string_schema()
    })
  end

  defp report_schema(report_type, properties) do
    report =
      properties
      |> Map.merge(%{
        "object" => %{"type" => "string", "enum" => ["report"]},
        "report_type" => %{"type" => "string", "enum" => [report_type]},
        "tenant_id" => uuid_schema(),
        "functional_currency" => %{"type" => "string"}
      })
      |> Records.record()
      |> put_in(["properties", "dimensions"], dimensions_schema())

    put_in(report, ["properties", "comparison"], report)
  end

  defp report_sections_schema do
    %{"type" => "object", "additionalProperties" => report_section_schema()}
  end

  defp report_section_schema do
    Records.record(%{
      "total" => decimal_string_schema(),
      "rows" => report_rows()
    })
  end

  defp report_rows,
    do: %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/ReportRow"}}

  @doc false
  def report_row_schema do
    Records.record(%{
      "account_id" => nullable_uuid_schema(),
      "account_code" => nullable_string_schema(),
      "account_name" => %{"type" => "string"},
      "account_type" => %{"type" => "string"},
      "account_sub_type" => nullable_string_schema(),
      "debit_total" => decimal_string_schema(),
      "credit_total" => decimal_string_schema(),
      "amount" => decimal_string_schema()
    })
    |> put_in(["properties", "children"], report_rows())
  end

  defp cash_flow_section_schema do
    %{
      "type" => "object",
      "required" => ["rows", "total"],
      "properties" => %{
        "rows" => %{"type" => "array", "items" => cash_flow_row_schema()},
        "total" => decimal_string_schema()
      }
    }
  end

  defp cash_flow_row_schema do
    Records.record(%{
      "account_id" => uuid_schema(),
      "account_code" => nullable_string_schema(),
      "account_name" => nullable_string_schema(),
      "account_type" => nullable_string_schema(),
      "account_sub_type" => nullable_string_schema(),
      "section" => %{"type" => "string"},
      "opening_balance" => decimal_string_schema(),
      "closing_balance" => decimal_string_schema(),
      "delta" => decimal_string_schema(),
      "amount" => decimal_string_schema()
    })
  end

  defp export_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => uuid_schema(),
        "object" => %{"type" => "string", "enum" => ["export"]},
        "download_url" => %{"type" => "string"},
        "report_type" => %{"type" => "string"},
        "format" => %{"type" => "string"}
      },
      "required" => ["id", "object", "download_url", "report_type"]
    }
  end

  defp dataset_list_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["list"]},
        "data" => %{"type" => "array", "items" => dataset_summary_schema()}
      },
      "required" => ["object", "data"]
    }
  end

  defp dataset_summary_schema do
    record_envelope("dataset", Records.record(dataset_summary_fields()))
  end

  defp dataset_summary_fields do
    %{
      "name" => %{"type" => "string"},
      "description" => nullable_string_schema(),
      "scope" => %{"type" => "string"},
      "schema_version" => %{"type" => "string", "example" => "v1"},
      "is_default" => %{"type" => "boolean"},
      "created_at" => %{"type" => "string", "format" => "date-time"},
      "updated_at" => %{"type" => "string", "format" => "date-time"}
    }
  end

  defp dataset_response_schema do
    properties =
      Map.merge(dataset_summary_fields(), %{
        "filters" => %{"type" => "object"},
        "sort" => %{
          "type" => "object",
          "properties" => %{
            "by" => %{"type" => "string"},
            "order" => %{"type" => "string"}
          }
        },
        "columns" => %{"type" => "array", "items" => %{"type" => "string"}},
        "temporal_params" => %{"type" => "object"},
        "json_schema" => %{"type" => "object"}
      })

    record_envelope("dataset", Records.record(properties))
  end

  defp dataset_query_response_content do
    Map.merge(json_content(dataset_query_response_schema()), %{
      "text/csv" => %{
        "schema" => %{"type" => "string"}
      }
    })
  end

  defp dataset_query_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["dataset_query"]},
        "data" => %{"type" => "array", "items" => %{"type" => "object"}},
        "pagination" => offset_pagination_schema(),
        "meta" =>
          offset_pagination_schema()
          |> put_in(["properties", "as_of_date"], date_schema())
          |> put_in(["properties", "balanced"], %{"type" => "boolean"})
      },
      "required" => ["object", "data", "pagination", "meta"]
    }
  end

  defp dataset_export_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => uuid_schema(),
        "object" => %{"type" => "string", "enum" => ["export"]},
        "data" => %{
          "type" => "object",
          "properties" => %{
            "download_url" => %{"type" => "string"},
            "dataset_id" => uuid_schema(),
            "dataset_name" => %{"type" => "string"},
            "row_count" => %{"type" => "integer"}
          },
          "required" => ["download_url", "dataset_id", "dataset_name", "row_count"]
        }
      },
      "required" => ["id", "object", "data"]
    }
  end

  defp journal_entry_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => uuid_schema(),
        "object" => %{"type" => "string", "enum" => ["journal_entry"]},
        "data" => %{"$ref" => "#/components/schemas/JournalEntryRecord"}
      },
      "required" => ["id", "object", "data"]
    }
  end

  defp bank_transaction_list_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["list"]},
        "data" => %{"type" => "array", "items" => bank_transaction_response_schema()},
        "total_pending" => %{"type" => "integer"},
        "pagination" => pagination_schema()
      },
      "required" => ["object", "data", "pagination", "total_pending"]
    }
  end

  defp bank_transaction_response_schema do
    record_envelope("bank_transaction", %{"$ref" => "#/components/schemas/BankTransactionRecord"})
  end

  defp bank_transaction_match_list_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["list"]},
        "data" => %{"type" => "array", "items" => bank_transaction_match_schema()},
        "pagination" => pagination_schema()
      },
      "required" => ["object", "data", "pagination"]
    }
  end

  defp bank_transaction_match_schema do
    %{
      "type" => "object",
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["bank_transaction_match"]},
        "document_type" => %{
          "type" => "string",
          "enum" => ["invoice", "vendor_bill", "expense"]
        },
        "document_id" => uuid_schema(),
        "match_key" => %{"type" => "string"},
        "confidence" => %{"type" => "number"},
        "match_reasons" => %{"type" => "array", "items" => %{"type" => "string"}},
        "amount_difference" => nullable_string_schema(),
        "days_apart" => %{"type" => "integer"},
        "amount" => nullable_string_schema(),
        "date" => %{"type" => ["string", "null"], "format" => "date"},
        "counterparty_name" => nullable_string_schema(),
        "counterparty_id" => nullable_uuid_schema()
      },
      "required" => [
        "object",
        "document_type",
        "document_id",
        "match_key",
        "confidence",
        "match_reasons"
      ]
    }
  end

  defp batch_result_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["batch_result"]},
        "data" => %{
          "type" => "object",
          "properties" => %{
            "processed" => %{"type" => "integer"},
            "succeeded" => %{"type" => "integer"},
            "failed" => %{"type" => "integer"},
            "results" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "properties" => %{
                  "id" => nullable_uuid_schema(),
                  "status" => %{"type" => "string", "enum" => ["success", "error"]},
                  "reason" => nullable_string_schema()
                },
                "required" => ["status"]
              }
            }
          },
          "required" => ["processed", "succeeded", "failed", "results"]
        }
      },
      "required" => ["object", "data"]
    }
  end

  defp debit_credit_totals_schema do
    %{
      "type" => "object",
      "required" => ["debits", "credits"],
      "properties" => %{
        "debits" => decimal_string_schema(),
        "credits" => decimal_string_schema()
      }
    }
  end

  defp pagination_schema do
    %{
      "type" => "object",
      "properties" => %{
        "page" => %{"type" => "integer"},
        "limit" => %{"type" => "integer"},
        "total_count" => %{"type" => "integer"},
        "has_more" => %{"type" => "boolean"}
      },
      "required" => ["page", "limit", "total_count", "has_more"]
    }
  end

  defp offset_pagination_schema do
    %{
      "type" => "object",
      "properties" => %{
        "limit" => %{"type" => "integer"},
        "offset" => %{"type" => "integer"},
        "total_count" => %{"type" => "integer"},
        "has_more" => %{"type" => "boolean"}
      },
      "required" => ["limit", "offset", "total_count", "has_more"]
    }
  end

  defp uuid_schema, do: %{"type" => "string", "format" => "uuid"}
  defp nullable_uuid_schema, do: %{"type" => ["string", "null"], "format" => "uuid"}
  defp date_schema, do: %{"type" => "string", "format" => "date"}
  defp decimal_string_schema, do: %{"type" => "string", "description" => "Decimal string"}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp invoice_input_schema(action) do
    ensure_projection_modules!(CanonicalInvoiceContract, InvoiceProjections)

    canonical = CanonicalInvoiceContract.json_schema()["properties"]
    schema = InvoiceProjections.create_input_schema()

    properties =
      schema["properties"]
      |> Map.merge(
        Map.take(canonical, ~w(memo document_date effective_date subsidiary_id dimensions))
      )

    case action do
      :create ->
        # The REST validator requires invoice_id before deriving the source identity.
        properties =
          properties
          |> Map.merge(
            Map.take(canonical, ~w(approval_status payment_status amount_paid balance_due))
          )
          |> Map.put("invoice_id", %{
            "type" => "string",
            "minLength" => 1,
            "description" => "Caller-provided invoice identifier."
          })

        schema
        |> Map.put("properties", properties)
        |> Map.update!("required", &["invoice_id" | &1])
        |> Map.put("example", %{
          "invoice_id" => "INV-1001",
          "customer_id" => "7f9c2e8a-4d3b-4f6a-9a71-2f4c9c6c2b1a",
          "status" => "draft",
          "currency" => "USD",
          "total_amount" => "100.00",
          "lines" => [%{"line_ref" => "1", "description" => "Consulting", "amount" => "100.00"}]
        })

      :update ->
        schema
        |> Map.put("properties", Map.drop(properties, ~w(invoice_id customer_name)))
        |> Map.put("required", [])
        |> Map.put("example", %{"memo" => "Updated invoice memo"})
    end
  end

  defp invoice_record_schema do
    # DocumentLine persists `line_item` for lines without an explicit type.
    schema = record_schema(CanonicalInvoiceContract, InvoiceProjections)
    line_type = ["properties", "lines", "items", "properties", "line_type", "enum"]

    # The projection preserves a version timestamp but falls back to a stored date.
    schema
    |> update_in(line_type, &(&1 ++ ["line_item"]))
    |> put_in(["properties", "due_at"], %{
      "description" => "Due date or timestamp, depending on the source invoice.",
      "anyOf" => [date_schema(), %{"type" => "string", "format" => "date-time"}]
    })
  end

  defp credit_memo_create_input_schema do
    ensure_projection_modules!(CanonicalCreditMemoContract, CreditMemoProjections)

    schema = CreditMemoProjections.create_input_schema()

    properties =
      schema
      |> Map.fetch!("properties")
      |> Map.delete("invoice_id")
      |> Map.put("memo", nullable_string_schema())
      |> put_in(["status", "enum"], ["open"])
      |> update_in(["approval_status", "enum"], &List.delete(&1, "void"))

    schema
    |> Map.put("properties", properties)
    |> Map.update("required", [], &List.delete(&1, "invoice_id"))
  end

  # The API workflow always starts these documents in draft. Only lifecycle
  # operations can advance them, even if a legacy caller sends a status.
  defp draft_input_schema(contract, projection) do
    create_input_schema(contract, projection)
    |> update_in(["properties"], &Map.drop(&1, ~w(status approval_status)))
    |> Map.update!("required", &(&1 -- ~w(status approval_status)))
    |> Map.put("description", "Creates a draft. Use lifecycle actions to change its status.")
  end

  defp deposit_update_schema do
    edits =
      create_input_schema(CanonicalDepositContract, DepositProjections)
      |> editable_fields(~w(cashback_amount currency deposit_date deposit_to_account_id
        document_number lines memo metadata status total_amount))
      |> update_in(["properties", "status", "enum"], &List.delete(&1, "void"))

    void =
      Records.record(%{"status" => %{"type" => "string", "enum" => ["void"]}})
      |> Map.put("additionalProperties", false)

    %{"oneOf" => [edits, void]}
  end

  defp editable_fields(schema, names) do
    properties = Map.new(names, fn name -> {name, Map.fetch!(schema["properties"], name)} end)
    %{"type" => "object", "properties" => properties, "required" => []}
  end

  defp projection_entry_opts(contract_module, projection_module, opts) do
    {fields, opts} = Keyword.pop(opts, :update_fields)
    input = opts[:input_schema] || create_input_schema(contract_module, projection_module)

    opts =
      if fields,
        do: Keyword.put(opts, :update_input_schema, editable_fields(input, fields)),
        else: opts

    opts
    |> Keyword.put(:input_schema, input)
    |> Keyword.put_new_lazy(:record_schema, fn ->
      record_schema(contract_module, projection_module)
    end)
  end

  defp create_input_schema(contract_module, projection_module) do
    ensure_projection_modules!(contract_module, projection_module)
    projection_module.create_input_schema()
  end

  defp record_schema(contract_module, projection_module) do
    ensure_projection_modules!(contract_module, projection_module)
    projection_module.api() |> Projection.json_schema!() |> Records.projected(contract_module)
  end

  defp ensure_projection_modules!(contract_module, projection_module) do
    Code.ensure_compiled!(contract_module)
    Code.ensure_compiled!(projection_module)
  end

  defp account_index_response_schema do
    %{
      "type" => "object",
      "properties" => %{
        "object" => %{"type" => "string", "enum" => ["list"]},
        "data" => %{
          "type" => "array",
          "items" => account_runtime_record_schema(false)
        },
        "pagination" => pagination_schema(),
        "as_of_date" => %{"type" => "string", "format" => "date"}
      },
      "required" => ["object", "data", "pagination", "as_of_date"]
    }
  end

  defp account_show_response_schema do
    account_runtime_record_schema(true)
  end

  defp account_runtime_record_schema(include_description?) do
    data_properties =
      %{
        "code" => nullable_string_schema(),
        "name" => %{"type" => "string"},
        "account_type" => %{
          "type" => "string",
          "enum" => ["asset", "liability", "equity", "revenue", "expense"]
        },
        "is_active" => %{"type" => "boolean"},
        "normal_balance" => %{"type" => "string", "enum" => ["debit", "credit"]},
        "balance" => nullable_string_schema()
      }
      |> maybe_put_description(include_description?)

    record_envelope("account", Records.record(data_properties))
  end

  defp maybe_put_description(properties, true) do
    Map.put(properties, "description", nullable_string_schema())
  end

  defp maybe_put_description(properties, false), do: properties

  defp nullable_string_schema do
    %{"type" => ["string", "null"]}
  end

  defp nullable_datetime_schema do
    %{"type" => ["string", "null"], "format" => "date-time"}
  end

  defp nullable_date_schema do
    %{"type" => ["string", "null"], "format" => "date"}
  end
end

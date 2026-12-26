// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
// Generated from Backfill OpenAPI 1.0.0.
// Do not edit by hand. Run: pnpm --filter @backfill-io/api-client generate


// A named interface lets downstream declarations refer to the empty variant.
// The private symbol keeps "type" in detail usable as a narrowing check.
declare const emptyObject: unique symbol;
export interface EmptyObject {
  readonly [emptyObject]?: never;
}
type NonEmptyArray<T> = [T, ...T[]];
type AtLeastTwo<T> = [T, T, ...T[]];

export interface Components {
  schemas: {
    AccountInput: {
      account_id?: string;
      active?: boolean;
      code?: string;
      description?: string;
      name: string;
      slot?: string;
      sub_type?: string;
      subsidiary_id?: string;
      type: "asset" | "liability" | "equity" | "revenue" | "expense";
    };
    AccountRecord: {
      account_id: string;
      active: "true" | "false";
      code: string | null;
      created_at: string;
      description: string | null;
      name: string;
      parent_name: string | null;
      slot: string | null;
      sub_type: string | null;
      subsidiary_id: string | null;
      type: "asset" | "liability" | "equity" | "revenue" | "expense";
      updated_at: string;
    };
    AccountUpdateInput: {
      active?: boolean;
      code?: string;
      description?: string;
      is_active?: boolean;
      metadata?: Record<string, unknown>;
      name?: string;
      parent_account_id?: string;
      slot?: string;
      sub_type?: string;
      subsidiary_id?: string;
      type?: "asset" | "liability" | "equity" | "revenue" | "expense";
    };
    BankAccountInput: {
      account_type?: "checking" | "savings" | "credit_card" | "money_market" | "other";
      available_balance?: string;
      balance_as_of?: string;
      currency?: string;
      current_balance?: string;
      gl_account_code?: string;
      gl_account_id?: string;
      institution_name?: string;
      last_import_at?: string;
      last_transaction_date?: string;
      mask?: string;
      metadata?: Record<string, unknown>;
      name: string;
      status?: "active" | "inactive" | "closed";
    };
    BankAccountRecord: {
      account_type: "checking" | "savings" | "credit_card" | "money_market" | "other";
      available_balance: string | null;
      balance_as_of: string | null;
      bank_account_id: string;
      created_at: string;
      currency: string;
      current_balance: string | null;
      gl_account_code: string | null;
      gl_account_id: string | null;
      institution_name: string;
      last_import_at: string | null;
      last_transaction_date: string | null;
      mask: string | null;
      name: string;
      pending_transactions: number;
      status: "active" | "inactive" | "closed";
    };
    BankAccountUpdateInput: {
      account_type?: "checking" | "savings" | "credit_card" | "money_market" | "other";
      available_balance?: string;
      balance_as_of?: string;
      currency?: string;
      current_balance?: string;
      gl_account_code?: string;
      gl_account_id?: string;
      institution_name?: string;
      last_import_at?: string;
      last_transaction_date?: string;
      mask?: string;
      metadata?: Record<string, unknown>;
      name?: string;
      status?: "active" | "inactive" | "closed";
    };
    BankTransactionInput: {
      amount: string;
      bank_account_id: string;
      category?: string;
      check_number?: string;
      currency?: string;
      customer_id?: string;
      description?: string;
      expense_account_code?: string;
      expense_account_id?: string;
      merchant_name?: string;
      metadata?: Record<string, unknown>;
      posted_at: string;
      reference_number?: string;
      revenue_account_code?: string;
      revenue_account_id?: string;
      running_balance?: string;
      status?: "pending" | "posted" | "reconciled" | "excluded";
      transaction_type?: "expense" | "deposit" | "transfer_in" | "transfer_out" | "bank_fee" | "refund" | "credit_card_charge" | "credit_card_payment" | "credit_card_credit" | "invoice_payment" | "bill_payment";
      transfer_account_code?: string;
      transfer_account_id?: string;
      vendor_id?: string;
    };
    BankTransactionRecord: {
      amount: string;
      bank_account_id: string;
      category: string | null;
      check_number: string | null;
      created_at: string;
      currency: string;
      customer_id: string | null;
      description: string | null;
      excluded_reason: string | null;
      expense_account_code: string | null;
      expense_account_id: string | null;
      merchant_name: string | null;
      posted_at: string;
      reconciled_at: string | null;
      reference_number: string | null;
      revenue_account_code: string | null;
      revenue_account_id: string | null;
      running_balance: string | null;
      status: "pending" | "posted" | "reconciled" | "excluded";
      transaction_id: string;
      transaction_type: "expense" | "deposit" | "transfer_in" | "transfer_out" | "bank_fee" | "refund" | "credit_card_charge" | "credit_card_payment" | "credit_card_credit" | "invoice_payment" | "bill_payment" | "other" | null;
      transfer_account_code: string | null;
      transfer_account_id: string | null;
      vendor_id: string | null;
    };
    BankTransactionUpdateInput: {
      amount?: string;
      bank_account_id?: string;
      category?: string;
      check_number?: string;
      currency?: string;
      customer_id?: string;
      description?: string;
      expense_account_code?: string;
      expense_account_id?: string;
      merchant_name?: string;
      metadata?: Record<string, unknown>;
      posted_at?: string;
      reference_number?: string;
      revenue_account_code?: string;
      revenue_account_id?: string;
      running_balance?: string;
      status?: "pending" | "posted" | "reconciled" | "excluded";
      transaction_type?: "expense" | "deposit" | "transfer_in" | "transfer_out" | "bank_fee" | "refund" | "credit_card_charge" | "credit_card_payment" | "credit_card_credit" | "invoice_payment" | "bill_payment";
      transfer_account_code?: string;
      transfer_account_id?: string;
      vendor_id?: string;
    };
    BankTransferInput: {
      amount: string;
      currency: string;
      from_account_id: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      to_account_id: string;
      transfer_date: string;
      transfer_number?: string;
    };
    BankTransferRecord: {
      amount: string;
      approved_at?: string;
      approved_by?: string;
      created_at?: string;
      currency: string;
      destination_amount?: string;
      destination_currency?: string;
      dimensions?: Record<string, unknown>;
      exchange_rate?: string;
      from_account_code?: string;
      from_account_id: string;
      id?: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      residual_account_id?: string;
      residual_type?: "fx" | "fee";
      source_id: string;
      source_system: string;
      status: "draft" | "approved" | "void";
      to_account_code?: string;
      to_account_id: string;
      transfer_date: string;
      transfer_number?: string;
      updated_at?: string;
    };
    BankTransferUpdateInput: {
      amount?: string;
      currency?: string;
      from_account_id?: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      to_account_id?: string;
      transfer_date?: string;
      transfer_number?: string;
    };
    BillPaymentInput: {
      allocations?: Array<{
        allocated_on?: string;
        allocation_id?: string;
        amount: string;
        bill_id: string;
        document_amount?: string;
        document_currency?: string;
        final_allocation?: boolean;
        historical_rate?: string;
        historical_rate_date?: string;
        historical_rate_metadata?: Record<string, unknown>;
        historical_rate_source?: string;
        operational_adjustments?: Array<{
          account_id: string;
          exchange_rate: string;
          exchange_rate_date: string;
          exchange_rate_metadata?: Record<string, unknown>;
          exchange_rate_source: string;
          functional_amount: string;
          side: "debit" | "credit";
          transaction_amount: string;
          transaction_currency: string;
          type: "fee" | "discount" | "write_off" | "refund" | "overpayment";
        }>;
        original_document_amount?: string;
        original_functional_carrying_amount?: string;
        previously_applied_document_amount?: string;
        previously_relieved_functional_amount?: string;
        settlement_amount?: string;
        settlement_currency?: string;
      }>;
      amount: string;
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      bill_id?: string;
      currency: string;
      form_1099_type?: string;
      is_1099_eligible?: boolean;
      metadata?: Record<string, unknown>;
      payment_account_id?: string;
      payment_date?: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      payment_number?: string;
      status?: "pending" | "completed" | "void";
      vendor_id: string;
    };
    BillPaymentRecord: {
      allocations?: Array<{
        allocated_on?: string;
        allocation_id?: string;
        amount: string;
        bill_id: string;
        document_amount?: string;
        document_currency?: string;
        final_allocation?: boolean;
        historical_rate?: string;
        historical_rate_date?: string;
        historical_rate_metadata?: Record<string, unknown>;
        historical_rate_source?: string;
        operational_adjustments?: Array<{
          account_id: string;
          exchange_rate: string;
          exchange_rate_date: string;
          exchange_rate_metadata?: Record<string, unknown>;
          exchange_rate_source: string;
          functional_amount: string;
          side: "debit" | "credit";
          transaction_amount: string;
          transaction_currency: string;
          type: "fee" | "discount" | "write_off" | "refund" | "overpayment";
        }>;
        original_document_amount?: string;
        original_functional_carrying_amount?: string;
        previously_applied_document_amount?: string;
        previously_relieved_functional_amount?: string;
        settlement_amount?: string;
        settlement_currency?: string;
      }>;
      amount: string;
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      bill_id?: string;
      connection_id?: string;
      created_at?: string;
      currency: string;
      form_1099_type?: string;
      is_1099_eligible?: boolean;
      metadata?: Record<string, unknown>;
      payment_date?: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      payment_number?: string;
      source_id: string;
      source_system: string;
      status: "pending" | "completed" | "void";
      updated_at?: string;
      vendor_id: string;
    };
    BillPaymentUpdateInput: {
      allocations?: NonEmptyArray<{
        allocated_on?: string;
        allocation_id?: string;
        amount: string;
        bill_id: string;
        document_amount?: string;
        document_currency?: string;
        final_allocation?: boolean;
        historical_rate?: string;
        historical_rate_date?: string;
        historical_rate_metadata?: Record<string, unknown>;
        historical_rate_source?: string;
        operational_adjustments?: Array<{
          account_id: string;
          exchange_rate: string;
          exchange_rate_date: string;
          exchange_rate_metadata?: Record<string, unknown>;
          exchange_rate_source: string;
          functional_amount: string;
          side: "debit" | "credit";
          transaction_amount: string;
          transaction_currency: string;
          type: "fee" | "discount" | "write_off" | "refund" | "overpayment";
        }>;
        original_document_amount?: string;
        original_functional_carrying_amount?: string;
        previously_applied_document_amount?: string;
        previously_relieved_functional_amount?: string;
        settlement_amount?: string;
        settlement_currency?: string;
      }>;
      amount?: string;
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      bill_id?: string;
      currency?: string;
      form_1099_type?: string;
      is_1099_eligible?: boolean;
      metadata?: Record<string, unknown>;
      payment_date?: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      payment_number?: string;
      status?: "pending" | "completed" | "void";
      vendor_id?: string;
    };
    CreditMemoInput: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected";
      currency: string;
      customer_id?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      issued_at?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        invoice_line_ref?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        reason_code?: string;
        return_quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string | null;
      metadata?: Record<string, unknown>;
      reason_code?: string;
      status: "open";
      total_amount: string;
    };
    CreditMemoRecord: {
      applied_at?: string;
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      connection_id?: string;
      created_at?: string;
      currency: string;
      customer_id?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      id?: string;
      invoice_id?: string;
      issued_at?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        invoice_line_ref?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        reason_code?: string;
        return_quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      reason_code?: string;
      refunded_at?: string;
      source_id: string;
      source_system: string;
      status: "open" | "partially_applied" | "applied" | "void";
      total_amount: string;
      updated_at?: string;
    };
    CreditMemoUpdateInput: {
      currency?: string;
      customer_id?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      issued_at?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        invoice_line_ref?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        reason_code?: string;
        return_quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string | null;
      metadata?: Record<string, unknown>;
      reason_code?: string;
      total_amount?: string;
    };
    CustomerInput: {
      address?: Record<string, unknown>;
      billing_address?: Record<string, unknown>;
      category_ids?: Array<string>;
      company_name?: string;
      credit_limit?: string;
      currency?: string;
      description?: string;
      email?: string;
      metadata?: Record<string, unknown>;
      name: string;
      phone?: string;
      price_level_id?: string;
      sales_rep_id?: string;
      shipping_address?: Record<string, unknown>;
      tax_exempt?: boolean;
      tax_exempt_reason?: string;
      tax_exempt_status?: "none" | "exempt" | "pending" | "reverse_charge";
      tax_exemption_certificate?: Record<string, unknown>;
      tax_ids?: Array<Record<string, unknown>>;
    };
    CustomerRecord: {
      address: string | null;
      balance: string | null;
      billing_address: string | null;
      category_ids: string | null;
      company_name: string | null;
      created_at: string;
      credit_limit: string | null;
      currency: string | null;
      customer_id: string;
      description: string | null;
      email: string | null;
      metadata: string | null;
      name: string;
      phone: string | null;
      price_level_id: string | null;
      sales_rep_id: string | null;
      shipping_address: string | null;
      tax_exempt: string | null;
      tax_exempt_reason: string | null;
      tax_exempt_status: "none" | "exempt" | "pending" | "reverse_charge";
      tax_exemption_certificate: null;
      tax_ids: null;
      updated_at: string;
    };
    CustomerUpdateInput: {
      address?: Record<string, unknown>;
      billing_address?: Record<string, unknown>;
      category_ids?: Array<string>;
      company_name?: string;
      credit_limit?: string;
      currency?: string;
      description?: string;
      email?: string;
      metadata?: Record<string, unknown>;
      name?: string;
      phone?: string;
      price_level_id?: string;
      sales_rep_id?: string;
      shipping_address?: Record<string, unknown>;
      tax_exempt?: boolean;
    };
    DeletedEnvelope: {
      deleted: true;
      id: string;
      object: string;
      tombstoned?: true;
      voided?: true;
    };
    DepositInput: {
      cashback_account_id?: string;
      cashback_amount?: string;
      cashback_memo?: string;
      currency: string;
      deposit_date?: string;
      deposit_to_account_code?: string;
      deposit_to_account_id: string;
      document_number?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount: string;
        check_number?: string;
        currency?: string;
        customer_id?: string;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_key: string;
        line_number?: number;
        line_ref?: string;
        metadata?: Record<string, unknown>;
        payment_method?: string;
        reference_number?: string;
        source_document_id?: string;
        source_document_number?: string;
        source_document_type: "payment" | "sales_receipt" | "other";
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      status?: "pending" | "deposited" | "void";
      total_amount: string;
    };
    DepositRecord: {
      cashback_account_id?: string;
      cashback_amount?: string;
      cashback_memo?: string;
      connection_id?: string;
      created_at?: string;
      currency: string;
      deposit_date?: string;
      deposit_to_account_code?: string;
      deposit_to_account_id: string;
      dimensions?: Record<string, unknown>;
      document_number?: string;
      id?: string;
      line_items?: Array<{
        account_code?: string;
        account_id?: string;
        amount: string;
        check_number?: string;
        currency?: string;
        customer_id?: string;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_key: string;
        line_number?: number;
        line_ref?: string;
        metadata?: Record<string, unknown>;
        payment_method?: string;
        reference_number?: string;
        source_document_id?: string;
        source_document_number?: string;
        source_document_type: "payment" | "sales_receipt" | "other";
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      source_id: string;
      source_system: string;
      status: "pending" | "deposited" | "void";
      total_amount: string;
      updated_at?: string;
    };
    DepositUpdateInput: {
      cashback_amount?: string;
      currency?: string;
      deposit_date?: string;
      deposit_to_account_id?: string;
      document_number?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount: string;
        check_number?: string;
        currency?: string;
        customer_id?: string;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_key: string;
        line_number?: number;
        line_ref?: string;
        metadata?: Record<string, unknown>;
        payment_method?: string;
        reference_number?: string;
        source_document_id?: string;
        source_document_number?: string;
        source_document_type: "payment" | "sales_receipt" | "other";
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      status?: "pending" | "deposited";
      total_amount?: string;
    } | {
      cashback_amount?: never;
      currency?: never;
      deposit_date?: never;
      deposit_to_account_id?: never;
      document_number?: never;
      lines?: never;
      memo?: never;
      metadata?: never;
      status: "void";
      total_amount?: never;
    };
    ErrorResponse: {
      code: string;
      details?: Record<string, unknown> | Array<unknown>;
      errors?: Array<{
        code: string;
        field: string | null;
        message: string | Array<string>;
      }>;
      message: string;
      quarantine_id?: string | null;
      request_id?: string;
      status: "error";
    };
    ExpenseInput: {
      amount: string;
      category?: string;
      currency: string;
      description?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      effective_date?: string;
      expense_account_code?: string;
      expense_account_id?: string;
      expense_date?: string;
      form_1099_type?: string;
      is_1099_eligible?: boolean;
      lines?: Array<{
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        expense_account_code?: string;
        expense_account_id?: string;
        line_key?: string;
        line_number?: number;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        quantity?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      payment_account_id?: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      status?: string;
      tax_amount?: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    ExpenseRecord: {
      amount: string;
      category?: string;
      connection_id?: string;
      created_at?: string;
      currency: string;
      description?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      effective_date?: string;
      expense_account_code?: string;
      expense_account_id?: string;
      expense_date?: string;
      form_1099_type?: string;
      id?: string;
      is_1099_eligible?: boolean;
      line_items?: Array<{
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        expense_account_code?: string;
        expense_account_id?: string;
        line_key?: string;
        line_number?: number;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        quantity?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      payment_account_id?: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      source_id: string;
      source_system: string;
      status: string;
      tax_amount?: string;
      updated_at?: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    ExpenseUpdateInput: {
      amount?: string;
      category?: string;
      currency?: string;
      description?: string;
      document_date?: string;
      effective_date?: string;
      expense_account_code?: string;
      expense_account_id?: string;
      expense_date?: string;
      form_1099_type?: string;
      is_1099_eligible?: boolean;
      metadata?: Record<string, unknown>;
      payment_account_id?: string;
      payment_method?: string;
      tax_amount?: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    InvoiceInput: {
      amount_paid?: string;
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      balance_due?: string;
      billing_address?: Record<string, unknown>;
      currency: string;
      customer_id?: string;
      customer_name?: string;
      dimensions?: Record<string, unknown>;
      discount_details?: Array<Record<string, unknown>>;
      document_date?: string;
      document_number?: string;
      due_at?: string;
      effective_date?: string;
      invoice_id: string;
      issued_at?: string;
      lines: Array<{
        account_id?: string;
        amount: string;
        amount_includes_tax?: boolean;
        billing_period_end?: string;
        billing_period_start?: string;
        class_id?: string;
        currency?: string;
        description: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        fulfillment_line_ref?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        order_line_ref?: string;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        subscription_item_id?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      payment_status?: "unpaid" | "partially_paid" | "paid" | "uncollectible";
      ship_method?: string;
      shipping_address?: Record<string, unknown>;
      shipping_details?: Record<string, unknown>;
      status?: string;
      subsidiary_id?: string;
      tax_behavior?: "inclusive" | "exclusive";
      terms?: string;
      total_amount: string;
    };
    InvoiceRecord: {
      billing_address?: Record<string, unknown>;
      connection_id?: string;
      created_at?: string;
      currency: string;
      customer?: {
        email?: string;
        id?: string;
        metadata?: Record<string, unknown>;
        name?: string;
      };
      discount_amount?: string;
      discount_details?: Array<Record<string, unknown>>;
      document_date?: string;
      document_number?: string;
      due_at?: string;
      effective_date?: string;
      id?: string;
      issued_at?: string;
      lines: Array<{
        account_id?: string;
        amount: string;
        amount_includes_tax?: boolean;
        billing_period_end?: string;
        billing_period_start?: string;
        class_id?: string;
        currency?: string;
        description: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        fulfillment_line_ref?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only" | "line_item";
        location_id?: string;
        metadata?: Record<string, unknown>;
        order_line_ref?: string;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        subscription_item_id?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      ship_method?: string;
      shipping_address?: Record<string, unknown>;
      shipping_details?: Record<string, unknown>;
      source_id: string;
      source_system: string;
      status?: string;
      subsidiary_id?: string;
      subtotal?: string;
      tax_amount?: string;
      tax_behavior?: "inclusive" | "exclusive";
      total_amount: string;
      updated_at?: string;
    };
    InvoiceUpdateInput: {
      billing_address?: Record<string, unknown>;
      currency?: string;
      customer_id?: string;
      dimensions?: Record<string, unknown>;
      discount_details?: Array<Record<string, unknown>>;
      document_date?: string;
      document_number?: string;
      due_at?: string;
      effective_date?: string;
      issued_at?: string;
      lines?: Array<{
        account_id?: string;
        amount: string;
        amount_includes_tax?: boolean;
        billing_period_end?: string;
        billing_period_start?: string;
        class_id?: string;
        currency?: string;
        description: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        fulfillment_line_ref?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        order_line_ref?: string;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        subscription_item_id?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      ship_method?: string;
      shipping_address?: Record<string, unknown>;
      shipping_details?: Record<string, unknown>;
      status?: string;
      subsidiary_id?: string;
      tax_behavior?: "inclusive" | "exclusive";
      terms?: string;
      total_amount?: string;
    };
    ItemInput: {
      active?: boolean;
      asset_account_id?: string;
      class_id?: string;
      cogs_account_id?: string;
      description?: string;
      expense_account_id?: string;
      is_purchased?: boolean;
      is_sold?: boolean;
      locations?: Array<{
        location_id?: string;
        quantity_on_hand?: string;
        reorder_point?: string;
      }>;
      metadata?: Record<string, unknown>;
      name: string;
      preferred_vendor_id?: string;
      purchase_cost?: string;
      quantity_on_hand?: string;
      reorder_point?: string;
      revenue_account_id?: string;
      sku?: string;
      subsidiary_id?: string;
      track_inventory?: boolean;
      type?: "good" | "service";
      unit_label?: string;
      unit_price?: string;
    };
    ItemRecord: {
      active?: boolean;
      asset_account_id?: string;
      class_id?: string;
      cogs_account_id?: string;
      connection_id?: string;
      created_at?: string;
      description?: string;
      expense_account_id?: string;
      is_purchased?: boolean;
      is_sold?: boolean;
      locations?: Array<{
        location_id?: string;
        quantity_on_hand?: string;
        reorder_point?: string;
      }>;
      metadata?: Record<string, unknown>;
      name: string;
      preferred_vendor_id?: string;
      product_id: string;
      purchase_cost?: string;
      quantity_on_hand?: string;
      reorder_point?: string;
      revenue_account_id?: string;
      sku?: string;
      source_system?: string;
      subsidiary_id?: string;
      track_inventory?: boolean;
      type?: "good" | "service";
      unit_label?: string;
      unit_price?: string;
      updated_at?: string;
    };
    ItemUpdateInput: {
      active?: boolean;
      asset_account_id?: string;
      class_id?: string;
      cogs_account_id?: string;
      description?: string;
      expense_account_id?: string;
      is_purchased?: boolean;
      is_sold?: boolean;
      locations?: Array<{
        location_id?: string;
        quantity_on_hand?: string;
        reorder_point?: string;
      }>;
      metadata?: Record<string, unknown>;
      name?: string;
      preferred_vendor_id?: string;
      purchase_cost?: string;
      quantity_on_hand?: string;
      reorder_point?: string;
      revenue_account_id?: string;
      sku?: string;
      subsidiary_id?: string;
      track_inventory?: boolean;
      type?: "good" | "service";
      unit_label?: string;
      unit_price?: string;
    };
    JournalEntryInput: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      currency?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      effective_date?: string;
      entry_date: string;
      entry_number?: string;
      lines: AtLeastTwo<{
        account_code?: string;
        account_id: string;
        class_id?: string;
        credit_amount?: string | number;
        debit_amount?: string | number;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_number?: number;
        line_ref?: string;
        location_id?: string;
        metadata?: Record<string, unknown>;
      } & ({
        debit_amount: string | number;
      } | {
        credit_amount: string | number;
      })>;
      memo?: string;
      metadata?: Record<string, unknown>;
      period_unlock_password?: string;
      posting_period?: string;
      primary_transaction_currency?: string;
      reverses_entry_id?: string;
      status?: "draft" | "posted";
    };
    JournalEntryRecord: {
      created_at: string;
      currency: string | null;
      currency_contract_version: 1;
      currency_conversion_status: "complete" | "not_required" | "missing_rate" | "legacy_unresolved" | null;
      currency_schema_version: number | null;
      entry_date: string;
      entry_number: string | null;
      functional_currency: string | null;
      functional_totals: {
        available?: never;
        balanced: boolean;
        credits: string;
        currency: string | null;
        debits: string;
        reason?: never;
      } | {
        available: false;
        balanced: null;
        credits: null;
        currency: string | null;
        debits: null;
        reason: string;
      };
      legacy_amount_semantics: "source_amounts_compatibility";
      lines: Array<{
        account_code: string | null;
        account_id: string;
        account_name: string | null;
        class_id: string | null;
        credit_amount: string | null;
        debit_amount: string | null;
        dimensions: Record<string, unknown>;
        exchange_rate: string | null;
        exchange_rate_date: string | null;
        exchange_rate_metadata: Record<string, unknown> | null;
        exchange_rate_source: string | null;
        functional_credit_amount: string | null;
        functional_currency: string | null;
        functional_debit_amount: string | null;
        id: string;
        line_number: number;
        line_ref: string;
        location_id: string | null;
        memo: string | null;
        transaction_credit_amount: string | null;
        transaction_currency: string | null;
        transaction_debit_amount: string | null;
        valuation_basis: "current" | "historical" | "closing" | "functional_residual" | null;
      }>;
      memo: string | null;
      posted_at: string | null;
      primary_transaction_currency: string | null;
      rate_date: string | null;
      rate_provenance: Record<string, unknown> | null;
      status: "draft" | "posted" | "pending_reversal" | "reversed" | "superseded" | "deleted";
      totals: {
        balanced: boolean;
        credits: string;
        debits: string;
      };
      transaction_totals: Array<{
        balanced: boolean;
        credits: string;
        currency: string;
        debits: string;
      }>;
      updated_at: string;
    };
    JournalEntryUpdateInput: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      currency?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      effective_date?: string;
      entry_date?: string;
      entry_number?: string;
      lines?: AtLeastTwo<{
        account_code?: string;
        account_id: string;
        class_id?: string;
        credit_amount?: string | number;
        debit_amount?: string | number;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_number?: number;
        line_ref?: string;
        location_id?: string;
        metadata?: Record<string, unknown>;
      } & ({
        debit_amount: string | number;
      } | {
        credit_amount: string | number;
      })>;
      memo?: string;
      metadata?: Record<string, unknown>;
      period_unlock_password?: string;
      posting_period?: string;
    };
    ListEnvelope: {
      data: Array<ComponentSchemas["RecordEnvelope"]>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
    Pagination: {
      has_more: boolean;
      limit: number;
      page: number;
      total_count: number;
    };
    PaymentInput: {
      allocations?: Array<{
        allocated_at?: string;
        allocation_id?: string;
        amount: string;
        document_amount?: string;
        document_currency?: string;
        final_allocation?: boolean;
        historical_rate?: string;
        historical_rate_date?: string;
        historical_rate_metadata?: Record<string, unknown>;
        historical_rate_source?: string;
        invoice_id: string;
        operational_adjustments?: Array<{
          account_id: string;
          exchange_rate: string;
          exchange_rate_date: string;
          exchange_rate_metadata?: Record<string, unknown>;
          exchange_rate_source: string;
          functional_amount: string;
          side: "debit" | "credit";
          transaction_amount: string;
          transaction_currency: string;
          type: "fee" | "discount" | "write_off" | "refund" | "overpayment";
        }>;
        original_document_amount?: string;
        original_functional_carrying_amount?: string;
        previously_applied_document_amount?: string;
        previously_relieved_functional_amount?: string;
        settlement_amount?: string;
        settlement_currency?: string;
      }>;
      amount: string;
      currency: string;
      customer_id?: string;
      deposit_to_account_code?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      exchange_rate?: string;
      fees?: string;
      invoice_id?: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      net_amount?: string;
      occurred_at: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      reference_number?: string;
      settled_at?: string;
      status: "pending" | "completed" | "failed" | "refunded" | "void";
    };
    PaymentRecord: {
      allocations?: Array<{
        allocated_at?: string;
        allocation_id?: string;
        amount: string;
        document_amount?: string;
        document_currency?: string;
        final_allocation?: boolean;
        historical_rate?: string;
        historical_rate_date?: string;
        historical_rate_metadata?: Record<string, unknown>;
        historical_rate_source?: string;
        invoice_id: string;
        operational_adjustments?: Array<{
          account_id: string;
          exchange_rate: string;
          exchange_rate_date: string;
          exchange_rate_metadata?: Record<string, unknown>;
          exchange_rate_source: string;
          functional_amount: string;
          side: "debit" | "credit";
          transaction_amount: string;
          transaction_currency: string;
          type: "fee" | "discount" | "write_off" | "refund" | "overpayment";
        }>;
        original_document_amount?: string;
        original_functional_carrying_amount?: string;
        previously_applied_document_amount?: string;
        previously_relieved_functional_amount?: string;
        settlement_amount?: string;
        settlement_currency?: string;
      }>;
      amount: string;
      connection_id?: string;
      created_at?: string;
      currency: string;
      customer_id?: string;
      deposit_to_account_code?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      exchange_rate?: string;
      fees?: string;
      invoice_id?: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      net_amount?: string;
      occurred_at?: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      reference_number?: string;
      settled_at?: string;
      source_id: string;
      source_system: string;
      status: "pending" | "completed" | "failed" | "refunded" | "void";
      updated_at?: string;
    };
    PaymentUpdateInput: {
      allocations?: Array<{
        allocated_at?: string;
        allocation_id?: string;
        amount: string;
        document_amount?: string;
        document_currency?: string;
        final_allocation?: boolean;
        historical_rate?: string;
        historical_rate_date?: string;
        historical_rate_metadata?: Record<string, unknown>;
        historical_rate_source?: string;
        invoice_id: string;
        operational_adjustments?: Array<{
          account_id: string;
          exchange_rate: string;
          exchange_rate_date: string;
          exchange_rate_metadata?: Record<string, unknown>;
          exchange_rate_source: string;
          functional_amount: string;
          side: "debit" | "credit";
          transaction_amount: string;
          transaction_currency: string;
          type: "fee" | "discount" | "write_off" | "refund" | "overpayment";
        }>;
        original_document_amount?: string;
        original_functional_carrying_amount?: string;
        previously_applied_document_amount?: string;
        previously_relieved_functional_amount?: string;
        settlement_amount?: string;
        settlement_currency?: string;
      }>;
      amount?: string;
      currency?: string;
      customer_id?: string;
      deposit_to_account_code?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      exchange_rate?: string;
      fees?: string;
      invoice_id?: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      net_amount?: string;
      occurred_at?: string;
      payment_method?: string;
      payment_method_details?: Record<string, unknown>;
      payment_method_type?: "check" | "credit_card" | "ach" | "cash" | "wire" | "other";
      reference_number?: string;
      settled_at?: string;
      status?: "pending" | "completed" | "failed" | "refunded" | "void";
    };
    ProposalBatch: {
      id: string;
      items: Array<ComponentSchemas["ProposalBatchItem"]>;
      resume?: {
        fingerprint: string;
        ids: NonEmptyArray<string>;
        revision: number;
      } | null;
      revision: number;
      title: string;
    };
    ProposalBatchChange: {
      account_ids?: never;
      action: "import_invoice";
      draft_key?: string;
      evidence?: [{
        base64_content: string;
        content_type: "application/pdf";
        filename: string;
      }];
      id?: never;
      payload: {
        currency: string;
        customer_id: string;
        document_date: string;
        document_number: string;
        due_date: string;
        lines: NonEmptyArray<{
          account_id: string;
          amount: string;
          description: string;
          item_id?: string;
          quantity?: never;
          unit_price?: never;
        } | {
          account_id: string;
          amount: string;
          description: string;
          item_id?: string;
          quantity: string;
          unit_price: string;
        }>;
        total_amount: string;
      };
      title?: never;
    } | {
      account_ids?: never;
      action: "record_payment";
      draft_key?: string;
      evidence?: [{
        base64_content: string;
        content_type: "image/png" | "image/jpeg";
        filename: string;
      }];
      id?: never;
      payload: {
        amount: string;
        currency: string;
        deposit_account_id: string;
        invoice_id?: string;
        invoice_proposal_id?: string;
        payment_date: string;
        reference?: string;
      } & ({
        invoice_id: string;
        invoice_proposal_id?: never;
      } | {
        invoice_id?: never;
        invoice_proposal_id: string;
      });
      title?: never;
    } | {
      account_ids?: never;
      action: "create_journal";
      draft_key?: string;
      evidence?: never;
      id?: never;
      payload: {
        currency: "USD";
        entry_date: string;
        lines: AtLeastTwo<{
          account_id: string;
          credit_amount?: string;
          debit_amount?: string;
          memo?: string;
        } & ({
          credit_amount?: never;
          debit_amount: string;
        } | {
          credit_amount: string;
          debit_amount?: never;
        })>;
        memo?: string;
      };
      title?: never;
    } | {
      account_ids?: never;
      action: "apply_deposit";
      draft_key?: string;
      evidence?: never;
      id?: never;
      payload: {
        amount: string;
        bank_account_id: string;
        bank_transaction_id: string;
        currency: "USD";
        customer_id: string;
        deposit_to_account_id: string;
        invoice_id?: string;
        invoice_proposal_id?: string;
        posted_at: string;
      } & ({
        invoice_id: string;
        invoice_proposal_id?: never;
      } | {
        invoice_id?: never;
        invoice_proposal_id: string;
      });
      title?: never;
    } | {
      account_ids?: never;
      action: "categorize";
      draft_key?: string;
      evidence?: never;
      id?: never;
      payload: {
        amount: string;
        bank_account_id: string;
        bank_transaction_id: string;
        currency: "USD";
        expense_account_id: string;
        posted_at: string;
      };
      title?: never;
    } | {
      account_ids?: never;
      action: "rename";
      draft_key?: never;
      evidence?: never;
      id?: never;
      payload?: never;
      title: string;
    } | {
      account_ids?: never;
      action: "include";
      draft_key?: never;
      evidence?: never;
      id: string;
      payload?: never;
      title?: never;
    } | {
      account_ids?: never;
      action: "dismiss";
      draft_key?: never;
      evidence?: never;
      id: string;
      payload?: never;
      title?: never;
    } | {
      account_ids: NonEmptyArray<string>;
      action: "set_invoice_accounts";
      draft_key?: never;
      evidence?: never;
      id: string;
      payload?: never;
      title?: never;
    };
    ProposalBatchItem: {
      action: "import_invoice" | "record_payment" | "create_journal" | "apply_deposit" | "categorize";
      customer_id?: string | null;
      customer_name?: string | null;
      document_id?: string | null;
      draft_key?: string | null;
      evidence?: {
        content_type: string;
        filename: string;
        sha256: string;
      } | null;
      id: string;
      item_names?: Record<string, string> | null;
      message?: string | null;
      original_accounts?: NonEmptyArray<string> | null;
      payload: Record<string, unknown>;
      revision: string;
      status: "pending_review" | "applied" | "dismissed" | "failed" | "held";
    };
    ProposalBatchPreview: {
      fingerprint: string;
      items: Array<{
        blockers: Array<string>;
        checks: Record<string, "passed" | "failed">;
        credits: string;
        currency: string;
        debits: string;
        digest: string;
        fingerprint: string;
        id: string;
        kind: string;
        lines: Array<{
          account_id: string;
          account_name: string;
          account_type: string;
          credit: string;
          debit: string;
        }>;
        read_set_fingerprint: string | null;
        semantic_hash: string | null;
        warnings: Array<string>;
      }>;
      ready: boolean;
      totals: Array<{
        assets: string;
        credits: string;
        currency: string;
        debits: string;
        equity: string;
        liabilities: string;
        net_income: string;
      }>;
    };
    ProposalInput: {
      action: "import_invoice";
      batch_id?: string;
      evidence?: [{
        base64_content: string;
        content_type: "application/pdf";
        filename: string;
      }];
      payload: {
        currency: string;
        customer_id: string;
        document_date: string;
        document_number: string;
        due_date: string;
        lines: NonEmptyArray<{
          account_id: string;
          amount: string;
          description: string;
          item_id?: string;
          quantity?: never;
          unit_price?: never;
        } | {
          account_id: string;
          amount: string;
          description: string;
          item_id?: string;
          quantity: string;
          unit_price: string;
        }>;
        total_amount: string;
      };
    } | {
      action: "record_payment";
      batch_id?: string;
      evidence?: [{
        base64_content: string;
        content_type: "image/png" | "image/jpeg";
        filename: string;
      }];
      payload: {
        amount: string;
        currency: string;
        deposit_account_id: string;
        invoice_id?: string;
        invoice_proposal_id?: string;
        payment_date: string;
        reference?: string;
      } & ({
        invoice_id: string;
        invoice_proposal_id?: never;
      } | {
        invoice_id?: never;
        invoice_proposal_id: string;
      });
    };
    ProposalRecord: {
      action: "import_invoice" | "record_payment";
      batch_id: string | null;
      document_id: string | null;
      inbox_task_id: string | null;
      status: "pending_review" | "applied" | "dismissed";
    };
    PurchaseOrderInput: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      currency: string;
      description?: string;
      document_number?: string;
      expected_date?: string;
      issued_at: string;
      metadata?: Record<string, unknown>;
      total_amount: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    PurchaseOrderRecord: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      created_at?: string;
      currency: string;
      description?: string;
      document_number?: string;
      expected_date?: string;
      issued_at?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        billed_quantity?: string;
        class_id?: string;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_key?: string;
        line_number?: number;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        quantity?: string;
        received_quantity?: string;
        tax_amount?: string;
        tax_code?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      po_id: string;
      source_system?: string;
      total_amount: string;
      updated_at?: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    PurchaseOrderUpdateInput: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      currency?: string;
      description?: string;
      document_number?: string;
      expected_date?: string;
      issued_at?: string;
      metadata?: Record<string, unknown>;
      total_amount?: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    QuoteInput: {
      currency: string;
      customer_id?: string;
      customer_name?: string;
      description?: string;
      document_number?: string;
      expires_at?: string;
      issued_at: string;
      metadata?: Record<string, unknown>;
      status?: "draft" | "open" | "accepted" | "expired" | "void";
      total_amount: string;
    };
    QuoteRecord: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      created_at?: string;
      currency: string;
      customer_id?: string;
      customer_name?: string;
      description?: string;
      document_number?: string;
      expires_at?: string;
      issued_at?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        class_id?: string;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_key?: string;
        line_number?: number;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        quantity?: string;
        tax_amount?: string;
        tax_code?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      quote_id: string;
      source_system?: string;
      status?: "draft" | "open" | "accepted" | "expired" | "void";
      total_amount: string;
      updated_at?: string;
    };
    QuoteUpdateInput: {
      currency?: string;
      customer_id?: string;
      customer_name?: string;
      description?: string;
      document_number?: string;
      expires_at?: string;
      issued_at?: string;
      metadata?: Record<string, unknown>;
      total_amount?: string;
    };
    RecordEnvelope: {
      data: Record<string, unknown>;
      id: string;
      object: string;
    };
    RefundReceiptInput: {
      balance_transaction_id?: string;
      billing_address?: Record<string, unknown>;
      billing_country_code?: string;
      billing_state?: string;
      charge_id?: string;
      credit_memo_id?: string;
      currency: string;
      customer_id?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      discount_amount?: string;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      exchange_rate?: string;
      fee_amount?: string;
      fee_details?: Array<Record<string, unknown>>;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        charge_line_ref?: string;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: Record<string, unknown>;
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        payment_line_ref?: string;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<Record<string, unknown>>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: string;
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      net_amount?: string;
      original_payment_currency?: string;
      payment_id?: string;
      reason?: string;
      refund_date: string;
      refund_method?: string;
      settlement_currency?: string;
      shipping_address?: Record<string, unknown>;
      source_currency?: string;
      status?: "pending" | "succeeded" | "failed" | "canceled";
      subsidiary_id?: string;
      subtotal?: string;
      tax_amount?: string;
      total_amount: string;
    };
    RefundReceiptRecord: {
      balance_transaction_id?: string;
      billing_address?: Record<string, unknown>;
      billing_country_code?: string;
      billing_state?: string;
      charge_id?: string;
      created_at?: string;
      credit_memo_id?: string;
      currency: string;
      customer_id?: string;
      customer_name?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      discount_amount?: string;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      exchange_rate?: string;
      fee_amount?: string;
      fee_details?: Array<Record<string, unknown>>;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        charge_line_ref?: string;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: Record<string, unknown>;
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        payment_line_ref?: string;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<Record<string, unknown>>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: string;
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      net_amount?: string;
      original_payment_currency?: string;
      payment_id?: string;
      reason?: string;
      refund_date?: string;
      refund_id: string;
      refund_method?: string;
      settlement_currency?: string;
      shipping_address?: Record<string, unknown>;
      source_currency?: string;
      source_metadata?: Record<string, unknown>;
      source_system?: string;
      status?: "pending" | "succeeded" | "failed" | "canceled";
      subsidiary_id?: string;
      subtotal?: string;
      tax_amount?: string;
      total_amount: string;
      updated_at?: string;
    };
    RefundReceiptUpdateInput: {
      balance_transaction_id?: string;
      billing_address?: Record<string, unknown>;
      billing_country_code?: string;
      billing_state?: string;
      charge_id?: string;
      credit_memo_id?: string;
      currency?: string;
      customer_id?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      discount_amount?: string;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      exchange_rate?: string;
      fee_amount?: string;
      fee_details?: Array<Record<string, unknown>>;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        charge_line_ref?: string;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: Record<string, unknown>;
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        payment_line_ref?: string;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<Record<string, unknown>>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: string;
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      net_amount?: string;
      original_payment_currency?: string;
      payment_id?: string;
      reason?: string;
      refund_date?: string;
      refund_method?: string;
      settlement_currency?: string;
      shipping_address?: Record<string, unknown>;
      source_currency?: string;
      subsidiary_id?: string;
      subtotal?: string;
      tax_amount?: string;
      total_amount?: string;
    };
    ReportRow: {
      account_code: string | null;
      account_id: string | null;
      account_name: string;
      account_sub_type: string | null;
      account_type: string;
      amount: string;
      children?: Array<ComponentSchemas["ReportRow"]>;
      credit_total: string;
      debit_total: string;
    };
    SalesOrderInput: {
      currency: string;
      customer_id?: string;
      document_number?: string;
      issued_at?: string;
      metadata?: Record<string, unknown>;
      status?: "draft" | "open" | "closed" | "void";
      total_amount: string;
    };
    SalesOrderRecord: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      created_at?: string;
      currency: string;
      customer_id?: string;
      customer_name?: string;
      document_number?: string;
      issued_at?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        class_id?: string;
        description?: string;
        dimensions?: Record<string, unknown>;
        fulfilled_quantity?: string;
        invoiced_quantity?: string;
        line_key?: string;
        line_number?: number;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        quantity?: string;
        tax_amount?: string;
        tax_code?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      sales_order_id: string;
      source_system?: string;
      status?: "draft" | "open" | "closed" | "void";
      total_amount: string;
      updated_at?: string;
    };
    SalesOrderUpdateInput: {
      currency?: string;
      customer_id?: string;
      document_number?: string;
      issued_at?: string;
      metadata?: Record<string, unknown>;
      status?: "draft" | "open" | "closed" | "void";
      total_amount?: string;
    };
    SalesReceiptInput: {
      currency: string;
      customer_id?: string;
      deposit_to_account_code?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      line_items?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      location_id?: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      payment_method?: string;
      receipt_date?: string;
      register_id?: string;
      revenue_account_id?: string;
      sales_rep_id?: string;
      ship_method?: string;
      total_amount: string;
    };
    SalesReceiptRecord: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      connection_id?: string;
      created_at?: string;
      currency: string;
      customer_id?: string;
      deposit_to_account_code?: string;
      deposit_to_account_id?: string;
      dimensions?: Record<string, unknown>;
      discount_amount?: string;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      id?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      location_id?: string;
      memo?: string;
      metadata?: Record<string, unknown>;
      payment_method?: string;
      receipt_date?: string;
      register_id?: string;
      revenue_account_id?: string;
      sales_rep_id?: string;
      ship_method?: string;
      source_id: string;
      source_system: string;
      status: string;
      subtotal?: string;
      tax_amount?: string;
      total_amount: string;
      updated_at?: string;
    };
    SalesReceiptUpdateInput: {
      currency?: string;
      customer_id?: string;
      deposit_to_account_id?: string;
      line_items?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        class_id?: string;
        currency?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      memo?: string;
      metadata?: Record<string, unknown>;
      receipt_date?: string;
      revenue_account_id?: string;
      sales_rep_id?: string;
      ship_method?: string;
      total_amount?: string;
    };
    VendorBillInput: {
      bill_date?: string;
      currency: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      document_number?: string;
      due_date?: string;
      effective_date?: string;
      form_1099_type?: string;
      is_1099_eligible?: boolean;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        billable?: boolean;
        class_id?: string;
        currency?: string;
        customer_id?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        };
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      purchase_order_id?: string;
      total_amount: string;
      vendor_id: string;
    };
    VendorBillRecord: {
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      bill_date?: string;
      connection_id?: string;
      created_at?: string;
      currency: string;
      dimensions?: Record<string, unknown>;
      document_date?: string;
      document_number?: string;
      due_date?: string;
      effective_date?: string;
      form_1099_type?: string;
      id?: string;
      is_1099_eligible?: boolean;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        amount_includes_tax?: boolean;
        billable?: boolean;
        class_id?: string;
        currency?: string;
        customer_id?: string;
        description?: string;
        detail?: {
          account_id?: string;
          basis_amount?: string;
          class_id?: string;
          discount_amount?: string;
          discount_percent?: string;
          item_id?: string;
          location_id?: string;
          metadata?: Record<string, unknown>;
          product?: Record<string, unknown>;
          quantity?: string;
          sku?: string;
          subtotal_amount?: string;
          type: "item" | "discount" | "subtotal" | "description_only";
          unit_amount?: string;
        } | EmptyObject;
        dimensions?: Record<string, unknown>;
        discount_amount?: string;
        line_key?: string;
        line_number?: number;
        line_ref?: string;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        product?: Record<string, unknown>;
        product_id?: string;
        quantity?: string;
        sku?: string;
        tax_amount?: string;
        tax_code?: string;
        tax_details?: Array<{
          allocation_ref?: string;
          amount_includes_tax: boolean;
          fulfillment_ref?: string;
          jurisdiction_code?: string;
          jurisdiction_level?: string;
          jurisdiction_name?: string;
          metadata?: Record<string, unknown>;
          provider_detail_ref?: string;
          provider_key?: string;
          provider_tax_rate_ref?: string;
          rate?: string;
          ship_from_ref?: string;
          ship_to_ref?: string;
          tax_amount: string;
          tax_code?: string;
          tax_detail_ref: string;
          tax_name?: string;
          tax_type?: string;
          taxability_reason?: string;
          taxable_amount?: string;
        }>;
        tax_exempt_reason?: string;
        tax_rate?: string;
        tax_status?: "taxable" | "exempt" | "zero_rated" | "reverse_charge" | "not_applicable";
        taxable_amount?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      paid_date?: string;
      purchase_order_id?: string;
      source_id: string;
      source_system: string;
      status: "draft" | "pending_approval" | "approved" | "rejected" | "void" | "open" | "paid" | "unpaid" | "partially_paid" | "overdue";
      total_amount: string;
      updated_at?: string;
      vendor_id: string;
    };
    VendorBillUpdateInput: {
      bill_date?: string;
      currency?: string;
      document_date?: string;
      document_number?: string;
      due_date?: string;
      effective_date?: string;
      metadata?: Record<string, unknown>;
      total_amount?: string;
      vendor_id?: string;
    };
    VendorCreditInput: {
      credit_date: string;
      currency: string;
      description?: string;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      metadata?: Record<string, unknown>;
      total_amount: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    VendorCreditRecord: {
      amount_remaining?: string;
      application_status?: "open" | "partially_applied" | "applied";
      approval_status?: "draft" | "pending_approval" | "approved" | "rejected" | "void";
      created_at?: string;
      credit_date?: string;
      credit_id: string;
      currency: string;
      description?: string;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      lines?: Array<{
        account_code?: string;
        account_id?: string;
        amount?: string;
        bill_line_ref?: string;
        class_id?: string;
        description?: string;
        dimensions?: Record<string, unknown>;
        line_key?: string;
        line_number?: number;
        line_type?: "product" | "service" | "discount" | "tax" | "shipping" | "subtotal" | "description_only";
        location_id?: string;
        metadata?: Record<string, unknown>;
        quantity?: string;
        reason_code?: string;
        tax_amount?: string;
        tax_code?: string;
        unit_amount?: string;
      }>;
      metadata?: Record<string, unknown>;
      source_system?: string;
      total_amount: string;
      updated_at?: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    VendorCreditUpdateInput: {
      credit_date?: string;
      currency?: string;
      description?: string;
      document_date?: string;
      document_number?: string;
      effective_date?: string;
      metadata?: Record<string, unknown>;
      total_amount?: string;
      vendor_id?: string;
      vendor_name?: string;
    };
    VendorInput: {
      accounts_payable_account_id?: string;
      address?: Record<string, unknown>;
      category_ids?: Array<string>;
      company_name?: string;
      currency?: string;
      default_expense_account_id?: string;
      email?: string;
      metadata?: Record<string, unknown>;
      name: string;
      phone?: string;
      tax_ids?: Array<Record<string, unknown>>;
    };
    VendorRecord: {
      accounts_payable_account_id: string | null;
      address: string | null;
      category_ids: string | null;
      company_name: string | null;
      created_at: string;
      currency: string | null;
      default_expense_account_id: string | null;
      email: string | null;
      metadata: string | null;
      name: string;
      phone: string | null;
      tax_ids: null;
      updated_at: string;
      vendor_id: string;
    };
    VendorUpdateInput: {
      accounts_payable_account_id?: string;
      address?: Record<string, unknown>;
      category_ids?: Array<string>;
      company_name?: string;
      currency?: string;
      default_expense_account_id?: string;
      email?: string;
      metadata?: Record<string, unknown>;
      name?: string;
      phone?: string;
    };
  };
}

export type ComponentSchemas = Components["schemas"];

export interface OperationMap {
  applyInvoiceDeposit: {
    method: "POST";
    path: "/v1/bank/transactions/{id}/apply_payment";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: {
      amount: string;
      bank_account_id: string;
      currency: "USD";
      customer_id: string;
      deposit_to_account_id: string;
      expected_invoice_updated_at: string;
      invoice_id: string;
      posted_at: string;
    };
    response: {
      data: {
        amount: string;
        bank_transaction_id: string;
        currency: string;
        invoice_id: string;
      };
      id: string;
      object: "bank_invoice_payment";
    };
  };

  approveCreditMemo: {
    method: "POST";
    path: "/v1/credit_memos/{id}/approve";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["CreditMemoRecord"];
      id: string;
      object: "credit_memo";
    };
  };

  approveExpense: {
    method: "POST";
    path: "/v1/expenses/{id}/approve";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["ExpenseRecord"];
      id: string;
      object: "expense";
    };
  };

  approveInvoice: {
    method: "POST";
    path: "/v1/invoices/{id}/approve";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      expected_revision?: string;
    } | undefined;
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  approveSalesReceipt: {
    method: "POST";
    path: "/v1/sales_receipts/{id}/approve";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["SalesReceiptRecord"];
      id: string;
      object: "sales_receipt";
    };
  };

  approveVendorBill: {
    method: "POST";
    path: "/v1/vendor_bills/{id}/approve";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["VendorBillRecord"];
      id: string;
      object: "vendor_bill";
    };
  };

  batchCategorizeBankTransactions: {
    method: "POST";
    path: "/v1/bank/transactions/batch";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      transactions: Array<{
        action?: "categorize" | "exclude";
        category?: string;
        customer_id?: string;
        exclude_reason?: string;
        expense_account_id?: string;
        id: string;
        revenue_account_id?: string;
        transaction_type?: "expense" | "deposit" | "transfer_in" | "transfer_out" | "bank_fee" | "refund" | "credit_card_charge" | "credit_card_payment" | "credit_card_credit" | "invoice_payment" | "bill_payment" | "other";
        transfer_account_id?: string;
        vendor_id?: string;
      }>;
    };
    response: {
      data: {
        failed: number;
        processed: number;
        results: Array<{
          id?: string | null;
          reason?: string | null;
          status: "success" | "error";
        }>;
        succeeded: number;
      };
      object: "batch_result";
    };
  };

  bulkCreateAccounts: {
    method: "POST";
    path: "/v1/accounts/bulk";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      accounts: NonEmptyArray<ComponentSchemas["AccountInput"]>;
    };
    response: {
      data: {
        failed: number;
        processed: number;
        results: Array<{
          account?: {
            data: ComponentSchemas["AccountRecord"];
            id: string;
            object: "account";
          };
          index: number;
          reason?: Record<string, unknown>;
          status: "success" | "error";
        }>;
        succeeded: number;
      };
      object: "bulk_result";
    };
  };

  categorizeBankTransaction: {
    method: "POST";
    path: "/v1/bank/transactions/{id}/categorize";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      category?: string;
      customer_id?: string;
      expense_account_id?: string;
      revenue_account_id?: string;
      transaction_type?: "expense" | "deposit" | "transfer_in" | "transfer_out" | "bank_fee" | "refund" | "credit_card_charge" | "credit_card_payment" | "credit_card_credit" | "invoice_payment" | "bill_payment" | "other";
      transfer_account_id?: string;
      vendor_id?: string;
    };
    response: {
      data: ComponentSchemas["BankTransactionRecord"];
      id: string;
      object: "bank_transaction";
    };
  };

  changeProposalBatch: {
    method: "POST";
    path: "/v1/proposal_batches/{id}/changes";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: {
      changes: NonEmptyArray<ComponentSchemas["ProposalBatchChange"]>;
      revision: number;
    };
    response: ComponentSchemas["ProposalBatch"];
  };

  /** @deprecated */
  confirmInvoice: {
    method: "POST";
    path: "/v1/invoices/{id}/confirm";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  confirmJournalEntry: {
    method: "POST";
    path: "/v1/journal_entries/{id}/confirm";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: {
      period_unlock_password?: string;
    } | undefined;
    response: {
      data: ComponentSchemas["JournalEntryRecord"];
      id: string;
      object: "journal_entry";
    };
  };

  confirmPayment: {
    method: "POST";
    path: "/v1/payments/{id}/confirm";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["PaymentRecord"];
      id: string;
      object: "payment";
    };
  };

  createAccount: {
    method: "POST";
    path: "/v1/accounts";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["AccountInput"];
    response: {
      data: ComponentSchemas["AccountRecord"];
      id: string;
      object: "account";
    };
  };

  createAttachment: {
    method: "POST";
    path: "/v1/attachments";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      base64_content: string;
      content_type: string;
      description?: string;
      filename: string;
      kind?: string;
      record_id: string;
      record_type: string;
      source?: string;
      title?: string;
    };
    response: {
      data: {
        attachment_id: string;
        byte_size: number | null;
        content_type: string | null;
        filename: string;
        inserted_at: string | null;
        kind: "receipt" | "attachment" | "generated";
        storage_path: string;
        uploaded_by: string | null;
      };
      id: string;
      object: "attachment";
    };
  };

  createBankTransfer: {
    method: "POST";
    path: "/v1/bank_transfers";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["BankTransferInput"];
    response: {
      data: ComponentSchemas["BankTransferRecord"];
      id: string;
      object: "bank_transfer";
    };
  };

  createBillPayment: {
    method: "POST";
    path: "/v1/bill_payments";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["BillPaymentInput"];
    response: {
      data: ComponentSchemas["BillPaymentRecord"];
      id: string;
      object: "bill_payment";
    };
  };

  createCreditMemo: {
    method: "POST";
    path: "/v1/credit_memos";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["CreditMemoInput"];
    response: {
      data: ComponentSchemas["CreditMemoRecord"];
      id: string;
      object: "credit_memo";
    };
  };

  createCustomer: {
    method: "POST";
    path: "/v1/customers";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["CustomerInput"];
    response: {
      data: ComponentSchemas["CustomerRecord"];
      id: string;
      object: "customer";
    };
  };

  createDeposit: {
    method: "POST";
    path: "/v1/deposits";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["DepositInput"];
    response: {
      data: ComponentSchemas["DepositRecord"];
      id: string;
      object: "deposit";
    };
  };

  createExpense: {
    method: "POST";
    path: "/v1/expenses";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["ExpenseInput"];
    response: {
      data: ComponentSchemas["ExpenseRecord"];
      id: string;
      object: "expense";
    };
  };

  createInvoice: {
    method: "POST";
    path: "/v1/invoices";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["InvoiceInput"];
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  createItem: {
    method: "POST";
    path: "/v1/items";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["ItemInput"];
    response: {
      data: ComponentSchemas["ItemRecord"];
      id: string;
      object: "item";
    };
  };

  createJournalEntry: {
    method: "POST";
    path: "/v1/journal_entries";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: ComponentSchemas["JournalEntryInput"];
    response: {
      data: ComponentSchemas["JournalEntryRecord"];
      id: string;
      object: "journal_entry";
    };
  };

  createOperatorSession: {
    method: "POST";
    path: "/v1/operator/session";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    body: {
      code?: string;
      email: string;
      password: string;
      tenant_id: string;
    };
    response: {
      data: {
        expires_at: string;
        tenant_id: string;
        token: string;
        user_id: string;
      };
      object: "operator_session";
    };
  };

  createPayment: {
    method: "POST";
    path: "/v1/payments";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["PaymentInput"];
    response: {
      data: ComponentSchemas["PaymentRecord"];
      id: string;
      object: "payment";
    };
  };

  createProposal: {
    method: "POST";
    path: "/v1/proposals";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: ComponentSchemas["ProposalInput"];
    response: {
      data: ComponentSchemas["ProposalRecord"];
      id: string;
      object: "proposal";
    };
  };

  createProposalBatch: {
    method: "POST";
    path: "/v1/proposal_batches";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: {
      title: string;
    };
    response: ComponentSchemas["ProposalBatch"];
  };

  createPurchaseOrder: {
    method: "POST";
    path: "/v1/purchase_orders";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["PurchaseOrderInput"];
    response: {
      data: ComponentSchemas["PurchaseOrderRecord"];
      id: string;
      object: "purchase_order";
    };
  };

  createQuote: {
    method: "POST";
    path: "/v1/quotes";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["QuoteInput"];
    response: {
      data: ComponentSchemas["QuoteRecord"];
      id: string;
      object: "quote";
    };
  };

  createRecurringTemplate: {
    method: "POST";
    path: "/v1/recurring_templates";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      day_of_month?: number;
      day_of_week?: string;
      document_payload: Record<string, unknown>;
      end_date?: string;
      end_type?: "never" | "on_date" | "after_count";
      entity_type: "invoice" | "vendor_bill";
      frequency?: "daily" | "weekly" | "monthly" | "yearly";
      max_occurrences?: number;
      mode?: "scheduled" | "reminder";
      month?: string;
      name: string;
      schedule?: string;
      start_date?: string;
      time_of_day?: string;
    };
    response: {
      data: {
        active: boolean;
        created_at: string | null;
        end_date: string | null;
        end_type: "never" | "on_date" | "after_count";
        entity_type: "invoice" | "vendor_bill";
        id: string;
        last_run_at: string | null;
        max_occurrences: number | null;
        mode: "scheduled" | "reminder";
        name: string;
        next_run_at: string | null;
        occurrence_count: number;
        payload: Record<string, unknown>;
        schedule: string;
        schedule_label: string;
        start_date: string | null;
        updated_at: string | null;
      };
      id: string;
      object: "recurring_template";
    };
  };

  createRefundReceipt: {
    method: "POST";
    path: "/v1/refund_receipts";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["RefundReceiptInput"];
    response: {
      data: ComponentSchemas["RefundReceiptRecord"];
      id: string;
      object: "refund_receipt";
    };
  };

  createSalesOrder: {
    method: "POST";
    path: "/v1/sales_orders";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["SalesOrderInput"];
    response: {
      data: ComponentSchemas["SalesOrderRecord"];
      id: string;
      object: "sales_order";
    };
  };

  createSalesReceipt: {
    method: "POST";
    path: "/v1/sales_receipts";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["SalesReceiptInput"];
    response: {
      data: ComponentSchemas["SalesReceiptRecord"];
      id: string;
      object: "sales_receipt";
    };
  };

  createVendor: {
    method: "POST";
    path: "/v1/vendors";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["VendorInput"];
    response: {
      data: ComponentSchemas["VendorRecord"];
      id: string;
      object: "vendor";
    };
  };

  createVendorBill: {
    method: "POST";
    path: "/v1/vendor_bills";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["VendorBillInput"];
    response: {
      data: ComponentSchemas["VendorBillRecord"];
      id: string;
      object: "vendor_bill";
    };
  };

  createVendorCredit: {
    method: "POST";
    path: "/v1/vendor_credits";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["VendorCreditInput"];
    response: {
      data: ComponentSchemas["VendorCreditRecord"];
      id: string;
      object: "vendor_credit";
    };
  };

  createWebhookEndpoint: {
    method: "POST";
    path: "/v1/webhook_endpoints";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      description?: string | null;
      event_types: Array<string>;
      url: string;
    };
    response: {
      data: {
        created_at: string;
        description: string | null;
        event_types: Array<string>;
        last_failure_at: string | null;
        last_success_at: string | null;
        secret: string;
        secret_prefix: string;
        status: string;
        updated_at: string;
        url: string;
      };
      id: string;
      object: "webhook_endpoint";
    };
  };

  deleteAttachment: {
    method: "DELETE";
    path: "/v1/attachments/{id}";
    pathParams: {
      id: string;
    };
    query: {
      record_type: string;
      record_id: string;
    };
    body: never;
    response: {
      deleted: boolean;
      id: string;
      object: "attachment";
    };
  };

  deleteBankTransfer: {
    method: "DELETE";
    path: "/v1/bank_transfers/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteBillPayment: {
    method: "DELETE";
    path: "/v1/bill_payments/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      deleted: true;
      deletion_mode: "tombstoned";
      id: string;
      object: "bill_payment";
    };
  };

  deleteCreditMemo: {
    method: "DELETE";
    path: "/v1/credit_memos/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteCustomer: {
    method: "DELETE";
    path: "/v1/customers/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteDeposit: {
    method: "DELETE";
    path: "/v1/deposits/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteExpense: {
    method: "DELETE";
    path: "/v1/expenses/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteInvoice: {
    method: "DELETE";
    path: "/v1/invoices/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      deleted: true;
      id: string;
      object: "invoice";
      tombstoned: true;
    };
  };

  deleteItem: {
    method: "DELETE";
    path: "/v1/items/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteJournalEntry: {
    method: "DELETE";
    path: "/v1/journal_entries/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteOperatorSession: {
    method: "DELETE";
    path: "/v1/operator/session";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    body: never;
    response: {
      data: {
        revoked: true;
      };
      object: "operator_session";
    };
  };

  deletePurchaseOrder: {
    method: "DELETE";
    path: "/v1/purchase_orders/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteQuote: {
    method: "DELETE";
    path: "/v1/quotes/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteRefundReceipt: {
    method: "DELETE";
    path: "/v1/refund_receipts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteSalesOrder: {
    method: "DELETE";
    path: "/v1/sales_orders/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteSalesReceipt: {
    method: "DELETE";
    path: "/v1/sales_receipts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteVendor: {
    method: "DELETE";
    path: "/v1/vendors/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteVendorBill: {
    method: "DELETE";
    path: "/v1/vendor_bills/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteVendorCredit: {
    method: "DELETE";
    path: "/v1/vendor_credits/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: ComponentSchemas["DeletedEnvelope"];
  };

  deleteWebhookEndpoint: {
    method: "DELETE";
    path: "/v1/webhook_endpoints/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      deleted: boolean;
      id: string;
      object: "webhook_endpoint";
    };
  };

  downloadAttachment: {
    method: "GET";
    path: "/v1/attachments/{id}/download";
    pathParams: {
      id: string;
    };
    query: {
      record_type: string;
      record_id: string;
    };
    body: never;
    response: ArrayBuffer;
  };

  executeProposalBatch: {
    method: "POST";
    path: "/v1/proposal_batches/{id}/execute";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: {
      fingerprint: string;
      ids: NonEmptyArray<string>;
      revision: number;
    };
    response: ComponentSchemas["ProposalBatch"];
  };

  exportBalanceSheet: {
    method: "POST";
    path: "/v1/reports/balance_sheet/export";
    pathParams: Record<string, never>;
    query: {
      as_of_date: string;
      comparative_as_of_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      download_url: string;
      format?: string;
      id: string;
      object: "export";
      report_type: string;
    };
  };

  exportBalanceSheetPdf: {
    method: "POST";
    path: "/v1/reports/balance_sheet/export_pdf";
    pathParams: Record<string, never>;
    query: {
      as_of_date: string;
      comparative_as_of_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      download_url: string;
      format?: string;
      id: string;
      object: "export";
      report_type: string;
    };
  };

  exportCashFlow: {
    method: "POST";
    path: "/v1/reports/cash_flow/export";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      comparative_start_date?: string;
      comparative_end_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      download_url: string;
      format?: string;
      id: string;
      object: "export";
      report_type: string;
    };
  };

  exportCashFlowPdf: {
    method: "POST";
    path: "/v1/reports/cash_flow/export_pdf";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      comparative_start_date?: string;
      comparative_end_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      download_url: string;
      format?: string;
      id: string;
      object: "export";
      report_type: string;
    };
  };

  exportDataset: {
    method: "POST";
    path: "/v1/datasets/{id}/export";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: {
        dataset_id: string;
        dataset_name: string;
        download_url: string;
        row_count: number;
      };
      id: string;
      object: "export";
    };
  };

  exportIncomeStatement: {
    method: "POST";
    path: "/v1/reports/income_statement/export";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      comparative_start_date?: string;
      comparative_end_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      download_url: string;
      format?: string;
      id: string;
      object: "export";
      report_type: string;
    };
  };

  exportIncomeStatementPdf: {
    method: "POST";
    path: "/v1/reports/income_statement/export_pdf";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      comparative_start_date?: string;
      comparative_end_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      download_url: string;
      format?: string;
      id: string;
      object: "export";
      report_type: string;
    };
  };

  exportTrialBalance: {
    method: "POST";
    path: "/v1/reports/trial_balance/export";
    pathParams: Record<string, never>;
    query: {
      as_of_date: string;
      comparative_as_of_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      download_url: string;
      format?: string;
      id: string;
      object: "export";
      report_type: string;
    };
  };

  getAccess: {
    method: "GET";
    path: "/v1/access";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    body: never;
    response: {
      capabilities: {
        activity: boolean;
        finance_read: boolean;
        report_read: boolean;
        submit_proposals: boolean;
        summary_reports: boolean;
      };
      functional_currency?: string;
      invoice_approval_required?: boolean;
      object: "access";
      profile: "legacy" | "private_agent" | "detailed_agent" | "submission" | "operator";
      schema_version: 1;
    };
  };

  getAccount: {
    method: "GET";
    path: "/v1/accounts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: {
        account_type: "asset" | "liability" | "equity" | "revenue" | "expense";
        balance: string | null;
        code: string | null;
        description: string | null;
        is_active: boolean;
        name: string;
        normal_balance: "debit" | "credit";
      };
      id: string;
      object: "account";
    };
  };

  getAttachment: {
    method: "GET";
    path: "/v1/attachments/{id}";
    pathParams: {
      id: string;
    };
    query: {
      record_type: string;
      record_id: string;
      include_content?: boolean;
    };
    body: never;
    response: {
      data: {
        attachment_id: string;
        base64_content?: string;
        byte_size: number | null;
        content_type: string | null;
        filename: string;
        inserted_at: string | null;
        kind: "receipt" | "attachment" | "generated";
        storage_path: string;
        uploaded_by: string | null;
      };
      id: string;
      object: "attachment";
    };
  };

  getBalanceSheet: {
    method: "GET";
    path: "/v1/reports/balance_sheet";
    pathParams: Record<string, never>;
    query: {
      as_of_date: string;
      comparative_as_of_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    body: never;
    response: {
      accounting_method: "accrual";
      as_of_date: string;
      asset_sections: Record<string, {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      }>;
      balanced: boolean;
      comparison?: {
        accounting_method: "accrual";
        as_of_date: string;
        asset_sections: Record<string, {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        }>;
        balanced: boolean;
        dimensions?: Record<string, string>;
        equity_sections: Record<string, {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        }>;
        functional_currency: string;
        liability_sections: Record<string, {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        }>;
        object: "report";
        report_type: "balance_sheet";
        tenant_id: string;
        total_assets: string;
        total_equity: string;
        total_liabilities: string;
      };
      dimensions?: Record<string, string>;
      equity_sections: Record<string, {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      }>;
      functional_currency: string;
      liability_sections: Record<string, {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      }>;
      object: "report";
      report_type: "balance_sheet";
      tenant_id: string;
      total_assets: string;
      total_equity: string;
      total_liabilities: string;
    };
  };

  getBalanceSheetSummary: {
    method: "GET";
    path: "/v1/summary/reports/balance_sheet";
    pathParams: Record<string, never>;
    query: {
      as_of_date: string;
      method?: "accrual";
    };
    body: never;
    response: {
      accounting_method: "accrual";
      as_of_date: string;
      functional_currency: string;
      metrics: {
        balanced: boolean;
        total_assets: string;
        total_equity: string;
        total_liabilities: string;
      };
      object: "report_summary";
      report_type: "balance_sheet";
    };
  };

  getBankAccount: {
    method: "GET";
    path: "/v1/bank/accounts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: {
        account_type: "checking" | "savings" | "credit_card" | "money_market" | "other";
        available_balance: string | null;
        balance_as_of: string | null;
        bank_account_id: string;
        created_at: string;
        currency: string;
        current_balance: string | null;
        gl_account_code: string | null;
        gl_account_id: string | null;
        institution_name: string;
        last_import_at: string | null;
        last_transaction_date: string | null;
        mask: string | null;
        name: string;
        pending_transactions: number;
        status: "active" | "inactive" | "closed";
        total_transactions: number;
      };
      id: string;
      object: "bank_account";
    };
  };

  getBankTransaction: {
    method: "GET";
    path: "/v1/bank/transactions/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["BankTransactionRecord"];
      id: string;
      object: "bank_transaction";
    };
  };

  getBankTransfer: {
    method: "GET";
    path: "/v1/bank_transfers/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["BankTransferRecord"];
      id: string;
      object: "bank_transfer";
    };
  };

  getBillPayment: {
    method: "GET";
    path: "/v1/bill_payments/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["BillPaymentRecord"];
      id: string;
      object: "bill_payment";
    };
  };

  getBook: {
    method: "GET";
    path: "/v1/book";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    body: never;
    response: {
      data: {
        capabilities: Array<string>;
        functional_currency: string;
        invoice_approval_required: boolean;
        name: string;
        scopes: Array<string>;
      };
      id: string;
      object: "book";
    };
  };

  getCashFlow: {
    method: "GET";
    path: "/v1/reports/cash_flow";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      comparative_start_date?: string;
      comparative_end_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    body: never;
    response: {
      accounting_method: "accrual";
      actual_change_in_cash: string;
      beginning_cash: string;
      comparison?: {
        accounting_method: "accrual";
        actual_change_in_cash: string;
        beginning_cash: string;
        dimensions?: Record<string, string>;
        end_date: string;
        ending_cash: string;
        financing: {
          rows: Array<{
            account_code: string | null;
            account_id: string;
            account_name: string | null;
            account_sub_type: string | null;
            account_type: string | null;
            amount: string;
            closing_balance: string;
            delta: string;
            opening_balance: string;
            section: string;
          }>;
          total: string;
        };
        functional_currency: string;
        investing: {
          rows: Array<{
            account_code: string | null;
            account_id: string;
            account_name: string | null;
            account_sub_type: string | null;
            account_type: string | null;
            amount: string;
            closing_balance: string;
            delta: string;
            opening_balance: string;
            section: string;
          }>;
          total: string;
        };
        net_change_in_cash: string;
        net_income: string;
        object: "report";
        operating: {
          adjustments: Array<{
            account_code: string | null;
            account_id: string;
            account_name: string | null;
            account_sub_type: string | null;
            account_type: string | null;
            amount: string;
            closing_balance: string;
            delta: string;
            opening_balance: string;
            section: string;
          }>;
          total: string;
          working_capital: Array<{
            account_code: string | null;
            account_id: string;
            account_name: string | null;
            account_sub_type: string | null;
            account_type: string | null;
            amount: string;
            closing_balance: string;
            delta: string;
            opening_balance: string;
            section: string;
          }>;
        };
        reconciled: boolean;
        reconciliation_difference: string;
        report_type: "cash_flow";
        start_date: string;
        tenant_id: string;
      };
      dimensions?: Record<string, string>;
      end_date: string;
      ending_cash: string;
      financing: {
        rows: Array<{
          account_code: string | null;
          account_id: string;
          account_name: string | null;
          account_sub_type: string | null;
          account_type: string | null;
          amount: string;
          closing_balance: string;
          delta: string;
          opening_balance: string;
          section: string;
        }>;
        total: string;
      };
      functional_currency: string;
      investing: {
        rows: Array<{
          account_code: string | null;
          account_id: string;
          account_name: string | null;
          account_sub_type: string | null;
          account_type: string | null;
          amount: string;
          closing_balance: string;
          delta: string;
          opening_balance: string;
          section: string;
        }>;
        total: string;
      };
      net_change_in_cash: string;
      net_income: string;
      object: "report";
      operating: {
        adjustments: Array<{
          account_code: string | null;
          account_id: string;
          account_name: string | null;
          account_sub_type: string | null;
          account_type: string | null;
          amount: string;
          closing_balance: string;
          delta: string;
          opening_balance: string;
          section: string;
        }>;
        total: string;
        working_capital: Array<{
          account_code: string | null;
          account_id: string;
          account_name: string | null;
          account_sub_type: string | null;
          account_type: string | null;
          amount: string;
          closing_balance: string;
          delta: string;
          opening_balance: string;
          section: string;
        }>;
      };
      reconciled: boolean;
      reconciliation_difference: string;
      report_type: "cash_flow";
      start_date: string;
      tenant_id: string;
    };
  };

  getCashFlowSummary: {
    method: "GET";
    path: "/v1/summary/reports/cash_flow";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      method?: "accrual";
    };
    body: never;
    response: {
      accounting_method: "accrual";
      end_date: string;
      functional_currency: string;
      metrics: {
        actual_change_in_cash: string;
        beginning_cash: string;
        ending_cash: string;
        financing: string;
        investing: string;
        net_change_in_cash: string;
        net_income: string;
        operating: string;
        reconciled: boolean;
        reconciliation_difference: string;
      };
      object: "report_summary";
      report_type: "cash_flow";
      start_date: string;
    };
  };

  getCreditMemo: {
    method: "GET";
    path: "/v1/credit_memos/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["CreditMemoRecord"];
      id: string;
      object: "credit_memo";
    };
  };

  getCustomer: {
    method: "GET";
    path: "/v1/customers/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["CustomerRecord"];
      id: string;
      object: "customer";
    };
  };

  getDataset: {
    method: "GET";
    path: "/v1/datasets/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: {
        columns: Array<string>;
        created_at: string;
        description: string | null;
        filters: Record<string, unknown>;
        is_default: boolean;
        json_schema: Record<string, unknown>;
        name: string;
        schema_version: string;
        scope: string;
        sort: {
          by?: string;
          order?: string;
        };
        temporal_params: Record<string, unknown>;
        updated_at: string;
      };
      id: string;
      object: "dataset";
    };
  };

  getDeposit: {
    method: "GET";
    path: "/v1/deposits/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["DepositRecord"];
      id: string;
      object: "deposit";
    };
  };

  getExpense: {
    method: "GET";
    path: "/v1/expenses/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["ExpenseRecord"];
      id: string;
      object: "expense";
    };
  };

  getIncomeStatement: {
    method: "GET";
    path: "/v1/reports/income_statement";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      comparative_start_date?: string;
      comparative_end_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    body: never;
    response: {
      accounting_method: "accrual";
      cogs: {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      };
      comparison?: {
        accounting_method: "accrual";
        cogs: {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        };
        dimensions?: Record<string, string>;
        end_date: string;
        expenses: {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        };
        functional_currency: string;
        gross_profit: string;
        income: {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        };
        net_income: string;
        net_operating_income: string;
        net_other_income: string;
        object: "report";
        other_expenses: {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        };
        other_income: {
          rows: Array<ComponentSchemas["ReportRow"]>;
          total: string;
        };
        report_type: "income_statement";
        start_date: string;
        tenant_id: string;
      };
      dimensions?: Record<string, string>;
      end_date: string;
      expenses: {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      };
      functional_currency: string;
      gross_profit: string;
      income: {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      };
      net_income: string;
      net_operating_income: string;
      net_other_income: string;
      object: "report";
      other_expenses: {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      };
      other_income: {
        rows: Array<ComponentSchemas["ReportRow"]>;
        total: string;
      };
      report_type: "income_statement";
      start_date: string;
      tenant_id: string;
    };
  };

  getIncomeStatementSummary: {
    method: "GET";
    path: "/v1/summary/reports/income_statement";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      method?: "accrual";
    };
    body: never;
    response: {
      accounting_method: "accrual";
      end_date: string;
      functional_currency: string;
      metrics: {
        cogs: string;
        expenses: string;
        gross_profit: string;
        income: string;
        net_income: string;
        net_operating_income: string;
        net_other_income: string;
        other_expenses: string;
        other_income: string;
      };
      object: "report_summary";
      report_type: "income_statement";
      start_date: string;
    };
  };

  getInvoice: {
    method: "GET";
    path: "/v1/invoices/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["InvoiceRecord"] & ({
        approval_revision: string;
      });
      id: string;
      object: "invoice";
    };
  };

  getInvoiceSettlement: {
    method: "GET";
    path: "/v1/invoices/{id}/settlement";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: {
        amount_paid: string;
        approval_status: string;
        balance_due: string;
        currency: string;
        customer_id: string | null;
        document_number: string | null;
        payment_status: string | null;
        total_amount: string;
        updated_at: string;
      };
      id: string;
      object: "invoice_settlement";
    };
  };

  getItem: {
    method: "GET";
    path: "/v1/items/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["ItemRecord"];
      id: string;
      object: "item";
    };
  };

  getJournalEntry: {
    method: "GET";
    path: "/v1/journal_entries/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["JournalEntryRecord"];
      id: string;
      object: "journal_entry";
    };
  };

  getPayment: {
    method: "GET";
    path: "/v1/payments/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["PaymentRecord"];
      id: string;
      object: "payment";
    };
  };

  getProposal: {
    method: "GET";
    path: "/v1/proposals/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["ProposalRecord"];
      id: string;
      object: "proposal";
    };
  };

  getProposalBatch: {
    method: "GET";
    path: "/v1/proposal_batches/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: ComponentSchemas["ProposalBatch"];
  };

  getProposalBatchEvidence: {
    method: "GET";
    path: "/v1/proposal_batches/{id}/evidence/{item_id}";
    pathParams: {
      id: string;
      item_id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      base64_content: string;
      content_type: string;
      filename: string;
      sha256: string;
    };
  };

  getPurchaseOrder: {
    method: "GET";
    path: "/v1/purchase_orders/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["PurchaseOrderRecord"];
      id: string;
      object: "purchase_order";
    };
  };

  getQuote: {
    method: "GET";
    path: "/v1/quotes/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["QuoteRecord"];
      id: string;
      object: "quote";
    };
  };

  getRefundReceipt: {
    method: "GET";
    path: "/v1/refund_receipts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["RefundReceiptRecord"];
      id: string;
      object: "refund_receipt";
    };
  };

  getSalesOrder: {
    method: "GET";
    path: "/v1/sales_orders/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["SalesOrderRecord"];
      id: string;
      object: "sales_order";
    };
  };

  getSalesReceipt: {
    method: "GET";
    path: "/v1/sales_receipts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["SalesReceiptRecord"];
      id: string;
      object: "sales_receipt";
    };
  };

  getTrialBalance: {
    method: "GET";
    path: "/v1/reports/trial_balance";
    pathParams: Record<string, never>;
    query: {
      as_of_date: string;
      comparative_as_of_date?: string;
      method?: "accrual";
      dimensions?: Record<string, string>;
    };
    body: never;
    response: {
      as_of_date: string;
      balanced: boolean;
      comparison?: {
        as_of_date: string;
        balanced: boolean;
        dimensions?: Record<string, string>;
        functional_currency: string;
        object: "report";
        report_type: "trial_balance";
        rows: Array<{
          account_code?: string | null;
          account_id: string;
          account_name: string;
          account_type: string;
          credit_total: string;
          debit_total: string;
          net_credit: string;
          net_debit: string;
        }>;
        tenant_id: string;
        totals: {
          credits: string;
          debits: string;
        };
      };
      dimensions?: Record<string, string>;
      functional_currency: string;
      object: "report";
      report_type: "trial_balance";
      rows: Array<{
        account_code?: string | null;
        account_id: string;
        account_name: string;
        account_type: string;
        credit_total: string;
        debit_total: string;
        net_credit: string;
        net_debit: string;
      }>;
      tenant_id: string;
      totals: {
        credits: string;
        debits: string;
      };
    };
  };

  getTrialBalanceSummary: {
    method: "GET";
    path: "/v1/summary/reports/trial_balance";
    pathParams: Record<string, never>;
    query: {
      as_of_date: string;
      method?: "accrual";
    };
    body: never;
    response: {
      as_of_date: string;
      functional_currency: string;
      metrics: {
        balanced: boolean;
        credits: string;
        debits: string;
      };
      object: "report_summary";
      report_type: "trial_balance";
    };
  };

  getVendor: {
    method: "GET";
    path: "/v1/vendors/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["VendorRecord"];
      id: string;
      object: "vendor";
    };
  };

  getVendorBill: {
    method: "GET";
    path: "/v1/vendor_bills/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["VendorBillRecord"];
      id: string;
      object: "vendor_bill";
    };
  };

  getVendorCredit: {
    method: "GET";
    path: "/v1/vendor_credits/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: ComponentSchemas["VendorCreditRecord"];
      id: string;
      object: "vendor_credit";
    };
  };

  listAccounts: {
    method: "GET";
    path: "/v1/accounts";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      as_of_date?: string;
      type?: "asset" | "liability" | "equity" | "revenue" | "expense";
      active?: boolean;
    };
    body: never;
    response: {
      as_of_date: string;
      data: Array<{
        data: {
          account_type: "asset" | "liability" | "equity" | "revenue" | "expense";
          balance: string | null;
          code: string | null;
          is_active: boolean;
          name: string;
          normal_balance: "debit" | "credit";
        };
        id: string;
        object: "account";
      }>;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
    };
  };

  listAttachments: {
    method: "GET";
    path: "/v1/attachments";
    pathParams: Record<string, never>;
    query: {
      record_type: string;
      record_id: string;
      limit?: number;
      page?: number;
      sort?: string;
    };
    body: never;
    response: {
      count: number;
      data: Array<{
        attachment_id: string;
        byte_size: number | null;
        content_type: string | null;
        filename: string;
        inserted_at: string | null;
        kind: "receipt" | "attachment" | "generated";
        storage_path: string;
        uploaded_by: string | null;
      } | {
        attachment_id: null;
        content_type: string | null;
        filename: string | null;
        kind: string;
        legacy: true;
        storage_path: string;
      }>;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
    };
  };

  listBankAccounts: {
    method: "GET";
    path: "/v1/bank/accounts";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: "active" | "inactive" | "closed";
      active?: boolean;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["BankAccountRecord"];
        id: string;
        object: "bank_account";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listBankSummary: {
    method: "GET";
    path: "/v1/summary/activity/bank";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      page?: number;
      limit?: number;
    };
    body: never;
    response: {
      data: Array<{
        amount: string;
        currency: string;
        date: string;
        row: number;
        status: "pending";
      }>;
      end_date: string;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
      resource: "bank";
      start_date: string;
      status: "pending";
    };
  };

  listBankTransactionMatches: {
    method: "GET";
    path: "/v1/bank/transactions/{id}/matches";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: never;
    response: {
      data: Array<{
        amount?: string | null;
        amount_difference?: string | null;
        confidence: number;
        counterparty_id?: string | null;
        counterparty_name?: string | null;
        date?: string | null;
        days_apart?: number;
        document_id: string;
        document_type: "invoice" | "vendor_bill" | "expense";
        match_key: string;
        match_reasons: Array<string>;
        object: "bank_transaction_match";
      }>;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
    };
  };

  listBankTransactions: {
    method: "GET";
    path: "/v1/bank/transactions";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      bank_account_id?: string;
      start_date?: string;
      end_date?: string;
      status?: "pending" | "posted" | "reconciled" | "excluded";
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["BankTransactionRecord"];
        id: string;
        object: "bank_transaction";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listBankTransfers: {
    method: "GET";
    path: "/v1/bank_transfers";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      start_date?: string;
      end_date?: string;
      from_account_id?: string;
      to_account_id?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["BankTransferRecord"];
        id: string;
        object: "bank_transfer";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listBillPayments: {
    method: "GET";
    path: "/v1/bill_payments";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["BillPaymentRecord"];
        id: string;
        object: "bill_payment";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listCreditMemos: {
    method: "GET";
    path: "/v1/credit_memos";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      approval_status?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["CreditMemoRecord"];
        id: string;
        object: "credit_memo";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listCustomers: {
    method: "GET";
    path: "/v1/customers";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      name?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["CustomerRecord"];
        id: string;
        object: "customer";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listDatasets: {
    method: "GET";
    path: "/v1/datasets";
    pathParams: Record<string, never>;
    query: {
      scope?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: {
          created_at: string;
          description: string | null;
          is_default: boolean;
          name: string;
          schema_version: string;
          scope: string;
          updated_at: string;
        };
        id: string;
        object: "dataset";
      }>;
      object: "list";
    };
  };

  listDeposits: {
    method: "GET";
    path: "/v1/deposits";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["DepositRecord"];
        id: string;
        object: "deposit";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listExpenses: {
    method: "GET";
    path: "/v1/expenses";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["ExpenseRecord"];
        id: string;
        object: "expense";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listInvoices: {
    method: "GET";
    path: "/v1/invoices";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      customer_id?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["InvoiceRecord"];
        id: string;
        object: "invoice";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listInvoicesSummary: {
    method: "GET";
    path: "/v1/summary/activity/invoices";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      page?: number;
      limit?: number;
    };
    body: never;
    response: {
      data: Array<{
        amount: string;
        approval_status: "draft" | "pending_approval" | "approved" | "rejected" | "void";
        currency: string;
        date: string;
        payment_status: null | "unpaid" | "partially_paid" | "paid" | "uncollectible";
        row: number;
      }>;
      end_date: string;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
      resource: "invoices";
      start_date: string;
    };
  };

  listItems: {
    method: "GET";
    path: "/v1/items";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      name?: string;
      type?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["ItemRecord"];
        id: string;
        object: "item";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listJournalEntries: {
    method: "GET";
    path: "/v1/journal_entries";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["JournalEntryRecord"];
        id: string;
        object: "journal_entry";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listJournalsSummary: {
    method: "GET";
    path: "/v1/summary/activity/journals";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      page?: number;
      limit?: number;
    };
    body: never;
    response: {
      data: Array<{
        available: false;
        credits?: never;
        date: string;
        debits?: never;
        functional_currency?: never;
        row: number;
        status: "draft" | "posted" | "pending_reversal" | "reversed" | "superseded" | "deleted";
      } | {
        available: true;
        credits: string;
        date: string;
        debits: string;
        functional_currency: string;
        row: number;
        status: "draft" | "posted" | "pending_reversal" | "reversed" | "superseded" | "deleted";
      }>;
      end_date: string;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
      resource: "journals";
      start_date: string;
    };
  };

  listPayments: {
    method: "GET";
    path: "/v1/payments";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      invoice_id?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["PaymentRecord"];
        id: string;
        object: "payment";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listPaymentsSummary: {
    method: "GET";
    path: "/v1/summary/activity/payments";
    pathParams: Record<string, never>;
    query: {
      start_date: string;
      end_date: string;
      page?: number;
      limit?: number;
    };
    body: never;
    response: {
      data: Array<{
        amount: string;
        currency: string;
        date: string;
        row: number;
        status: "pending" | "completed" | "failed" | "refunded" | "void";
      }>;
      end_date: string;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
      resource: "payments";
      start_date: string;
      through_inclusive: string;
    };
  };

  listPendingBankTransactions: {
    method: "GET";
    path: "/v1/bank/transactions/pending";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      bank_account_id?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["BankTransactionRecord"];
        id: string;
        object: "bank_transaction";
      }>;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
      total_pending: number;
    };
  };

  listProposalBatchInbox: {
    method: "GET";
    path: "/v1/proposal_batches/inbox";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    body: never;
    response: {
      data: Array<ComponentSchemas["ProposalBatchItem"]>;
    };
  };

  listProposalBatches: {
    method: "GET";
    path: "/v1/proposal_batches";
    pathParams: Record<string, never>;
    query: Record<string, never>;
    body: never;
    response: {
      data: Array<ComponentSchemas["ProposalBatch"]>;
    };
  };

  listPurchaseOrders: {
    method: "GET";
    path: "/v1/purchase_orders";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      approval_status?: string;
      vendor_id?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["PurchaseOrderRecord"];
        id: string;
        object: "purchase_order";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listQuotes: {
    method: "GET";
    path: "/v1/quotes";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      approval_status?: string;
      customer_id?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["QuoteRecord"];
        id: string;
        object: "quote";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listRecurringTemplates: {
    method: "GET";
    path: "/v1/recurring_templates";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      entity_type?: string;
      active?: boolean;
    };
    body: never;
    response: {
      data: Array<{
        data: {
          active: boolean;
          created_at: string | null;
          end_date: string | null;
          end_type: "never" | "on_date" | "after_count";
          entity_type: "invoice" | "vendor_bill";
          id: string;
          last_run_at: string | null;
          max_occurrences: number | null;
          mode: "scheduled" | "reminder";
          name: string;
          next_run_at: string | null;
          occurrence_count: number;
          payload: Record<string, unknown>;
          schedule: string;
          schedule_label: string;
          start_date: string | null;
          updated_at: string | null;
        };
        id: string;
        object: "recurring_template";
      }>;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
    };
  };

  listRefundReceipts: {
    method: "GET";
    path: "/v1/refund_receipts";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      customer_id?: string;
      payment_id?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["RefundReceiptRecord"];
        id: string;
        object: "refund_receipt";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listSalesOrders: {
    method: "GET";
    path: "/v1/sales_orders";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      customer_id?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["SalesOrderRecord"];
        id: string;
        object: "sales_order";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listSalesReceipts: {
    method: "GET";
    path: "/v1/sales_receipts";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["SalesReceiptRecord"];
        id: string;
        object: "sales_receipt";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listVendorBills: {
    method: "GET";
    path: "/v1/vendor_bills";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["VendorBillRecord"];
        id: string;
        object: "vendor_bill";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listVendorCredits: {
    method: "GET";
    path: "/v1/vendor_credits";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      status?: string;
      approval_status?: string;
      application_status?: string;
      vendor_id?: string;
      start_date?: string;
      end_date?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["VendorCreditRecord"];
        id: string;
        object: "vendor_credit";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listVendors: {
    method: "GET";
    path: "/v1/vendors";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
      name?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: ComponentSchemas["VendorRecord"];
        id: string;
        object: "vendor";
      }>;
      object: "list";
      pagination: ComponentSchemas["Pagination"];
    };
  };

  listWebhookEndpoints: {
    method: "GET";
    path: "/v1/webhook_endpoints";
    pathParams: Record<string, never>;
    query: {
      limit?: number;
      page?: number;
      sort?: string;
    };
    body: never;
    response: {
      data: Array<{
        data: {
          created_at: string;
          description: string | null;
          event_types: Array<string>;
          last_failure_at: string | null;
          last_success_at: string | null;
          secret_prefix: string;
          status: string;
          updated_at: string;
          url: string;
        };
        id: string;
        object: "webhook_endpoint";
      }>;
      object: "list";
      pagination: {
        has_more: boolean;
        limit: number;
        page: number;
        total_count: number;
      };
    };
  };

  markPaidInvoice: {
    method: "POST";
    path: "/v1/invoices/{id}/mark_paid";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  postInvoiceDraft: {
    method: "POST";
    path: "/v1/invoices/{id}/post";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: {
      expected_updated_at: string;
    };
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  previewProposalBatch: {
    method: "POST";
    path: "/v1/proposal_batches/{id}/preview";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: {
      ids: NonEmptyArray<string>;
      revision: number;
    };
    response: ComponentSchemas["ProposalBatchPreview"];
  };

  queryDatasetData: {
    method: "GET";
    path: "/v1/datasets/{id}/data";
    pathParams: {
      id: string;
    };
    query: {
      format?: "json" | "csv";
      limit?: number;
      offset?: number;
    };
    body: never;
    response: {
      data: Array<Record<string, unknown>>;
      meta: {
        as_of_date?: string;
        balanced?: boolean;
        has_more: boolean;
        limit: number;
        offset: number;
        total_count: number;
      };
      object: "dataset_query";
      pagination: {
        has_more: boolean;
        limit: number;
        offset: number;
        total_count: number;
      };
    } | string;
  };

  reconcileBankTransaction: {
    method: "POST";
    path: "/v1/bank/transactions/{id}/reconcile";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["BankTransactionRecord"];
      id: string;
      object: "bank_transaction";
    };
  };

  rejectCreditMemo: {
    method: "POST";
    path: "/v1/credit_memos/{id}/reject";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["CreditMemoRecord"];
      id: string;
      object: "credit_memo";
    };
  };

  rejectExpense: {
    method: "POST";
    path: "/v1/expenses/{id}/reject";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["ExpenseRecord"];
      id: string;
      object: "expense";
    };
  };

  rejectInvoice: {
    method: "POST";
    path: "/v1/invoices/{id}/reject";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  rejectSalesReceipt: {
    method: "POST";
    path: "/v1/sales_receipts/{id}/reject";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["SalesReceiptRecord"];
      id: string;
      object: "sales_receipt";
    };
  };

  rejectVendorBill: {
    method: "POST";
    path: "/v1/vendor_bills/{id}/reject";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["VendorBillRecord"];
      id: string;
      object: "vendor_bill";
    };
  };

  submitCreditMemo: {
    method: "POST";
    path: "/v1/credit_memos/{id}/submit";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["CreditMemoRecord"];
      id: string;
      object: "credit_memo";
    };
  };

  submitExpense: {
    method: "POST";
    path: "/v1/expenses/{id}/submit";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["ExpenseRecord"];
      id: string;
      object: "expense";
    };
  };

  submitInvoice: {
    method: "POST";
    path: "/v1/invoices/{id}/submit";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  submitSalesReceipt: {
    method: "POST";
    path: "/v1/sales_receipts/{id}/submit";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["SalesReceiptRecord"];
      id: string;
      object: "sales_receipt";
    };
  };

  submitVendorBill: {
    method: "POST";
    path: "/v1/vendor_bills/{id}/submit";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["VendorBillRecord"];
      id: string;
      object: "vendor_bill";
    };
  };

  syncBankAccount: {
    method: "POST";
    path: "/v1/bank/accounts/{id}/sync";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: {
        last_import_at: string | null;
        message: string;
        status: "sync_initiated";
      };
      id: string;
      object: "bank_account_sync";
    };
  };

  unreconcileBankTransaction: {
    method: "POST";
    path: "/v1/bank/transactions/{id}/unreconcile";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["BankTransactionRecord"];
      id: string;
      object: "bank_transaction";
    };
  };

  updateAccount: {
    method: "PUT";
    path: "/v1/accounts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: ComponentSchemas["AccountUpdateInput"];
    response: {
      data: {
        account_type: "asset" | "liability" | "equity" | "revenue" | "expense";
        balance: string | null;
        code: string | null;
        description: string | null;
        is_active: boolean;
        name: string;
        normal_balance: "debit" | "credit";
      };
      id: string;
      object: "account";
    };
  };

  updateBankTransfer: {
    method: "PUT";
    path: "/v1/bank_transfers/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["BankTransferUpdateInput"];
    response: {
      data: ComponentSchemas["BankTransferRecord"];
      id: string;
      object: "bank_transfer";
    };
  };

  updateBillPayment: {
    method: "PUT";
    path: "/v1/bill_payments/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["BillPaymentUpdateInput"];
    response: {
      data: ComponentSchemas["BillPaymentRecord"];
      id: string;
      object: "bill_payment";
    };
  };

  updateCreditMemo: {
    method: "PUT";
    path: "/v1/credit_memos/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["CreditMemoUpdateInput"];
    response: {
      data: ComponentSchemas["CreditMemoRecord"];
      id: string;
      object: "credit_memo";
    };
  };

  updateCustomer: {
    method: "PUT";
    path: "/v1/customers/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: ComponentSchemas["CustomerUpdateInput"];
    response: {
      data: ComponentSchemas["CustomerRecord"];
      id: string;
      object: "customer";
    };
  };

  updateDeposit: {
    method: "PUT";
    path: "/v1/deposits/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["DepositUpdateInput"];
    response: {
      data: ComponentSchemas["DepositRecord"];
      id: string;
      object: "deposit";
    };
  };

  updateExpense: {
    method: "PUT";
    path: "/v1/expenses/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["ExpenseUpdateInput"];
    response: {
      data: ComponentSchemas["ExpenseRecord"];
      id: string;
      object: "expense";
    };
  };

  updateInvoice: {
    method: "PUT";
    path: "/v1/invoices/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["InvoiceUpdateInput"];
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  updateItem: {
    method: "PUT";
    path: "/v1/items/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: ComponentSchemas["ItemUpdateInput"];
    response: {
      data: ComponentSchemas["ItemRecord"];
      id: string;
      object: "item";
    };
  };

  updateJournalEntry: {
    method: "PUT";
    path: "/v1/journal_entries/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: ComponentSchemas["JournalEntryUpdateInput"];
    response: {
      data: ComponentSchemas["JournalEntryRecord"];
      id: string;
      object: "journal_entry";
    };
  };

  updateJournalEntryMemo: {
    method: "PATCH";
    path: "/v1/journal_entries/{id}/memo";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key": string;
    };
    body: {
      memo: string | null;
    };
    response: {
      data: ComponentSchemas["JournalEntryRecord"];
      id: string;
      object: "journal_entry";
    };
  };

  updatePurchaseOrder: {
    method: "PUT";
    path: "/v1/purchase_orders/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: ComponentSchemas["PurchaseOrderUpdateInput"];
    response: {
      data: ComponentSchemas["PurchaseOrderRecord"];
      id: string;
      object: "purchase_order";
    };
  };

  updateQuote: {
    method: "PUT";
    path: "/v1/quotes/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: ComponentSchemas["QuoteUpdateInput"];
    response: {
      data: ComponentSchemas["QuoteRecord"];
      id: string;
      object: "quote";
    };
  };

  updateRefundReceipt: {
    method: "PUT";
    path: "/v1/refund_receipts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["RefundReceiptUpdateInput"];
    response: {
      data: ComponentSchemas["RefundReceiptRecord"];
      id: string;
      object: "refund_receipt";
    };
  };

  updateSalesOrder: {
    method: "PUT";
    path: "/v1/sales_orders/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: ComponentSchemas["SalesOrderUpdateInput"];
    response: {
      data: ComponentSchemas["SalesOrderRecord"];
      id: string;
      object: "sales_order";
    };
  };

  updateSalesReceipt: {
    method: "PUT";
    path: "/v1/sales_receipts/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["SalesReceiptUpdateInput"];
    response: {
      data: ComponentSchemas["SalesReceiptRecord"];
      id: string;
      object: "sales_receipt";
    };
  };

  updateVendor: {
    method: "PUT";
    path: "/v1/vendors/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    body: ComponentSchemas["VendorUpdateInput"];
    response: {
      data: ComponentSchemas["VendorRecord"];
      id: string;
      object: "vendor";
    };
  };

  updateVendorBill: {
    method: "PUT";
    path: "/v1/vendor_bills/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["VendorBillUpdateInput"];
    response: {
      data: ComponentSchemas["VendorBillRecord"];
      id: string;
      object: "vendor_bill";
    };
  };

  updateVendorCredit: {
    method: "PUT";
    path: "/v1/vendor_credits/{id}";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: ComponentSchemas["VendorCreditUpdateInput"];
    response: {
      data: ComponentSchemas["VendorCreditRecord"];
      id: string;
      object: "vendor_credit";
    };
  };

  voidCreditMemo: {
    method: "POST";
    path: "/v1/credit_memos/{id}/void";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["CreditMemoRecord"];
      id: string;
      object: "credit_memo";
    };
  };

  voidExpense: {
    method: "POST";
    path: "/v1/expenses/{id}/void";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["ExpenseRecord"];
      id: string;
      object: "expense";
    };
  };

  voidInvoice: {
    method: "POST";
    path: "/v1/invoices/{id}/void";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["InvoiceRecord"];
      id: string;
      object: "invoice";
    };
  };

  voidSalesReceipt: {
    method: "POST";
    path: "/v1/sales_receipts/{id}/void";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["SalesReceiptRecord"];
      id: string;
      object: "sales_receipt";
    };
  };

  voidVendorBill: {
    method: "POST";
    path: "/v1/vendor_bills/{id}/void";
    pathParams: {
      id: string;
    };
    query: Record<string, never>;
    headers: {
      "Idempotency-Key"?: string;
    };
    body: never;
    response: {
      data: ComponentSchemas["VendorBillRecord"];
      id: string;
      object: "vendor_bill";
    };
  };

}

export type OperationId = keyof OperationMap;
export type OperationPathParams<K extends OperationId> = OperationMap[K]["pathParams"];
export type OperationQuery<K extends OperationId> = OperationMap[K]["query"];
export type OperationBody<K extends OperationId> = OperationMap[K]["body"];
export type OperationResponse<K extends OperationId> = OperationMap[K]["response"];

// Each canonical operation has exactly one resource method.
export const resourceOperations = {
  access: {
    get: "getAccess",
  },
  accounts: {
    bulkCreate: "bulkCreateAccounts",
    create: "createAccount",
    get: "getAccount",
    list: "listAccounts",
    update: "updateAccount",
  },
  attachments: {
    create: "createAttachment",
    delete: "deleteAttachment",
    download: "downloadAttachment",
    get: "getAttachment",
    list: "listAttachments",
  },
  bankAccounts: {
    get: "getBankAccount",
    list: "listBankAccounts",
    sync: "syncBankAccount",
  },
  bankTransactions: {
    applyPayment: "applyInvoiceDeposit",
    batchCategorize: "batchCategorizeBankTransactions",
    categorize: "categorizeBankTransaction",
    get: "getBankTransaction",
    list: "listBankTransactions",
    listMatches: "listBankTransactionMatches",
    listPending: "listPendingBankTransactions",
    reconcile: "reconcileBankTransaction",
    unreconcile: "unreconcileBankTransaction",
  },
  bankTransfers: {
    create: "createBankTransfer",
    delete: "deleteBankTransfer",
    get: "getBankTransfer",
    list: "listBankTransfers",
    update: "updateBankTransfer",
  },
  billPayments: {
    create: "createBillPayment",
    delete: "deleteBillPayment",
    get: "getBillPayment",
    list: "listBillPayments",
    update: "updateBillPayment",
  },
  book: {
    get: "getBook",
  },
  creditMemos: {
    approve: "approveCreditMemo",
    create: "createCreditMemo",
    delete: "deleteCreditMemo",
    get: "getCreditMemo",
    list: "listCreditMemos",
    reject: "rejectCreditMemo",
    submit: "submitCreditMemo",
    update: "updateCreditMemo",
    void: "voidCreditMemo",
  },
  customers: {
    create: "createCustomer",
    delete: "deleteCustomer",
    get: "getCustomer",
    list: "listCustomers",
    update: "updateCustomer",
  },
  datasets: {
    export: "exportDataset",
    get: "getDataset",
    list: "listDatasets",
    query: "queryDatasetData",
  },
  deposits: {
    create: "createDeposit",
    delete: "deleteDeposit",
    get: "getDeposit",
    list: "listDeposits",
    update: "updateDeposit",
  },
  expenses: {
    approve: "approveExpense",
    create: "createExpense",
    delete: "deleteExpense",
    get: "getExpense",
    list: "listExpenses",
    reject: "rejectExpense",
    submit: "submitExpense",
    update: "updateExpense",
    void: "voidExpense",
  },
  invoices: {
    approve: "approveInvoice",
    /** @deprecated */
    confirm: "confirmInvoice",
    create: "createInvoice",
    delete: "deleteInvoice",
    get: "getInvoice",
    getSettlement: "getInvoiceSettlement",
    list: "listInvoices",
    markPaid: "markPaidInvoice",
    postDraft: "postInvoiceDraft",
    reject: "rejectInvoice",
    submit: "submitInvoice",
    update: "updateInvoice",
    void: "voidInvoice",
  },
  items: {
    create: "createItem",
    delete: "deleteItem",
    get: "getItem",
    list: "listItems",
    update: "updateItem",
  },
  journalEntries: {
    confirm: "confirmJournalEntry",
    create: "createJournalEntry",
    delete: "deleteJournalEntry",
    get: "getJournalEntry",
    list: "listJournalEntries",
    update: "updateJournalEntry",
    updateMemo: "updateJournalEntryMemo",
  },
  operator: {
    createSession: "createOperatorSession",
    deleteSession: "deleteOperatorSession",
  },
  payments: {
    confirm: "confirmPayment",
    create: "createPayment",
    get: "getPayment",
    list: "listPayments",
  },
  proposalBatches: {
    change: "changeProposalBatch",
    create: "createProposalBatch",
    execute: "executeProposalBatch",
    get: "getProposalBatch",
    getEvidence: "getProposalBatchEvidence",
    inbox: "listProposalBatchInbox",
    list: "listProposalBatches",
    preview: "previewProposalBatch",
  },
  proposals: {
    create: "createProposal",
    get: "getProposal",
  },
  purchaseOrders: {
    create: "createPurchaseOrder",
    delete: "deletePurchaseOrder",
    get: "getPurchaseOrder",
    list: "listPurchaseOrders",
    update: "updatePurchaseOrder",
  },
  quotes: {
    create: "createQuote",
    delete: "deleteQuote",
    get: "getQuote",
    list: "listQuotes",
    update: "updateQuote",
  },
  recurringTemplates: {
    create: "createRecurringTemplate",
    list: "listRecurringTemplates",
  },
  refundReceipts: {
    create: "createRefundReceipt",
    delete: "deleteRefundReceipt",
    get: "getRefundReceipt",
    list: "listRefundReceipts",
    update: "updateRefundReceipt",
  },
  reports: {
    exportBalanceSheet: "exportBalanceSheet",
    exportBalanceSheetPdf: "exportBalanceSheetPdf",
    exportCashFlow: "exportCashFlow",
    exportCashFlowPdf: "exportCashFlowPdf",
    exportIncomeStatement: "exportIncomeStatement",
    exportIncomeStatementPdf: "exportIncomeStatementPdf",
    exportTrialBalance: "exportTrialBalance",
    getBalanceSheet: "getBalanceSheet",
    getCashFlow: "getCashFlow",
    getIncomeStatement: "getIncomeStatement",
    getTrialBalance: "getTrialBalance",
  },
  salesOrders: {
    create: "createSalesOrder",
    delete: "deleteSalesOrder",
    get: "getSalesOrder",
    list: "listSalesOrders",
    update: "updateSalesOrder",
  },
  salesReceipts: {
    approve: "approveSalesReceipt",
    create: "createSalesReceipt",
    delete: "deleteSalesReceipt",
    get: "getSalesReceipt",
    list: "listSalesReceipts",
    reject: "rejectSalesReceipt",
    submit: "submitSalesReceipt",
    update: "updateSalesReceipt",
    void: "voidSalesReceipt",
  },
  summary: {
    getBalanceSheet: "getBalanceSheetSummary",
    getCashFlow: "getCashFlowSummary",
    getIncomeStatement: "getIncomeStatementSummary",
    getTrialBalance: "getTrialBalanceSummary",
    listBank: "listBankSummary",
    listInvoices: "listInvoicesSummary",
    listJournals: "listJournalsSummary",
    listPayments: "listPaymentsSummary",
  },
  vendorBills: {
    approve: "approveVendorBill",
    create: "createVendorBill",
    delete: "deleteVendorBill",
    get: "getVendorBill",
    list: "listVendorBills",
    reject: "rejectVendorBill",
    submit: "submitVendorBill",
    update: "updateVendorBill",
    void: "voidVendorBill",
  },
  vendorCredits: {
    create: "createVendorCredit",
    delete: "deleteVendorCredit",
    get: "getVendorCredit",
    list: "listVendorCredits",
    update: "updateVendorCredit",
  },
  vendors: {
    create: "createVendor",
    delete: "deleteVendor",
    get: "getVendor",
    list: "listVendors",
    update: "updateVendor",
  },
  webhookEndpoints: {
    create: "createWebhookEndpoint",
    delete: "deleteWebhookEndpoint",
    list: "listWebhookEndpoints",
  },
} as const satisfies Record<string, Record<string, OperationId>>;

type ResourceName = keyof typeof resourceOperations;

/** @internal Resource accessors for BackfillApiClient. */
export abstract class GeneratedResources<Groups extends Record<ResourceName, unknown>> {
  protected abstract bindResource<R extends ResourceName>(name: R): Groups[R];

  get access() { return this.bindResource("access"); }
  get accounts() { return this.bindResource("accounts"); }
  get attachments() { return this.bindResource("attachments"); }
  get bankAccounts() { return this.bindResource("bankAccounts"); }
  get bankTransactions() { return this.bindResource("bankTransactions"); }
  get bankTransfers() { return this.bindResource("bankTransfers"); }
  get billPayments() { return this.bindResource("billPayments"); }
  get book() { return this.bindResource("book"); }
  get creditMemos() { return this.bindResource("creditMemos"); }
  get customers() { return this.bindResource("customers"); }
  get datasets() { return this.bindResource("datasets"); }
  get deposits() { return this.bindResource("deposits"); }
  get expenses() { return this.bindResource("expenses"); }
  get invoices() { return this.bindResource("invoices"); }
  get items() { return this.bindResource("items"); }
  get journalEntries() { return this.bindResource("journalEntries"); }
  get operator() { return this.bindResource("operator"); }
  get payments() { return this.bindResource("payments"); }
  get proposalBatches() { return this.bindResource("proposalBatches"); }
  get proposals() { return this.bindResource("proposals"); }
  get purchaseOrders() { return this.bindResource("purchaseOrders"); }
  get quotes() { return this.bindResource("quotes"); }
  get recurringTemplates() { return this.bindResource("recurringTemplates"); }
  get refundReceipts() { return this.bindResource("refundReceipts"); }
  get reports() { return this.bindResource("reports"); }
  get salesOrders() { return this.bindResource("salesOrders"); }
  get salesReceipts() { return this.bindResource("salesReceipts"); }
  get summary() { return this.bindResource("summary"); }
  get vendorBills() { return this.bindResource("vendorBills"); }
  get vendorCredits() { return this.bindResource("vendorCredits"); }
  get vendors() { return this.bindResource("vendors"); }
  get webhookEndpoints() { return this.bindResource("webhookEndpoints"); }
}

// Keep older call sites working without adding duplicate routes to operations.
export const operationAliases = {
  "listAccount": "listAccounts",
  "listBankAccount": "listBankAccounts",
  "listBankTransaction": "listBankTransactions",
  "listBankTransfer": "listBankTransfers",
  "listBillPayment": "listBillPayments",
  "listCreditMemo": "listCreditMemos",
  "listCustomer": "listCustomers",
  "listDeposit": "listDeposits",
  "listExpense": "listExpenses",
  "listInvoice": "listInvoices",
  "listItem": "listItems",
  "listJournalEntry": "listJournalEntries",
  "listPayment": "listPayments",
  "listPurchaseOrder": "listPurchaseOrders",
  "listQuote": "listQuotes",
  "listRefundReceipt": "listRefundReceipts",
  "listSalesOrder": "listSalesOrders",
  "listSalesReceipt": "listSalesReceipts",
  "listVendorBill": "listVendorBills",
  "listVendorCredit": "listVendorCredits",
  "listVendor": "listVendors",
  "mark_paidInvoice": "markPaidInvoice"
} as const satisfies Record<string, OperationId>;

export const operations = {
  applyInvoiceDeposit: { method: "POST", path: "/v1/bank/transactions/{id}/apply_payment", idempotency: "required", body: "required" },
  approveCreditMemo: { method: "POST", path: "/v1/credit_memos/{id}/approve", idempotency: "optional" },
  approveExpense: { method: "POST", path: "/v1/expenses/{id}/approve", idempotency: "optional" },
  approveInvoice: { method: "POST", path: "/v1/invoices/{id}/approve", idempotency: "optional", body: "optional" },
  approveSalesReceipt: { method: "POST", path: "/v1/sales_receipts/{id}/approve", idempotency: "optional" },
  approveVendorBill: { method: "POST", path: "/v1/vendor_bills/{id}/approve", idempotency: "optional" },
  batchCategorizeBankTransactions: { method: "POST", path: "/v1/bank/transactions/batch", idempotency: "optional", body: "required" },
  bulkCreateAccounts: { method: "POST", path: "/v1/accounts/bulk", idempotency: "optional", body: "required" },
  categorizeBankTransaction: { method: "POST", path: "/v1/bank/transactions/{id}/categorize", idempotency: "optional", body: "required" },
  changeProposalBatch: { method: "POST", path: "/v1/proposal_batches/{id}/changes", authentication: "operator", idempotency: "required", body: "required" },
  /** @deprecated */
  confirmInvoice: { method: "POST", path: "/v1/invoices/{id}/confirm", idempotency: "optional" },
  confirmJournalEntry: { method: "POST", path: "/v1/journal_entries/{id}/confirm", idempotency: "required", body: "optional" },
  confirmPayment: { method: "POST", path: "/v1/payments/{id}/confirm", idempotency: "optional" },
  createAccount: { method: "POST", path: "/v1/accounts", idempotency: "optional", body: "required" },
  createAttachment: { method: "POST", path: "/v1/attachments", idempotency: "optional", body: "required" },
  createBankTransfer: { method: "POST", path: "/v1/bank_transfers", idempotency: "optional", body: "required" },
  createBillPayment: { method: "POST", path: "/v1/bill_payments", idempotency: "optional", body: "required" },
  createCreditMemo: { method: "POST", path: "/v1/credit_memos", idempotency: "optional", body: "required" },
  createCustomer: { method: "POST", path: "/v1/customers", idempotency: "optional", body: "required" },
  createDeposit: { method: "POST", path: "/v1/deposits", idempotency: "optional", body: "required" },
  createExpense: { method: "POST", path: "/v1/expenses", idempotency: "optional", body: "required" },
  createInvoice: { method: "POST", path: "/v1/invoices", idempotency: "optional", body: "required" },
  createItem: { method: "POST", path: "/v1/items", idempotency: "optional", body: "required" },
  createJournalEntry: { method: "POST", path: "/v1/journal_entries", idempotency: "required", body: "required" },
  createOperatorSession: { method: "POST", path: "/v1/operator/session", authentication: "native", body: "required" },
  createPayment: { method: "POST", path: "/v1/payments", idempotency: "optional", body: "required" },
  createProposal: { method: "POST", path: "/v1/proposals", idempotency: "required", body: "required" },
  createProposalBatch: { method: "POST", path: "/v1/proposal_batches", authentication: "operator", idempotency: "required", body: "required" },
  createPurchaseOrder: { method: "POST", path: "/v1/purchase_orders", idempotency: "optional", body: "required" },
  createQuote: { method: "POST", path: "/v1/quotes", idempotency: "optional", body: "required" },
  createRecurringTemplate: { method: "POST", path: "/v1/recurring_templates", idempotency: "optional", body: "required" },
  createRefundReceipt: { method: "POST", path: "/v1/refund_receipts", idempotency: "optional", body: "required" },
  createSalesOrder: { method: "POST", path: "/v1/sales_orders", idempotency: "optional", body: "required" },
  createSalesReceipt: { method: "POST", path: "/v1/sales_receipts", idempotency: "optional", body: "required" },
  createVendor: { method: "POST", path: "/v1/vendors", idempotency: "optional", body: "required" },
  createVendorBill: { method: "POST", path: "/v1/vendor_bills", idempotency: "optional", body: "required" },
  createVendorCredit: { method: "POST", path: "/v1/vendor_credits", idempotency: "optional", body: "required" },
  createWebhookEndpoint: { method: "POST", path: "/v1/webhook_endpoints", idempotency: "optional", body: "required" },
  deleteAttachment: { method: "DELETE", path: "/v1/attachments/{id}", query: "required" },
  deleteBankTransfer: { method: "DELETE", path: "/v1/bank_transfers/{id}", idempotency: "optional" },
  deleteBillPayment: { method: "DELETE", path: "/v1/bill_payments/{id}", idempotency: "optional" },
  deleteCreditMemo: { method: "DELETE", path: "/v1/credit_memos/{id}", idempotency: "optional" },
  deleteCustomer: { method: "DELETE", path: "/v1/customers/{id}" },
  deleteDeposit: { method: "DELETE", path: "/v1/deposits/{id}", idempotency: "optional" },
  deleteExpense: { method: "DELETE", path: "/v1/expenses/{id}", idempotency: "optional" },
  deleteInvoice: { method: "DELETE", path: "/v1/invoices/{id}", idempotency: "optional" },
  deleteItem: { method: "DELETE", path: "/v1/items/{id}" },
  deleteJournalEntry: { method: "DELETE", path: "/v1/journal_entries/{id}", idempotency: "required" },
  deleteOperatorSession: { method: "DELETE", path: "/v1/operator/session", authentication: "operator" },
  deletePurchaseOrder: { method: "DELETE", path: "/v1/purchase_orders/{id}" },
  deleteQuote: { method: "DELETE", path: "/v1/quotes/{id}" },
  deleteRefundReceipt: { method: "DELETE", path: "/v1/refund_receipts/{id}", idempotency: "optional" },
  deleteSalesOrder: { method: "DELETE", path: "/v1/sales_orders/{id}" },
  deleteSalesReceipt: { method: "DELETE", path: "/v1/sales_receipts/{id}", idempotency: "optional" },
  deleteVendor: { method: "DELETE", path: "/v1/vendors/{id}" },
  deleteVendorBill: { method: "DELETE", path: "/v1/vendor_bills/{id}", idempotency: "optional" },
  deleteVendorCredit: { method: "DELETE", path: "/v1/vendor_credits/{id}", idempotency: "optional" },
  deleteWebhookEndpoint: { method: "DELETE", path: "/v1/webhook_endpoints/{id}" },
  downloadAttachment: { method: "GET", path: "/v1/attachments/{id}/download", binary: true, query: "required" },
  executeProposalBatch: { method: "POST", path: "/v1/proposal_batches/{id}/execute", authentication: "operator", idempotency: "required", body: "required" },
  exportBalanceSheet: { method: "POST", path: "/v1/reports/balance_sheet/export", idempotency: "optional", query: "required" },
  exportBalanceSheetPdf: { method: "POST", path: "/v1/reports/balance_sheet/export_pdf", idempotency: "optional", query: "required" },
  exportCashFlow: { method: "POST", path: "/v1/reports/cash_flow/export", idempotency: "optional", query: "required" },
  exportCashFlowPdf: { method: "POST", path: "/v1/reports/cash_flow/export_pdf", idempotency: "optional", query: "required" },
  exportDataset: { method: "POST", path: "/v1/datasets/{id}/export", idempotency: "optional" },
  exportIncomeStatement: { method: "POST", path: "/v1/reports/income_statement/export", idempotency: "optional", query: "required" },
  exportIncomeStatementPdf: { method: "POST", path: "/v1/reports/income_statement/export_pdf", idempotency: "optional", query: "required" },
  exportTrialBalance: { method: "POST", path: "/v1/reports/trial_balance/export", idempotency: "optional", query: "required" },
  getAccess: { method: "GET", path: "/v1/access" },
  getAccount: { method: "GET", path: "/v1/accounts/{id}" },
  getAttachment: { method: "GET", path: "/v1/attachments/{id}", query: "required" },
  getBalanceSheet: { method: "GET", path: "/v1/reports/balance_sheet", query: "required" },
  getBalanceSheetSummary: { method: "GET", path: "/v1/summary/reports/balance_sheet", query: "required" },
  getBankAccount: { method: "GET", path: "/v1/bank/accounts/{id}" },
  getBankTransaction: { method: "GET", path: "/v1/bank/transactions/{id}" },
  getBankTransfer: { method: "GET", path: "/v1/bank_transfers/{id}" },
  getBillPayment: { method: "GET", path: "/v1/bill_payments/{id}" },
  getBook: { method: "GET", path: "/v1/book" },
  getCashFlow: { method: "GET", path: "/v1/reports/cash_flow", query: "required" },
  getCashFlowSummary: { method: "GET", path: "/v1/summary/reports/cash_flow", query: "required" },
  getCreditMemo: { method: "GET", path: "/v1/credit_memos/{id}" },
  getCustomer: { method: "GET", path: "/v1/customers/{id}" },
  getDataset: { method: "GET", path: "/v1/datasets/{id}" },
  getDeposit: { method: "GET", path: "/v1/deposits/{id}" },
  getExpense: { method: "GET", path: "/v1/expenses/{id}" },
  getIncomeStatement: { method: "GET", path: "/v1/reports/income_statement", query: "required" },
  getIncomeStatementSummary: { method: "GET", path: "/v1/summary/reports/income_statement", query: "required" },
  getInvoice: { method: "GET", path: "/v1/invoices/{id}" },
  getInvoiceSettlement: { method: "GET", path: "/v1/invoices/{id}/settlement" },
  getItem: { method: "GET", path: "/v1/items/{id}" },
  getJournalEntry: { method: "GET", path: "/v1/journal_entries/{id}" },
  getPayment: { method: "GET", path: "/v1/payments/{id}" },
  getProposal: { method: "GET", path: "/v1/proposals/{id}" },
  getProposalBatch: { method: "GET", path: "/v1/proposal_batches/{id}", authentication: "operator" },
  getProposalBatchEvidence: { method: "GET", path: "/v1/proposal_batches/{id}/evidence/{item_id}", authentication: "operator" },
  getPurchaseOrder: { method: "GET", path: "/v1/purchase_orders/{id}" },
  getQuote: { method: "GET", path: "/v1/quotes/{id}" },
  getRefundReceipt: { method: "GET", path: "/v1/refund_receipts/{id}" },
  getSalesOrder: { method: "GET", path: "/v1/sales_orders/{id}" },
  getSalesReceipt: { method: "GET", path: "/v1/sales_receipts/{id}" },
  getTrialBalance: { method: "GET", path: "/v1/reports/trial_balance", query: "required" },
  getTrialBalanceSummary: { method: "GET", path: "/v1/summary/reports/trial_balance", query: "required" },
  getVendor: { method: "GET", path: "/v1/vendors/{id}" },
  getVendorBill: { method: "GET", path: "/v1/vendor_bills/{id}" },
  getVendorCredit: { method: "GET", path: "/v1/vendor_credits/{id}" },
  listAccounts: { method: "GET", path: "/v1/accounts", query: "optional" },
  listAttachments: { method: "GET", path: "/v1/attachments", query: "required" },
  listBankAccounts: { method: "GET", path: "/v1/bank/accounts", query: "optional" },
  listBankSummary: { method: "GET", path: "/v1/summary/activity/bank", query: "required" },
  listBankTransactionMatches: { method: "GET", path: "/v1/bank/transactions/{id}/matches" },
  listBankTransactions: { method: "GET", path: "/v1/bank/transactions", query: "optional" },
  listBankTransfers: { method: "GET", path: "/v1/bank_transfers", query: "optional" },
  listBillPayments: { method: "GET", path: "/v1/bill_payments", query: "optional" },
  listCreditMemos: { method: "GET", path: "/v1/credit_memos", query: "optional" },
  listCustomers: { method: "GET", path: "/v1/customers", query: "optional" },
  listDatasets: { method: "GET", path: "/v1/datasets", query: "optional" },
  listDeposits: { method: "GET", path: "/v1/deposits", query: "optional" },
  listExpenses: { method: "GET", path: "/v1/expenses", query: "optional" },
  listInvoices: { method: "GET", path: "/v1/invoices", query: "optional" },
  listInvoicesSummary: { method: "GET", path: "/v1/summary/activity/invoices", query: "required" },
  listItems: { method: "GET", path: "/v1/items", query: "optional" },
  listJournalEntries: { method: "GET", path: "/v1/journal_entries", query: "optional" },
  listJournalsSummary: { method: "GET", path: "/v1/summary/activity/journals", query: "required" },
  listPayments: { method: "GET", path: "/v1/payments", query: "optional" },
  listPaymentsSummary: { method: "GET", path: "/v1/summary/activity/payments", query: "required" },
  listPendingBankTransactions: { method: "GET", path: "/v1/bank/transactions/pending", query: "optional" },
  listProposalBatchInbox: { method: "GET", path: "/v1/proposal_batches/inbox", authentication: "operator" },
  listProposalBatches: { method: "GET", path: "/v1/proposal_batches", authentication: "operator" },
  listPurchaseOrders: { method: "GET", path: "/v1/purchase_orders", query: "optional" },
  listQuotes: { method: "GET", path: "/v1/quotes", query: "optional" },
  listRecurringTemplates: { method: "GET", path: "/v1/recurring_templates", query: "optional" },
  listRefundReceipts: { method: "GET", path: "/v1/refund_receipts", query: "optional" },
  listSalesOrders: { method: "GET", path: "/v1/sales_orders", query: "optional" },
  listSalesReceipts: { method: "GET", path: "/v1/sales_receipts", query: "optional" },
  listVendorBills: { method: "GET", path: "/v1/vendor_bills", query: "optional" },
  listVendorCredits: { method: "GET", path: "/v1/vendor_credits", query: "optional" },
  listVendors: { method: "GET", path: "/v1/vendors", query: "optional" },
  listWebhookEndpoints: { method: "GET", path: "/v1/webhook_endpoints", query: "optional" },
  markPaidInvoice: { method: "POST", path: "/v1/invoices/{id}/mark_paid", idempotency: "optional" },
  postInvoiceDraft: { method: "POST", path: "/v1/invoices/{id}/post", idempotency: "optional", body: "required" },
  previewProposalBatch: { method: "POST", path: "/v1/proposal_batches/{id}/preview", authentication: "operator", body: "required" },
  queryDatasetData: { method: "GET", path: "/v1/datasets/{id}/data", query: "optional" },
  reconcileBankTransaction: { method: "POST", path: "/v1/bank/transactions/{id}/reconcile", idempotency: "optional" },
  rejectCreditMemo: { method: "POST", path: "/v1/credit_memos/{id}/reject", idempotency: "optional" },
  rejectExpense: { method: "POST", path: "/v1/expenses/{id}/reject", idempotency: "optional" },
  rejectInvoice: { method: "POST", path: "/v1/invoices/{id}/reject", idempotency: "optional" },
  rejectSalesReceipt: { method: "POST", path: "/v1/sales_receipts/{id}/reject", idempotency: "optional" },
  rejectVendorBill: { method: "POST", path: "/v1/vendor_bills/{id}/reject", idempotency: "optional" },
  submitCreditMemo: { method: "POST", path: "/v1/credit_memos/{id}/submit", idempotency: "optional" },
  submitExpense: { method: "POST", path: "/v1/expenses/{id}/submit", idempotency: "optional" },
  submitInvoice: { method: "POST", path: "/v1/invoices/{id}/submit", idempotency: "optional" },
  submitSalesReceipt: { method: "POST", path: "/v1/sales_receipts/{id}/submit", idempotency: "optional" },
  submitVendorBill: { method: "POST", path: "/v1/vendor_bills/{id}/submit", idempotency: "optional" },
  syncBankAccount: { method: "POST", path: "/v1/bank/accounts/{id}/sync", idempotency: "optional" },
  unreconcileBankTransaction: { method: "POST", path: "/v1/bank/transactions/{id}/unreconcile", idempotency: "optional" },
  updateAccount: { method: "PUT", path: "/v1/accounts/{id}", body: "required" },
  updateBankTransfer: { method: "PUT", path: "/v1/bank_transfers/{id}", idempotency: "optional", body: "required" },
  updateBillPayment: { method: "PUT", path: "/v1/bill_payments/{id}", idempotency: "optional", body: "required" },
  updateCreditMemo: { method: "PUT", path: "/v1/credit_memos/{id}", idempotency: "optional", body: "required" },
  updateCustomer: { method: "PUT", path: "/v1/customers/{id}", body: "required" },
  updateDeposit: { method: "PUT", path: "/v1/deposits/{id}", idempotency: "optional", body: "required" },
  updateExpense: { method: "PUT", path: "/v1/expenses/{id}", idempotency: "optional", body: "required" },
  updateInvoice: { method: "PUT", path: "/v1/invoices/{id}", idempotency: "optional", body: "required" },
  updateItem: { method: "PUT", path: "/v1/items/{id}", body: "required" },
  updateJournalEntry: { method: "PUT", path: "/v1/journal_entries/{id}", idempotency: "required", body: "required" },
  updateJournalEntryMemo: { method: "PATCH", path: "/v1/journal_entries/{id}/memo", idempotency: "required", body: "required" },
  updatePurchaseOrder: { method: "PUT", path: "/v1/purchase_orders/{id}", body: "required" },
  updateQuote: { method: "PUT", path: "/v1/quotes/{id}", body: "required" },
  updateRefundReceipt: { method: "PUT", path: "/v1/refund_receipts/{id}", idempotency: "optional", body: "required" },
  updateSalesOrder: { method: "PUT", path: "/v1/sales_orders/{id}", body: "required" },
  updateSalesReceipt: { method: "PUT", path: "/v1/sales_receipts/{id}", idempotency: "optional", body: "required" },
  updateVendor: { method: "PUT", path: "/v1/vendors/{id}", body: "required" },
  updateVendorBill: { method: "PUT", path: "/v1/vendor_bills/{id}", idempotency: "optional", body: "required" },
  updateVendorCredit: { method: "PUT", path: "/v1/vendor_credits/{id}", idempotency: "optional", body: "required" },
  voidCreditMemo: { method: "POST", path: "/v1/credit_memos/{id}/void", idempotency: "optional" },
  voidExpense: { method: "POST", path: "/v1/expenses/{id}/void", idempotency: "optional" },
  voidInvoice: { method: "POST", path: "/v1/invoices/{id}/void", idempotency: "optional" },
  voidSalesReceipt: { method: "POST", path: "/v1/sales_receipts/{id}/void", idempotency: "optional" },
  voidVendorBill: { method: "POST", path: "/v1/vendor_bills/{id}/void", idempotency: "optional" },
} as const satisfies {
  [K in OperationId]: {
    method: OperationMap[K]["method"];
    path: OperationMap[K]["path"];
    binary?: true;
    authentication?: "native" | "operator";
    idempotency?: "optional" | "required";
    query?: "optional" | "required";
    body?: "optional" | "required";
  };
};

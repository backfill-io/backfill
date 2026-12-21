// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import type {
  BackfillApiClient,
  EmptyObject,
  OperationBody,
  OperationId,
  OperationResponse,
} from "../src/index.js";

declare const client: BackfillApiClient;
const path = { id: "example" };
const amount = { amount: "75.50", currency: "USD" };
const total = { total_amount: "75.50", currency: "USD" };
const timestamp = "2026-07-23T12:00:00Z";
client.operation("updateCreditMemo", { path, body: { memo: null } });

client.operation("createPayment", {
  body: { ...amount, status: "pending", occurred_at: timestamp },
});
// @ts-expect-error even pending payments require occurred_at
client.operation("createPayment", { body: { ...amount, status: "pending" } });
client.operation("createBillPayment", {
  body: { ...amount, vendor_id: "vendor", payment_account_id: "bank" },
});
client.operation("updateBillPayment", {
  path,
  body: { allocations: [{ bill_id: "bill", amount: "75.50" }] },
});
// @ts-expect-error an omitted allocation list is allowed, an empty replacement is not
client.operation("updateBillPayment", { path, body: { allocations: [] } });
// @ts-expect-error a bulk write needs at least one account
client.operation("bulkCreateAccounts", { body: { accounts: [] } });
// @ts-expect-error a journal entry needs at least two lines
const _oneLine: OperationBody<"createJournalEntry">["lines"] = [
  { account_id: "bank", debit_amount: "1.00" },
];
const deletion = await client.operation("deleteBillPayment", { path });
deletion.deleted satisfies true;
deletion.deletion_mode satisfies "tombstoned";
// @ts-expect-error bill payments expose deletion_mode instead of a boolean flag
deletion.tombstoned;

const account = {
  account_id: "cash",
  name: "Cash",
  type: "asset",
} satisfies OperationBody<"createAccount">;
client.operation("createAccount", { body: account });
client.operation("bulkCreateAccounts", {
  body: {
    accounts: [
      { ...account, account_id: "bank" },
      { name: "Sales", type: "revenue" },
    ],
  },
});
// @ts-expect-error bulk creation also excludes parent_name
client.operation("bulkCreateAccounts", {
  body: { accounts: [{ ...account, parent_name: "Assets" }] },
});
client.operation("updateAccount", {
  path,
  body: { parent_account_id: "assets" },
});

const inventory = {
  quantity_on_hand: "4",
  reorder_point: "2",
  revenue_account_id: "revenue",
  expense_account_id: "expenses",
  asset_account_id: "assets",
  cogs_account_id: "costs",
  locations: [
    { location_id: "west", quantity_on_hand: "3", reorder_point: "1" },
  ],
} satisfies OperationBody<"updateItem">;
inventory satisfies Pick<OperationBody<"createItem">, keyof typeof inventory>;
client.operation("createItem", {
  body: { ...inventory, name: "Widget", type: "good" },
});
client.operation("updateItem", { path, body: inventory });
client.operation("updateCustomer", {
  path,
  body: { category_ids: [], tax_exempt: false },
});
client.operation("updateVendor", { path, body: { category_ids: [] } });

client.operation("createVendorBill", {
  body: { ...total, vendor_id: "vendor", lines: [] },
});
client.operation("updateVendorBill", {
  path,
  body: { due_date: "2026-08-01" },
});
client.operation("createSalesReceipt", {
  body: { ...total, payment_method: "cash" },
});
client.operation("updateSalesReceipt", {
  path,
  body: { deposit_to_account_id: "cash", line_items: [{ amount: "75.50" }] },
});
client.operation("createCreditMemo", {
  body: { ...total, status: "open", memo: "Return" },
});
client.operation("updateCreditMemo", { path, body: { memo: "Corrected" } });
client.operation("updateRefundReceipt", { path, body: { memo: "Corrected" } });
client.operation("updateQuote", { path, body: { expires_at: timestamp } });
client.operation("updateExpense", {
  path,
  body: {
    ...amount,
    payment_method: "cash",
    is_1099_eligible: true,
    form_1099_type: "1099-MISC-2",
  },
});

// A single excess-property error can hide other fields that were reintroduced.
// Check each excluded field against every branch of the corresponding body.
type BodyKeys<T> = T extends unknown ? keyof T : never;
declare function excludes<K extends OperationId, const Fields extends string[]>(
  operation: K,
  ...fields: Fields & {
    [I in keyof Fields]: Exclude<Fields[I], BodyKeys<OperationBody<K>>>;
  }
): void;

// @ts-expect-error check that the helper detects an editable field in a union
excludes("updateDeposit", "dimensions", "memo");
excludes("createAccount", "parent_name");
excludes("updateAccount", "account_id", "parent_name");
excludes("updateBillPayment", "payment_account_id");
excludes(
  "updateCustomer",
  "tax_exempt_status",
  "tax_exempt_reason",
  "tax_exemption_certificate",
  "tax_ids",
);
excludes("updateVendor", "tax_ids");
excludes("createVendorBill", "status", "approval_status");
excludes(
  "updateVendorBill",
  "status",
  "approval_status",
  "dimensions",
  "form_1099_type",
  "is_1099_eligible",
  "lines",
  "purchase_order_id",
);
excludes("createSalesReceipt", "status", "approval_status");
excludes(
  "updateSalesReceipt",
  "approval_status",
  "deposit_to_account_code",
  "dimensions",
  "document_date",
  "document_number",
  "effective_date",
  "location_id",
  "payment_method",
  "register_id",
  "status",
);
excludes(
  "updateExpense",
  "dimensions",
  "lines",
  "payment_method_details",
  "payment_method_type",
  "status",
);
excludes("updateCreditMemo", "status", "approval_status");
excludes("updateRefundReceipt", "status");
excludes("updateQuote", "status");
excludes("createDeposit", "dimensions");
excludes(
  "updateDeposit",
  "dimensions",
  "cashback_account_id",
  "cashback_memo",
  "deposit_to_account_code",
);

const lines = [
  {
    line_key: "one",
    source_document_type: "other",
    amount: "75.50",
    dimensions: { location: "west" },
  },
] satisfies OperationBody<"createDeposit">["lines"];
client.operation("createDeposit", {
  body: { ...total, deposit_to_account_id: "bank", lines },
});
client.operation("updateDeposit", {
  path,
  body: { status: "pending", memo: "Pending" },
});
client.operation("updateDeposit", {
  path,
  body: { status: "deposited", lines },
});
client.operation("updateDeposit", { path, body: { memo: "Corrected" } });
client.operation("updateDeposit", { path, body: { status: "void" } });
// @ts-expect-error void is a standalone action
client.operation("updateDeposit", {
  path,
  body: { status: "void", memo: "Changed" },
});
// @ts-expect-error a void cannot also change its lines
client.operation("updateDeposit", { path, body: { status: "void", lines } });
const mixed = { status: "void", memo: "Changed" } as const;
// @ts-expect-error assigning an object first must not bypass the void restriction
client.operation("updateDeposit", { path, body: mixed });

type BillLine = NonNullable<
  OperationResponse<"getVendorBill">["data"]["lines"]
>[number];
type Detail = NonNullable<BillLine["detail"]>;
({}) satisfies EmptyObject;
// @ts-expect-error an empty detail cannot include arbitrary properties
({ quantity: "1" }) satisfies EmptyObject;
const incompleteDetail = { quantity: "1" };
// @ts-expect-error the empty variant also rejects unrelated non-literal objects
incompleteDetail satisfies EmptyObject;
({}) satisfies Detail;
({ type: "item", quantity: "1" }) satisfies Detail;
// @ts-expect-error populated details require a discriminator
({ quantity: "1" }) satisfies Detail;
declare const detail: Detail;
// @ts-expect-error an empty detail has no type
detail.type.toUpperCase();
if ("type" in detail) {
  detail.type satisfies "item" | "discount" | "subtotal" | "description_only";
}

type Template = OperationResponse<"createRecurringTemplate">["data"];
type ListedTemplate =
  OperationResponse<"listRecurringTemplates">["data"][number]["data"];
declare const template: Template | ListedTemplate;
template satisfies Required<Template> & Required<ListedTemplate>;
template.active satisfies boolean;
template.occurrence_count satisfies number;
template.next_run_at satisfies string | null;
// @ts-expect-error templates may never have run
template.last_run_at.toUpperCase();

type CreatedWebhook = OperationResponse<"createWebhookEndpoint">["data"];
type ListedWebhook =
  OperationResponse<"listWebhookEndpoints">["data"][number]["data"];
declare const created: CreatedWebhook;
declare const listed: ListedWebhook;
created satisfies Required<CreatedWebhook>;
listed satisfies Required<ListedWebhook>;
created.secret satisfies string;
listed.secret_prefix satisfies string;
listed.last_failure_at satisfies string | null;
// @ts-expect-error only a newly created endpoint exposes the full secret
listed.secret;
// @ts-expect-error an endpoint without a successful delivery has no timestamp
listed.last_success_at.toUpperCase();

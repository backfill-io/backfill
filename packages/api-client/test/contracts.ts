// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import type {
  BackfillApiClient,
  ComponentSchemas,
  OperationBody,
  OperationQuery,
  OperationResponse,
} from "../src/index.js";

declare const client: BackfillApiClient;
const path = { id: "example" };

const csv = await client.operation("queryDatasetData", {
  path,
  query: { format: "csv", limit: 1, offset: 2 },
});
csv satisfies string;
const page = await client.operation("queryDatasetData", { path });
page.pagination.has_more satisfies boolean;
const json = await client.operation("queryDatasetData", {
  path,
  query: { format: "json" },
});
json.pagination.total_count satisfies number;

declare const query: OperationQuery<"queryDatasetData">;
const either = await client.operation("queryDatasetData", { path, query });
if (typeof either === "string") either.trim();
else either.pagination.total_count satisfies number;
csv satisfies OperationResponse<"queryDatasetData">;
// @ts-expect-error unsupported dataset format
client.operation("queryDatasetData", { path, query: { format: "pdf" } });

const attachments = await client.operation("listAttachments", {
  query: { record_type: "invoice", record_id: "example" },
});
const attachment = attachments.data[0];
if (attachment.attachment_id === null) attachment.legacy satisfies true;
else attachment.attachment_id satisfies string;
const bytes = await client.operation("downloadAttachment", {
  path,
  query: { record_type: "invoice", record_id: "example" },
});
bytes satisfies ArrayBuffer;

client.operation("getBalanceSheet", {
  query: { as_of_date: "2026-05-31", dimensions: { location: "West" } },
});
// @ts-expect-error a balance sheet requires an as-of date
client.operation("getBalanceSheet", {});

client.operation("createCustomer", {
  body: { name: "Example", tax_exempt_status: "exempt", tax_ids: [] },
});
client.operation("createVendor", { body: { name: "Example", tax_ids: [] } });
client.operation("updateCustomer", { path, body: { tax_exempt: true } });
// @ts-expect-error exemption status is only accepted on creation
client.operation("updateCustomer", {
  path,
  body: { tax_exempt_status: "exempt" },
});
// @ts-expect-error tax IDs cannot be updated on customers
client.operation("updateCustomer", { path, body: { tax_ids: [] } });
// @ts-expect-error tax IDs cannot be updated on vendors
client.operation("updateVendor", { path, body: { tax_ids: [] } });

const idempotencyKey = "example";
client.operation("confirmJournalEntry", { path, idempotencyKey });
client.operation("confirmJournalEntry", {
  path,
  idempotencyKey,
  body: { period_unlock_password: "synthetic" },
});
// @ts-expect-error confirmation requires an Idempotency-Key even without a body
client.operation("confirmJournalEntry", { path });
// @ts-expect-error deletion also requires an Idempotency-Key
client.operation("deleteJournalEntry", { path });

const body: OperationBody<"createJournalEntry"> = {
  entry_date: "2026-05-31",
  lines: [
    { account_id: "debit", debit_amount: "12.50" },
    { account_id: "credit", credit_amount: 12.5 },
  ],
  period_unlock_password: "synthetic",
};
const entry = await client.operation("createJournalEntry", {
  idempotencyKey,
  body,
});
const record: ComponentSchemas["JournalEntryRecord"] = entry.data;
record.lines[0].credit_amount satisfies string | null;
if (record.functional_totals.balanced === null) {
  record.functional_totals.reason satisfies string;
}
// @ts-expect-error period unlock credentials are write-only
entry.data.period_unlock_password;
// @ts-expect-error every line needs a debit or a credit
body.lines.push({ account_id: "missing-amount" });
// @ts-expect-error an amount alone doesn't identify an account
body.lines.push({ debit_amount: "12.50" });

client.operation("updateJournalEntryMemo", {
  path,
  headers: { "idempotency-key": idempotencyKey },
  body: { memo: null },
});
const sync = await client.operation("syncBankAccount", { path });
sync.object satisfies "bank_account_sync";
sync.data.status satisfies "sync_initiated";
const account = await client.operation("updateAccount", {
  path,
  body: { is_active: false },
});
account.data.is_active satisfies boolean;
account.data.balance satisfies string | null;
const deleted = await client.operation("deleteInvoice", { path });
deleted.tombstoned satisfies true;

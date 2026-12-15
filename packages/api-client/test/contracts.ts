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

const idempotencyKey = "example";
const importInvoice: OperationBody<"createProposal"> = {
  action: "import_invoice",
  payload: {
    customer_id: "customer",
    document_number: "INV-42",
    document_date: "2026-06-01",
    due_date: "2026-06-30",
    currency: "USD",
    total_amount: "75.00",
    lines: [{ description: "Support", account_id: "income", amount: "75.00" }],
  },
  evidence: [
    {
      filename: "issued.pdf",
      content_type: "application/pdf",
      base64_content: "JVBERi0=",
    },
  ],
};
const proposal = await client.operation("createProposal", {
  idempotencyKey,
  body: importInvoice,
});
proposal.object satisfies "proposal";
const payment = {
  currency: "USD",
  payment_date: "2026-06-10",
  deposit_account_id: "cash",
  amount: "75.00",
};
const recordPayment: OperationBody<"createProposal"> = {
  action: "record_payment",
  payload: { ...payment, invoice_proposal_id: proposal.id },
  evidence: [
    {
      filename: "bank.jpg",
      content_type: "image/jpeg",
      base64_content: "/9j/2Q==",
    },
  ],
};
client.operation("createProposal", {
  idempotencyKey: "payment",
  body: recordPayment,
});
// @ts-expect-error every submission needs an idempotency key
client.operation("createProposal", { body: importInvoice });
// @ts-expect-error a payment needs an invoice or an invoice proposal
recordPayment.payload = payment;
// @ts-expect-error the two invoice references are mutually exclusive
recordPayment.payload = {
  ...payment,
  invoice_id: "id",
  invoice_proposal_id: proposal.id,
};
// @ts-expect-error a proposal requires exactly one file
recordPayment.evidence = [];
// @ts-expect-error an invoice requires a PDF
importInvoice.evidence = recordPayment.evidence;
const receipt = await client.operation("getProposal", {
  path: { id: proposal.id },
});
receipt.data.status satisfies "pending_review" | "applied" | "dismissed";
receipt.data.document_id satisfies string | null;
// @ts-expect-error status receipts never return private evidence
receipt.data.evidence;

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

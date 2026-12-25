// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import {
  type ApiOperationOptions,
  BackfillApiClient,
  type BackfillApiError,
  type ComponentSchemas,
  type OperationBody,
  type OperationQuery,
  type OperationResponse,
} from "../src/index.js";

declare const client: BackfillApiClient;
const path = { id: "example" };

// Wrappers commonly forward an optional value without conditionally spreading
// it. These must also work with exactOptionalPropertyTypes enabled.
declare const headers: Record<string, string> | undefined;
declare const signal: AbortSignal | undefined;
declare const fetchImpl: typeof fetch | undefined;
declare const optionalKey: string | undefined;
declare const pageQuery: OperationQuery<"listAccounts"> | undefined;
const config = { baseUrl: "https://example.test", token: "example" };

const login = {
  tenant_id: "company",
  email: "review@example.test",
  password: "fixture",
};
const session = await BackfillApiClient.createOperatorSession(config, login);
const reviewer = new BackfillApiClient({
  ...config,
  token: session.data.token,
});
const batch = await reviewer.proposalBatches.create(
  { title: "Close" },
  { idempotencyKey: "new" },
);
const selection = {
  revision: batch.revision,
  ids: ["item"],
} satisfies OperationBody<"previewProposalBatch">;
const preview = await reviewer.proposalBatches.preview(batch.id, selection);
const execute = { ...selection, fingerprint: preview.fingerprint };
reviewer.proposalBatches.execute(batch.id, execute, {
  idempotencyKey: "apply",
});
reviewer.proposalBatches.getEvidence(batch.id, selection.ids[0]);
// @ts-expect-error evidence requires the batch and the item IDs
reviewer.proposalBatches.getEvidence(batch.id);
// @ts-expect-error execution requires an idempotency key
reviewer.proposalBatches.execute(batch.id, execute);
// @ts-expect-error execution requires the reviewed fingerprint
reviewer.proposalBatches.execute(batch.id, selection, {
  idempotencyKey: "apply",
});
reviewer.proposalBatches.preview(batch.id, selection, {
  // @ts-expect-error preview never accepts an idempotency key
  idempotencyKey: "preview",
});
reviewer.operator.deleteSession();
const access = await client.access.get();
access.capabilities.summary_reports satisfies boolean;
access.schema_version satisfies 1;
const trial = await client.summary.getTrialBalance({
  as_of_date: "2026-03-31",
});
trial.metrics.balanced satisfies boolean;
trial.metrics.debits satisfies string;
const period = { start_date: "2026-03-01", end_date: "2026-03-31" };
const payments = await client.summary.listPayments({ ...period, page: 1 });
payments.through_inclusive satisfies string;
const journals = await client.summary.listJournals(period);
for (const journal of journals.data) {
  if (journal.available) journal.debits satisfies string;
  // @ts-expect-error private activity rows have no stable record IDs
  journal.id;
}
// @ts-expect-error report summary queries require an explicit period
client.summary.getIncomeStatement();
// @ts-expect-error no free-text searches on private finance activity
client.summary.listInvoices({ ...period, search: "customer" });
new BackfillApiClient({ ...config, headers, fetch: fetchImpl });
new BackfillApiClient({ ...config, headers: undefined, fetch: undefined });
client.request("GET", "/custom", {
  binary: undefined,
  body: undefined,
  headers,
  idempotencyKey: optionalKey,
  query: pageQuery,
  signal,
});
client.operation("listAccounts", { headers, signal, query: pageQuery });
client.operation("listAccounts", {
  headers: undefined,
  signal: undefined,
  query: undefined,
});
client.operation("createCustomer", {
  body: { name: "Example" },
  headers,
  signal,
  idempotencyKey: optionalKey,
});
client.operation("confirmJournalEntry", {
  path,
  idempotencyKey: "required",
  headers: undefined,
  signal,
  body: undefined,
});
client.operation("confirmJournalEntry", {
  path,
  headers: { "Idempotency-Key": "required" },
  idempotencyKey: undefined,
});
// @ts-expect-error a possibly missing key does not satisfy a required key
client.operation("confirmJournalEntry", { path, idempotencyKey: optionalKey });
// @ts-expect-error required headers cannot be replaced by undefined
client.operation("confirmJournalEntry", { path, headers: undefined });
// @ts-expect-error required queries cannot be omitted by forwarding undefined
client.operation("getBalanceSheet", { query: undefined });
// @ts-expect-error required bodies cannot be omitted by forwarding undefined
client.operation("createCustomer", { body: undefined });
// @ts-expect-error required paths cannot be omitted by forwarding undefined
client.operation("getAccount", { path: undefined });
// @ts-expect-error an optional key still cannot be forwarded to a read
client.operation("listAccounts", { idempotencyKey: optionalKey });

declare const failure: BackfillApiError;
if ("code" in failure) failure.code.toUpperCase();
if ("requestId" in failure) failure.requestId.toUpperCase();

const accounts = await client.operation("listAccounts");
accounts.pagination.has_more satisfies boolean;
const previous = await client.operation("listAccount");
previous satisfies OperationResponse<"listAccounts">;
client.operation("mark_paidInvoice", { path });
// @ts-expect-error the legacy name also requires an invoice path
client.operation("mark_paidInvoice");
client.operation("listAccounts", { headers: { "X-Trace": "test" } });
// @ts-expect-error missing path
client.operation("getAccount");
// @ts-expect-error missing body
client.operation("createCustomer");
// @ts-expect-error missing required query
client.operation("getBalanceSheet");
// @ts-expect-error idempotency is unsupported on reads
client.operation("listAccounts", { idempotencyKey: "key" });
// @ts-expect-error idempotency headers are unsupported on reads
client.operation("getAccount", { path, headers: { "iDEMpotency-KEy": "key" } });
// @ts-expect-error this update does not declare idempotency support
client.operation("updateCustomer", { path, body: {}, idempotencyKey: "key" });
client.operation("createCustomer", {
  body: { name: "Example" },
  idempotencyKey: "key",
});

type ListOrGet = ApiOperationOptions<"listAccounts" | "getAccount">;
({}) satisfies ListOrGet;
({ path }) satisfies ListOrGet;
// @ts-expect-error options for separate operations cannot be combined
({ path, query: { page: 1 } }) satisfies ListOrGet;
declare const uncertain: "listAccounts" | "getAccount";
// @ts-expect-error the operation might require a path
client.operation(uncertain);
// @ts-expect-error options for just one member cannot be used with an unknown operation
client.operation(uncertain, {});
declare const deletion: "deleteCustomer" | "deleteJournalEntry";
const deleteOptions: ApiOperationOptions<typeof deletion> = { path };
// @ts-expect-error a possible journal deletion cannot omit its idempotency key
client.operation(deletion, deleteOptions);
declare const correlated:
  | ["listAccounts", ApiOperationOptions<"listAccounts">]
  | ["getAccount", ApiOperationOptions<"getAccount">];
const result = await client.operation(...correlated);
result satisfies OperationResponse<"listAccounts" | "getAccount">;

const csv = await client.operation("queryDatasetData", {
  path,
  query: { format: "csv", limit: 1, offset: 2 },
  headers,
  signal,
});
csv satisfies string;
const page = await client.operation("queryDatasetData", { path });
page.pagination.has_more satisfies boolean;
const defaultPage = await client.operation("queryDatasetData", {
  path,
  query: undefined,
  headers,
  signal,
});
defaultPage.pagination.total_count satisfies number;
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
if (!attachment) throw new Error("expected an attachment");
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
// @ts-expect-error a supplied list holds exactly one file
recordPayment.evidence = [];
const image = { filename: "bank.jpg", base64_content: "/9j/" };
// @ts-expect-error an invoice's file is a PDF
importInvoice.evidence = [{ ...image, content_type: "image/jpeg" }];
// An invoice or payment can be submitted without a file.
({
  action: "record_payment",
  payload: { ...payment, invoice_id: "id" },
}) satisfies OperationBody<"createProposal">;
const receipt = await client.operation("getProposal", {
  path: { id: proposal.id },
});
receipt.data.status satisfies "pending_review" | "applied" | "dismissed";
receipt.data.document_id satisfies string | null;
receipt.data.inbox_task_id satisfies string | null;
// @ts-expect-error status receipts never return private evidence
receipt.data.evidence;

client.operation("confirmJournalEntry", { path, idempotencyKey });
client.operation("confirmJournalEntry", {
  path,
  headers: { "IDEMPOTENCY-KEY": idempotencyKey },
});
client.operation("confirmJournalEntry", {
  path,
  headers: { "iDeMpotency-Key": idempotencyKey, "X-Trace": "test" },
});
({
  path,
  headers: { "IDEMPOTENCY-KEY": idempotencyKey },
}) satisfies ApiOperationOptions<"confirmJournalEntry">;
// @ts-expect-error unrelated headers cannot satisfy the required idempotency key
client.operation("confirmJournalEntry", {
  path,
  headers: { "X-Trace": "test" },
});
// @ts-expect-error a union must still require idempotency on a journal confirmation
({ path }) satisfies ApiOperationOptions<
  "confirmJournalEntry" | "listAccounts"
>;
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
for (const line of record.lines) line.credit_amount satisfies string | null;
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

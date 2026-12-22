// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import type {
  BackfillApiClient,
  OperationBody,
  OperationQuery,
  OperationResponse,
} from "../src/index.js";

declare const client: BackfillApiClient;
declare const signal: AbortSignal | undefined;
declare const headers: Record<string, string> | undefined;
declare const idempotencyKey: string | undefined;
const options = { headers, signal };
const id = "example";

const customers = await client.customers.list();
customers satisfies OperationResponse<"listCustomers">;
customers.pagination.total_count satisfies number;
client.customers.list({ name: "Example", limit: 10 }, options);
client.customers.list(undefined, options);
client.customers.list(undefined, undefined);
const customer = await client.customers.create(
  { name: "Example" },
  { ...options, idempotencyKey },
);
customer.object satisfies "customer";
client.customers.get(customer.id, options);
client.customers.update(id, { category_ids: [] }, undefined);
const deleted = await client.customers.delete(id);
deleted.deleted satisfies true;
// @ts-expect-error customer creation requires a name
client.customers.create({});
// @ts-expect-error get requires an ID
client.customers.get();
// @ts-expect-error even an all-optional update body needs an argument
client.customers.update(id);
// @ts-expect-error create-only fields are unavailable on update
client.customers.update(id, { tax_ids: [] });
// @ts-expect-error request options belong in the second argument
client.customers.list(options);
// @ts-expect-error a read cannot request idempotency
client.customers.get(id, { idempotencyKey: "read" });
// @ts-expect-error idempotency headers are also disallowed on reads
client.customers.get(id, { headers: { "iDeMpotency-KEY": "read" } });
// @ts-expect-error customer updates do not support idempotency
client.customers.update(id, {}, { idempotencyKey: "update" });
// @ts-expect-error options cannot supply a second ID
client.customers.get(id, { path: { id: "other" } });
// @ts-expect-error options cannot replace a positional query
client.customers.list({ limit: 1 }, { query: { limit: 2 } });
// @ts-expect-error options cannot replace a positional body
client.customers.create({ name: "One" }, { body: { name: "Two" } });

const book = await client.book.get(options);
book.data.scopes satisfies string[];
book.data.capabilities satisfies string[];
book.data.invoice_approval_required satisfies boolean;
const settlement = await client.invoices.getSettlement(id);
settlement.data.balance_due satisfies string;
const posted = await client.invoices.postDraft(
  id,
  { expected_updated_at: settlement.data.updated_at },
  { idempotencyKey },
);
posted satisfies OperationResponse<"postInvoiceDraft">;
const reviewed = await client.invoices.get(id);
reviewed.data.approval_revision satisfies string;
client.invoices.approve(id, {
  idempotencyKey,
  body: { expected_revision: reviewed.data.approval_revision },
});
// @ts-expect-error invoice revisions are opaque strings
client.invoices.approve(id, { body: { expected_revision: 42 } });
// @ts-expect-error posting requires the reviewed invoice timestamp
client.invoices.postDraft(id, {});

const invoice = await client.invoices.approve(id, { idempotencyKey });
invoice satisfies OperationResponse<"approveInvoice">;
client.invoices.markPaid(invoice.id, options);
// @ts-expect-error actions require an invoice ID
client.invoices.markPaid();

const record = { record_id: id, record_type: "invoice" };
const bytes = await client.attachments.download(id, record, options);
bytes satisfies ArrayBuffer;
// @ts-expect-error downloads require the owning record query
client.attachments.download(id);
// @ts-expect-error binary response handling cannot be overridden
client.attachments.download(id, record, { binary: false });
const report = await client.reports.getBalanceSheet(
  { as_of_date: "2026-07-23", dimensions: { location: "West" } },
  options,
);
report.balanced satisfies boolean;
report.functional_currency satisfies string;
report.comparison?.functional_currency satisfies string | undefined;
// @ts-expect-error the as-of date is required
client.reports.getBalanceSheet({});

const page = await client.datasets.query(id);
page.pagination.total_count satisfies number;
const implicit = await client.datasets.query(id, undefined, options);
implicit.pagination.has_more satisfies boolean;
const limited = await client.datasets.query(id, { limit: 1 });
limited.pagination.limit satisfies number;
const json = await client.datasets.query(id, { format: "json" });
json.pagination.offset satisfies number;
const csv = await client.datasets.query(
  id,
  { format: "csv", limit: 5 },
  options,
);
csv satisfies string;
// @ts-expect-error CSV has no JSON pagination
csv.pagination;
declare const query: OperationQuery<"queryDatasetData">;
const dynamic = await client.datasets.query(id, query, options);
// @ts-expect-error a runtime format must be narrowed
dynamic.pagination;
if (typeof dynamic === "string") dynamic.trim();
else dynamic.pagination.total_count satisfies number;
// @ts-expect-error the response cannot be requested as PDF
client.datasets.query(id, { format: "pdf" });

const pending = await client.bankTransactions.listPending();
pending.total_pending satisfies number;
client.bankTransactions.listPending({ bank_account_id: id }, options);
const matches = await client.bankTransactions.listMatches(id, options);
for (const match of matches.data) match.confidence satisfies number;
const deposit = {
  invoice_id: id,
  customer_id: "customer",
  bank_account_id: "bank",
  deposit_to_account_id: "cash",
  currency: "USD",
  amount: "125.00",
  posted_at: "2026-07-24T12:00:00Z",
  expected_invoice_updated_at: settlement.data.updated_at,
} satisfies OperationBody<"applyInvoiceDeposit">;
const receipt = await client.bankTransactions.applyPayment(id, deposit, {
  idempotencyKey: "deposit-1",
});
receipt.object satisfies "bank_invoice_payment";
receipt.data.bank_transaction_id satisfies string;
// @ts-expect-error applying a deposit requires a key
client.bankTransactions.applyPayment(id, deposit);
client.bankTransactions.applyPayment(
  id,
  // @ts-expect-error only USD deposits are supported
  { ...deposit, currency: "EUR" },
  { idempotencyKey: "deposit-2" },
);
const batch = await client.bankTransactions.batchCategorize(
  { transactions: [{ id, action: "exclude" }] },
  { idempotencyKey },
);
batch.object satisfies "batch_result";
// @ts-expect-error every batch row requires an ID
client.bankTransactions.batchCategorize({ transactions: [{}] });
const bulk = await client.accounts.bulkCreate(
  { accounts: [{ name: "Cash", type: "asset" }] },
  options,
);
bulk.object satisfies "bulk_result";
// @ts-expect-error an empty list is not a valid bulk create
client.accounts.bulkCreate({ accounts: [] });

const entry = {
  entry_date: "2026-07-23",
  lines: [
    { account_id: "cash", debit_amount: "10.00" },
    { account_id: "sales", credit_amount: "10.00" },
  ],
} satisfies OperationBody<"createJournalEntry">;
const key = { idempotencyKey: "write", signal };
const journal = await client.journalEntries.create(entry, key);
journal.object satisfies "journal_entry";
client.journalEntries.update(id, { memo: "Corrected" }, key);
client.journalEntries.updateMemo(
  id,
  { memo: null },
  {
    headers: { "iDEMPOTENCY-key": "memo", "X-Trace": "trace" },
  },
);
client.journalEntries.delete(id, { headers: { "IDEMPOTENCY-KEY": "remove" } });
client.journalEntries.confirm(id, key);
client.journalEntries.confirm(id, { ...key, body: undefined });
client.journalEntries.confirm(id, {
  headers: { "idempotency-key": "confirm" },
  body: { period_unlock_password: "synthetic" },
});
// @ts-expect-error create requires idempotency options
client.journalEntries.create(entry);
// @ts-expect-error update requires idempotency options
client.journalEntries.update(id, {});
// @ts-expect-error a possibly missing key is insufficient
client.journalEntries.updateMemo(id, { memo: null }, { idempotencyKey });
// @ts-expect-error delete requires an idempotency key
client.journalEntries.delete(id, options);
// @ts-expect-error confirmation requires a key even without a body
client.journalEntries.confirm(id);
// @ts-expect-error other headers cannot replace a required key
client.journalEntries.confirm(id, { headers: { "X-Trace": "trace" } });
// @ts-expect-error an unlock password belongs inside the confirmation body
client.journalEntries.confirm(id, { ...key, period_unlock_password: "test" });

// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import assert from "node:assert/strict";
import test from "node:test";
import {
  BackfillApiClient,
  BackfillApiError,
  operations,
  resourceOperations,
} from "../dist/index.js";

const record = { record_id: "invoice-1", record_type: "invoice" };
const id = "item/1?#";

function capture(
  response = () => Response.json({ data: [] }),
  token = "synthetic",
) {
  const requests = [];
  const client = new BackfillApiClient({
    baseUrl: "https://example.test/team",
    token,
    headers: { "X-Client": "default" },
    fetch(url, init) {
      requests.push({
        url: url.href,
        method: init.method,
        body: init.body,
        headers: Object.fromEntries(init.headers),
        signal: init.signal,
      });
      return response(url, init);
    },
  });
  return { client, requests };
}

test("resource methods cover every canonical operation exactly once", () => {
  const { client } = capture();
  const mapped = Object.values(resourceOperations).flatMap(Object.values);
  assert.deepEqual(mapped.sort(), Object.keys(operations).sort());
  for (const [resource, methods] of Object.entries(resourceOperations)) {
    assert.deepEqual(
      Object.keys(client[resource]).sort(),
      Object.keys(methods).sort(),
    );
  }
});

// Select positional arguments by operation ID independently of the resource
// method implementation. The transport only needs distinguishable payloads.
function queryFor(operationId) {
  if (operations[operationId].authentication) return;
  if (operationId.endsWith("Summary")) {
    return /BalanceSheet|TrialBalance/.test(operationId)
      ? { as_of_date: "2026-01-31" }
      : { start_date: "2026-01-01", end_date: "2026-01-31" };
  }
  if (operationId === "listBankTransactionMatches") return;
  if (operationId === "listDatasets") return { scope: "team" };
  if (operationId === "queryDatasetData") return { limit: 5, offset: 0 };
  if (operationId.endsWith("Attachment") && operationId !== "createAttachment")
    return record;
  if (operationId === "listAttachments") return { ...record, limit: 4 };
  if (operationId.startsWith("list")) return { limit: 4, page: 2 };
  if (operations[operationId].path.startsWith("/v1/reports/")) {
    const dates = /BalanceSheet|TrialBalance/.test(operationId)
      ? { as_of_date: "2026-01-31" }
      : { start_date: "2026-01-01", end_date: "2026-01-31" };
    return { ...dates, dimensions: { location: "East & West" } };
  }
}

for (const [resource, methods] of Object.entries(resourceOperations)) {
  for (const [method, operationId] of Object.entries(methods)) {
    test(`${resource}.${method} matches ${operationId}`, async () => {
      const operation = operations[operationId];
      const { client, requests } = capture(
        () =>
          operation.binary
            ? new Response(Uint8Array.of(0, 255, 42))
            : Response.json({ data: { operationId } }),
        operation.authentication === "operator" ? "bfo_synthetic" : "synthetic",
      );
      const { signal } = new AbortController();
      const options = { headers: { "x-client": operationId }, signal };
      if (operation.idempotency) options.idempotencyKey = `key-${operationId}`;
      const args = [];
      const expected = { ...options };
      if (operation.path.includes("{id}")) {
        args.push(id);
        expected.path = { id };
      }
      if (operation.path.includes("{item_id}")) {
        args.push("item/2");
        expected.path.item_id = "item/2";
      }
      const query = queryFor(operationId);
      if (query) {
        args.push(query);
        expected.query = query;
      }
      if (
        /^(create|update|categorize|batchCategorize|bulkCreate)/.test(
          operationId,
        ) ||
        operationId === "postInvoiceDraft" ||
        [
          "changeProposalBatch",
          "previewProposalBatch",
          "executeProposalBatch",
        ].includes(operationId) ||
        operationId === "applyInvoiceDeposit"
      ) {
        const body = { name: operationId, metadata: { test: true } };
        args.push(body);
        expected.body = body;
      }

      const result = await client.operation(operationId, expected);
      assert.deepEqual(
        await client[resource][method](...args, options),
        result,
      );
      assert.equal(requests.length, 2);
      assert.deepEqual(requests[1], requests[0]);
      assert.equal(requests[1].signal, signal);
    });
  }
}

test("reviewed invoice approval sends the revision with the idempotency key", async () => {
  const { client, requests } = capture();
  const body = { expected_revision: "a".repeat(64) };
  await client.invoices.approve("invoice", {
    body,
    idempotencyKey: "approve-1",
  });
  assert.equal(
    requests[0].url,
    "https://example.test/team/v1/invoices/invoice/approve",
  );
  assert.deepEqual(JSON.parse(requests[0].body), body);
  assert.equal(requests[0].headers["idempotency-key"], "approve-1");
});

test("omitted queries and trailing options preserve the intended routes", async () => {
  const { client, requests } = capture((url) => Response.json(url.pathname));
  assert.equal(await client.book.get(), "/team/v1/book");
  assert.equal(
    await client.invoices.getSettlement("one"),
    "/team/v1/invoices/one/settlement",
  );
  assert.equal(await client.customers.list(), "/team/v1/customers");
  assert.equal(
    await client.bankTransactions.listPending(),
    "/team/v1/bank/transactions/pending",
  );
  assert.equal(
    await client.bankTransactions.listMatches("txn"),
    "/team/v1/bank/transactions/txn/matches",
  );
  assert.equal(
    await client.invoices.markPaid("one"),
    "/team/v1/invoices/one/mark_paid",
  );
  assert.equal(
    await client.datasets.query("one"),
    "/team/v1/datasets/one/data",
  );
  await client.customers.list(undefined, { headers: { "X-Client": "custom" } });
  assert.equal(requests.at(-1).headers["x-client"], "custom");
  assert.ok(requests.every(({ url }) => !url.includes("?")));
});

test("detached bulk actions and report queries stay bound to the client that owns them", async () => {
  const first = capture();
  const second = capture();
  const accounts = { accounts: [{ name: "Cash", type: "asset" }] };
  const batch = { transactions: [{ id: "tx-1", action: "exclude" }] };
  const { bulkCreate } = first.client.accounts;
  const { batchCategorize } = second.client.bankTransactions;
  const { getBalanceSheet } = first.client.reports;

  assert.equal(first.client.accounts.bulkCreate, bulkCreate);
  assert.notEqual(second.client.accounts.bulkCreate, bulkCreate);
  await bulkCreate(accounts, { idempotencyKey: "bulk" });
  await batchCategorize(batch);
  await getBalanceSheet({
    as_of_date: "2026-01-31",
    dimensions: { location: "West" },
  });
  assert.equal(first.requests.length, 2);
  assert.equal(second.requests.length, 1);
  const [bulk, report] = first.requests;
  const [categorize] = second.requests;
  assert.equal(new URL(bulk.url).pathname, "/team/v1/accounts/bulk");
  assert.deepEqual(JSON.parse(bulk.body), accounts);
  assert.equal(bulk.headers["idempotency-key"], "bulk");
  assert.equal(
    new URL(categorize.url).pathname,
    "/team/v1/bank/transactions/batch",
  );
  assert.deepEqual(JSON.parse(categorize.body), batch);
  assert.equal(categorize.headers["idempotency-key"], undefined);
  const url = new URL(report.url);
  assert.equal(url.pathname, "/team/v1/reports/balance_sheet");
  assert.equal(url.searchParams.get("dimensions[location]"), "West");
});

test("positional inputs win and trailing options cannot inject path, query or body", async () => {
  const { client, requests } = capture();
  const overrides = {
    path: { id: "other" },
    body: { name: "other" },
    query: { limit: 99 },
  };
  await client.customers.update(id, { name: "Example" }, overrides);
  await client.customers.list({ limit: 1 }, overrides);
  await client.invoices.submit("one", overrides);
  const [update, list, submit] = requests;
  assert.equal(
    update.url,
    "https://example.test/team/v1/customers/item%2F1%3F%23",
  );
  assert.deepEqual(JSON.parse(update.body), { name: "Example" });
  assert.equal(list.url, "https://example.test/team/v1/customers?limit=1");
  assert.equal(list.body, undefined);
  assert.equal(submit.url, "https://example.test/team/v1/invoices/one/submit");
  assert.equal(submit.body, undefined);
});

test("reviewed writes preserve timestamps and require a key for a bank deposit", async () => {
  const { client, requests } = capture();
  const reviewed = "2026-07-23T12:00:00.123456Z";
  const draft = { expected_updated_at: reviewed };
  const deposit = {
    invoice_id: "invoice",
    customer_id: "customer",
    bank_account_id: "bank",
    deposit_to_account_id: "cash",
    amount: "125.00",
    currency: "USD",
    posted_at: "2026-07-24T12:00:00Z",
    expected_invoice_updated_at: reviewed,
  };
  await assert.rejects(
    async () => client.bankTransactions.applyPayment("tx", deposit),
    /idempotency/i,
  );
  assert.equal(requests.length, 0);
  await client.invoices.postDraft("draft", draft);
  await client.bankTransactions.applyPayment("tx", deposit, {
    idempotencyKey: "deposit-1",
  });
  const [post, payment] = requests;
  assert.equal(post.method, "POST");
  assert.equal(new URL(post.url).pathname, "/team/v1/invoices/draft/post");
  assert.deepEqual(JSON.parse(post.body), draft);
  assert.equal(payment.method, "POST");
  assert.equal(
    new URL(payment.url).pathname,
    "/team/v1/bank/transactions/tx/apply_payment",
  );
  assert.equal(payment.headers["idempotency-key"], "deposit-1");
  assert.deepEqual(JSON.parse(payment.body), deposit);
});

test("journal writes require a key and accept a mixed-case header with a confirmation body", async () => {
  const { client, requests } = capture();
  const entries = client.journalEntries;
  for (const call of [
    () => entries.create({}),
    () => entries.update("entry", {}),
    () => entries.updateMemo("entry", { memo: null }),
    () => entries.confirm("entry"),
    () => entries.delete("entry"),
  ]) {
    await assert.rejects(async () => call(), /idempotency/i);
  }
  assert.equal(requests.length, 0);

  const body = { period_unlock_password: "test-only" };
  await entries.confirm("entry", {
    body,
    headers: { "IdEmPotEnCy-kEy": "confirm-1" },
  });
  assert.equal(requests[0].headers["idempotency-key"], "confirm-1");
  assert.deepEqual(JSON.parse(requests[0].body), body);
});

test("missing inputs, unsafe IDs and unsupported keys fail before fetch", async () => {
  const { client, requests } = capture();
  for (const call of [
    () => client.customers.get(),
    () => client.customers.delete(".."),
    () => client.customers.create(),
    () => client.customers.update("customer"),
    () => client.reports.getBalanceSheet(),
    () => client.attachments.download("file"),
    () => client.attachments.delete("file"),
    () => client.customers.list({ headers: { "X-Trace": "test" } }),
    () => client.customers.list({ limit: 10, idempotencyKey: "read" }),
    () => client.customers.list({}, { idempotencyKey: "invalid" }),
    () =>
      client.customers.get("one", {
        headers: { "Idempotency-Key": "invalid" },
      }),
  ]) {
    await assert.rejects(async () => call(), TypeError);
  }
  assert.equal(requests.length, 0);
});

test("dataset CSV, binary attachments and API errors retain their response types", async () => {
  const csv = "name\nExample\n";
  const { client } = capture((url) => {
    if (url.pathname.endsWith("/data")) {
      assert.equal(url.searchParams.get("format"), "csv");
      return new Response(csv, { headers: { "Content-Type": "text/csv" } });
    }
    if (url.pathname.endsWith("/file/download"))
      return new Response(Uint8Array.of(0, 255));
    return Response.json(
      { code: "not_found", message: "Missing file" },
      { status: 404 },
    );
  });
  assert.equal(await client.datasets.query("sales", { format: "csv" }), csv);
  assert.deepEqual(
    await client.attachments.download("file", record),
    Uint8Array.of(0, 255).buffer,
  );
  await assert.rejects(
    client.attachments.download("missing", record),
    (error) => {
      assert.ok(error instanceof BackfillApiError);
      assert.equal(error.status, 404);
      assert.equal(error.code, "not_found");
      return true;
    },
  );
});

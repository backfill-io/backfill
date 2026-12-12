// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import assert from "node:assert/strict";
import test from "node:test";
import { BackfillApiClient, BackfillApiError } from "../dist/index.js";

function clientWith(fetch) {
  return new BackfillApiClient({
    token: "test-token",
    baseUrl: "https://example.test",
    fetch,
  });
}

test("CSV pages preserve quoted text, line breaks and paging parameters", async () => {
  const csv = 'id,name\r\n1,"A, B"\r\n';
  const client = clientWith((url, { headers }) => {
    assert.equal(url.pathname, "/v1/datasets/view%2Fone/data");
    assert.deepEqual(Object.fromEntries(url.searchParams), {
      format: "csv",
      limit: "1",
      offset: "2",
    });
    assert.match(headers.Accept, /text\/csv/);
    assert.match(headers.Accept, /application\/json/);
    return new Response(csv, {
      headers: { "Content-Type": "text/csv; charset=utf-8" },
    });
  });
  const page = await client.operation("queryDatasetData", {
    path: { id: "view/one" },
    query: { format: "csv", limit: 1, offset: 2 },
  });
  assert.equal(page, csv);
});

test("the dataset default format is JSON", async () => {
  const pagination = { total_count: 0, limit: 100, offset: 0, has_more: false };
  const expected = {
    object: "dataset_query",
    data: [],
    pagination,
    meta: pagination,
  };
  const client = clientWith(() => Response.json(expected));
  const page = await client.operation("queryDatasetData", {
    path: { id: "view" },
  });
  assert.deepEqual(page, expected);
});

test("attachment downloads preserve arbitrary bytes, even with a text media type", async () => {
  const bytes = new Uint8Array([0, 255, 137, 13, 10]);
  for (const type of [
    "application/pdf",
    "text/csv",
    "application/octet-stream",
  ]) {
    const client = clientWith(
      () => new Response(bytes, { headers: { "Content-Type": type } }),
    );
    const body = await client.operation("downloadAttachment", {
      path: { id: "file" },
      query: { record_type: "invoice", record_id: "invoice" },
    });
    assert.ok(body instanceof ArrayBuffer);
    assert.deepEqual(new Uint8Array(body), bytes);
  }
});

test("CSV and attachment errors retain the JSON API error", async () => {
  const error = { status: "error", code: "not_found", message: "Not found" };
  const client = clientWith(() => Response.json(error, { status: 404 }));
  for (const [operation, query] of [
    ["queryDatasetData", { format: "csv" }],
    ["downloadAttachment", { record_type: "invoice", record_id: "missing" }],
  ]) {
    await assert.rejects(
      client.operation(operation, { path: { id: "missing" }, query }),
      (err) => {
        assert.ok(err instanceof BackfillApiError);
        assert.equal(err.status, 404);
        assert.equal(err.code, "not_found");
        assert.deepEqual(err.body, error);
        return true;
      },
    );
  }
});

test("report dimensions are encoded using nested query keys", async () => {
  const client = clientWith((url) => {
    assert.deepEqual(Object.fromEntries(url.searchParams), {
      as_of_date: "2026-05-31",
      "dimensions[location]": "West & North",
      "dimensions[class]": "Retail",
    });
    return Response.json({});
  });
  await client.operation("getBalanceSheet", {
    query: {
      as_of_date: "2026-05-31",
      dimensions: { location: "West & North", class: "Retail" },
    },
  });
});

test("journal confirmations send the idempotency key and optional JSON body", async () => {
  const body = { period_unlock_password: "synthetic" };
  const client = clientWith((url, init) => {
    assert.equal(url.pathname, "/v1/journal_entries/entry/confirm");
    assert.equal(init.headers["Idempotency-Key"], "confirm-entry");
    assert.deepEqual(JSON.parse(init.body), body);
    return Response.json({});
  });
  await client.operation("confirmJournalEntry", {
    path: { id: "entry" },
    idempotencyKey: "confirm-entry",
    body,
  });
});

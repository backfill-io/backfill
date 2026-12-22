// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import assert from "node:assert/strict";
import test from "node:test";
import {
  BackfillApiClient,
  BackfillApiError,
  operationAliases,
  operations,
} from "../dist/index.js";

function clientWith(fetch, headers) {
  return new BackfillApiClient({
    token: "test-token",
    baseUrl: "https://example.test",
    fetch,
    headers,
  });
}

test("operator login strips inherited credentials and review uses only the short session", async () => {
  const login = {
    tenant_id: "company",
    email: "review@example.test",
    password: "fixture",
  };
  const token = "bfo_fixture";
  const config = {
    baseUrl: "https://example.test/team",
    fetch(url, init) {
      assert.equal(init.redirect, "error");
      assert.equal(init.credentials, "omit");
      assert.equal(init.cache, "no-store");
      assert.equal(init.headers.has("Cookie"), false);
      if (init.method === "POST") {
        assert.equal(url.pathname, "/team/v1/operator/session");
        assert.equal(init.headers.has("Authorization"), false);
        assert.deepEqual(JSON.parse(init.body), login);
        return Response.json({ data: { token } }, { status: 201 });
      }
      assert.equal(init.headers.get("Authorization"), `Bearer ${token}`);
      return Response.json(url.pathname);
    },
  };
  const session = await BackfillApiClient.createOperatorSession(config, login);
  const client = new BackfillApiClient({
    ...config,
    token: "api-key",
    headers: { Authorization: "other", Cookie: "cookie" },
  });
  assert.deepEqual(await client.operator.createSession(login), session);
  await assert.rejects(client.proposalBatches.list(), /operator session/);
  const reviewer = new BackfillApiClient({
    ...config,
    token: session.data.token,
  });
  assert.equal(
    await reviewer.proposalBatches.getEvidence("one/a", "two/b"),
    "/team/v1/proposal_batches/one%2Fa/evidence/two%2Fb",
  );
  await assert.rejects(reviewer.proposalBatches.getEvidence("one"), /item_id/);
  await assert.rejects(reviewer.accounts.list(), /operator session/);
  await assert.rejects(reviewer.request("GET", "/other"), /operator session/);
  await assert.rejects(
    reviewer.proposalBatches.execute("one", {}),
    /Idempotency-Key/,
  );
  assert.equal(
    await reviewer.operator.deleteSession(),
    "/team/v1/operator/session",
  );
  await assert.rejects(
    BackfillApiClient.createOperatorSession(
      { ...config, baseUrl: "http://example.test" },
      login,
    ),
    /HTTPS/,
  );
});

test("constructor rejects malformed or ambiguous base URLs before fetch", () => {
  for (const baseUrl of [
    undefined,
    "",
    " \t ",
    "/relative/path",
    "https:example.test",
    "https:///example.test",
    "https://example.test:bad-port",
    "https://bad host.test",
    "ftp://example.test",
    "https://user:secret@example.test",
    "https://example.test?token=secret",
    "https://example.test/path#fragment",
    "https://example.test/?",
    "https://example.test/#",
  ]) {
    assert.throws(() => new BackfillApiClient({ baseUrl, token: "example" }), {
      name: "TypeError",
      message: /baseUrl/,
    });
  }
});

test("constructor rejects missing or blank tokens", () => {
  for (const token of [undefined, null, "", " \t\n "]) {
    assert.throws(
      () => new BackfillApiClient({ baseUrl: "https://example.test", token }),
      { name: "TypeError", message: /token/ },
    );
  }
});

test("constructor trims credentials and URLs, preserves path prefixes and copies headers", async () => {
  for (const prefix of [
    "https://example.test/teams/one",
    "http://127.0.0.1:4000",
  ]) {
    const headers = { "X-Client": "original" };
    const client = new BackfillApiClient({
      baseUrl: `  ${prefix}/// \n`,
      token: "  example \n",
      headers,
      fetch(url, init) {
        assert.equal(url.href, `${prefix}/v1/accounts?page=2`);
        assert.equal(init.headers.get("Authorization"), "Bearer example");
        assert.equal(init.headers.get("X-Client"), "original");
        assert.equal(init.headers.has("X-Late"), false);
        return Response.json({});
      },
    });
    headers["X-Client"] = "changed";
    headers["X-Late"] = "added";
    await client.operation("listAccounts", { query: { page: 2 } });
  }
});

test("pre-release names preserve the same URL and method as canonical operations", async () => {
  const client = clientWith((url, init) =>
    Response.json([url.pathname, init.method]),
  );
  assert.equal(operationAliases.listAccount, "listAccounts");
  assert.equal(operationAliases.mark_paidInvoice, "markPaidInvoice");
  for (const [previous, current] of Object.entries(operationAliases)) {
    assert(!Object.hasOwn(operations, previous));
    const options = previous.startsWith("list")
      ? undefined
      : { path: { id: "1" } };
    assert.deepEqual(
      await client.operation(previous, options),
      await client.operation(current, options),
    );
  }
  await assert.rejects(client.operation("toString"), /Unknown operation/);
});

test("invalid keys are rejected using the server's visible ASCII and length limits", async () => {
  const client = clientWith(() => assert.fail("unexpected request"));
  for (const value of ["a, b", "a\tb", "é", "a".repeat(256)]) {
    await assert.rejects(
      client.operation("createCustomer", {
        body: { name: "Example" },
        headers: { "IDEMPOTENCY-KEY": value },
      }),
      /visible ASCII/,
    );
  }
});

test("default fetch is read after construction and called on the global object", async (t) => {
  const client = clientWith();
  t.mock.method(globalThis, "fetch", function (url) {
    assert.equal(this, globalThis);
    assert.equal(url.pathname, "/v1/accounts");
    return Response.json({ data: [] });
  });

  const accounts = await client.operation("listAccounts");
  assert.deepEqual(accounts, { data: [] });
});

test("an injected fetch is still called without a client receiver", async () => {
  const client = clientWith(function () {
    assert.equal(this, undefined);
    return Response.json({});
  });
  await client.operation("listAccounts");
});

test("headers merge case-insensitively and the configured token wins", async () => {
  const { signal } = new AbortController();
  const client = clientWith(
    (_url, init) => {
      assert.equal(init.signal, signal);
      assert.deepEqual(Object.fromEntries(init.headers), {
        accept: "application/vnd.example+json",
        authorization: "Bearer test-token",
        "content-type": "application/json; charset=utf-8",
        "x-client": "override",
      });
      return Response.json({});
    },
    { accept: "*/*", authorization: "stale", "X-Client": "default" },
  );
  await client.operation("createCustomer", {
    body: { name: "Example" },
    headers: {
      ACCEPT: "application/vnd.example+json",
      AUTHORIZATION: "also stale",
      "content-type": "application/json; charset=utf-8",
      "x-client": "override",
    },
    signal,
  });
});

test("blank idempotency keys reject the write before sending it", async () => {
  const client = clientWith(() => assert.fail("unexpected request"));
  for (const idempotencyKey of ["", " \t "]) {
    await assert.rejects(
      client.operation("createCustomer", {
        body: { name: "Example" },
        idempotencyKey,
      }),
      { name: "TypeError", message: "idempotencyKey must not be blank" },
    );
  }
});

test("default and per-request idempotency headers reject blank or conflicting values", async () => {
  const noRequest = () => assert.fail("unexpected request");
  const client = clientWith(noRequest);
  const body = { name: "Example" };
  for (const name of [
    "idempotency-key",
    "IDEMPOTENCY-KEY",
    "iDempotency-Key",
  ]) {
    const headers = { [name]: " \t " };
    await assert.rejects(
      client.operation("createCustomer", { body, headers }),
      /must not be blank/,
    );
    await assert.rejects(
      clientWith(noRequest, headers).operation("createCustomer", { body }),
      /must not be blank/,
    );
  }
  for (const options of [
    { idempotencyKey: "a", headers: { "idempotency-key": "b" } },
    { headers: { "Idempotency-Key": "a", "IDEMPOTENCY-KEY": "b" } },
  ]) {
    await assert.rejects(
      client.operation("createCustomer", { body, ...options }),
      /Conflicting Idempotency-Key/,
    );
  }
  const keyed = clientWith(noRequest, { "idempotency-key": "default" });
  await assert.rejects(
    keyed.operation("createCustomer", { body, idempotencyKey: "override" }),
    /Conflicting Idempotency-Key/,
  );
});

test("required idempotency accepts any casing and collapses matching values", async () => {
  const path = { id: "entry" };
  const client = clientWith((_url, { headers }) => {
    assert.equal(headers.get("Idempotency-Key"), "confirm");
    return Response.json({});
  });
  const headers = { "iDeMpotency-Key": "confirm" };
  await client.operation("confirmJournalEntry", { path, headers });
  await client.operation("confirmJournalEntry", {
    path,
    headers,
    idempotencyKey: "confirm",
  });
});

test("generated operations enforce required and unsupported keys while raw requests remain available", async () => {
  const client = clientWith(() => assert.fail("unexpected request"));
  const path = { id: "example" };
  await assert.rejects(
    client.operation("confirmJournalEntry", { path }),
    /Idempotency-Key is required/,
  );
  await assert.rejects(
    client.operation("listAccounts", { idempotencyKey: "a" }),
    /not supported/,
  );
  await assert.rejects(
    client.operation("updateCustomer", {
      path,
      body: {},
      headers: { "IDEMPOTENCY-KEY": "a" },
    }),
    /not supported/,
  );
  const raw = clientWith((_url, { headers }) => {
    assert.equal(headers.get("idempotency-key"), "example");
    return new Response(null, { status: 204 });
  });
  assert.equal(
    await raw.request("POST", "/custom", { idempotencyKey: "example" }),
    undefined,
  );
});

test("missing or unsafe path parameters never reach fetch", async () => {
  const client = clientWith(() => assert.fail("unexpected request"));
  for (const path of [
    undefined,
    {},
    { other: "id" },
    ...["", "  ", ".", "..", "{id}", null].map((id) => ({ id })),
  ]) {
    await assert.rejects(
      client.operation("deleteCustomer", { path }),
      /path parameter: id/,
    );
  }
  await assert.rejects(client.operation("constructor"), /Unknown operation/);
  await assert.rejects(
    client.request("GET", "other.test/path"),
    /must begin with/,
  );
});

test("invalid JSON retains the raw body and response metadata, even on 2xx", async () => {
  for (const [status, body] of [
    [502, "<html>"],
    [500, ""],
    [200, ""],
    [200, "{"],
  ]) {
    const response = new Response(body, {
      status,
      headers: {
        "Content-Type": "application/problem+json; charset=utf-8",
        "X-Request-Id": "trace",
      },
    });
    const client = clientWith(() => response);
    await assert.rejects(client.operation("listAccounts"), (error) => {
      assert.ok(error instanceof BackfillApiError);
      assert.equal(error.status, status);
      assert.equal(error.body, body);
      assert.equal(error.response, response);
      assert.equal(error.requestId, "trace");
      assert.equal("code" in error, false);
      assert.equal(
        error.message,
        status === 200 ? "Invalid JSON response (HTTP 200)" : `HTTP ${status}`,
      );
      return true;
    });
  }
});

test("JSON errors prefer body fields and omit absent optional properties", async () => {
  const client = clientWith(() =>
    Response.json(
      { code: "invalid", message: "Check request", request_id: "from-body" },
      {
        status: 400,
        statusText: "Bad Request",
        headers: { "X-Request-Id": "from-header" },
      },
    ),
  );
  await assert.rejects(client.operation("listAccounts"), {
    name: "BackfillApiError",
    message: "Check request",
    requestId: "from-body",
    code: "invalid",
  });
  const missing = clientWith(() => Response.json({}, { status: 502 }));
  await assert.rejects(missing.operation("listAccounts"), (error) => {
    assert.ok(error instanceof BackfillApiError);
    assert.equal(error.message, "HTTP 502");
    assert.equal("requestId" in error, false);
    assert.equal("code" in error, false);
    return true;
  });
});

test("writes with optional idempotency still allow the key to be omitted", async () => {
  const client = clientWith((_url, { headers }) => {
    assert.equal(new Headers(headers).has("Idempotency-Key"), false);
    return Response.json({});
  });
  await client.operation("createCustomer", { body: { name: "Example" } });
});

test("CSV pages preserve quoted text, line breaks and paging parameters", async () => {
  const csv = 'id,name\r\n1,"A, B"\r\n';
  const client = clientWith((url, { headers }) => {
    assert.equal(url.pathname, "/v1/datasets/view%2Fone/data");
    assert.deepEqual(Object.fromEntries(url.searchParams), {
      format: "csv",
      limit: "1",
      offset: "2",
    });
    assert.match(headers.get("Accept"), /text\/csv/);
    assert.match(headers.get("Accept"), /application\/json/);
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
    assert.equal(init.headers.get("Idempotency-Key"), "confirm-entry");
    assert.equal(init.headers.get("Content-Type"), "application/json");
    assert.deepEqual(JSON.parse(init.body), body);
    return Response.json({});
  });
  await client.operation("confirmJournalEntry", {
    path: { id: "entry" },
    idempotencyKey: "confirm-entry",
    body,
  });
});

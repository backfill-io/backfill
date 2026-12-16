// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import path from "node:path";

const packageRoot = new URL("../", import.meta.url);
const tsc = createRequire(import.meta.url).resolve("typescript/bin/tsc");
const cwd = mkdtempSync(path.join(tmpdir(), "backfill-client-consumer-"));
const consumer = { cwd, stdio: "inherit" };
try {
  execFileSync("npm", ["pack", "--pack-destination", cwd], {
    cwd: packageRoot,
    stdio: "inherit",
  });
  const [archive] = readdirSync(cwd);
  writeFileSync(
    path.join(cwd, "package.json"),
    '{"private":true,"type":"module"}',
  );
  execFileSync(
    "npm",
    [
      "install",
      "--offline",
      "--ignore-scripts",
      "--no-audit",
      "--no-fund",
      `./${archive}`,
    ],
    consumer,
  );

  for (const file of ["LICENSE", "NOTICE"]) {
    assert(
      !existsSync(new URL(file, packageRoot)),
      `postpack left ${file} behind`,
    );
    assert.deepEqual(
      readFileSync(
        path.join(cwd, "node_modules/@backfill-io/api-client", file),
      ),
      readFileSync(new URL(`../../${file}`, packageRoot)),
    );
  }

  writeFileSync(
    path.join(cwd, "consumer.mts"),
    `import { BackfillApiClient, type ComponentSchemas, operations, resourceOperations } from "@backfill-io/api-client";
import { operations as generated } from "@backfill-io/api-client/generated";
// Leave the return type inferred so declaration emit has to name the empty variant.
export function firstDetail(bill: ComponentSchemas["VendorBillRecord"]) {
  return bill.lines?.[0]?.detail;
}
if (operations !== generated) {
  throw new Error("Invalid client exports");
}
const client = new BackfillApiClient({
  token: "test", baseUrl: "https://example.test",
  fetch: async (url, init) => {
    const request = new Request(url, init);
    if (request.headers.get("authorization") !== "Bearer test" || new URL(request.url).pathname !== "/v1/accounts") {
      throw new Error("Unexpected request");
    }
    return Response.json({ data: [] });
  }
});
export const customers = client.customers;
export const query = client.datasets.query;
export const listAccounts = client.accounts.list;
export function createCustomer(name: string) {
  return customers.create({ name });
}
const accounts = await listAccounts({ limit: 5 });
const legacy = await client.operation("listAccounts", { query: { limit: 5 } });
if (accounts.data.length !== 0 || legacy.data.length !== 0) throw new Error("Unexpected response");
const ids = Object.values(resourceOperations).flatMap(Object.values);
if (ids.length !== Object.keys(operations).length || new Set(ids).size !== ids.length) {
  throw new Error("Incomplete resource methods");
}
for (const [name, methods] of Object.entries(resourceOperations)) {
  const group = client[name as keyof typeof resourceOperations];
  for (const method of Object.keys(methods)) {
    if (typeof Reflect.get(group, method) !== "function") throw new Error(name + "." + method);
  }
}`,
  );
  for (const resolution of ["bundler", "node16", "nodenext"]) {
    execFileSync(
      process.execPath,
      [
        tsc,
        "--declaration",
        "--noEmitOnError",
        "--strict",
        "--exactOptionalPropertyTypes",
        "--noUncheckedIndexedAccess",
        "--isolatedModules",
        "--verbatimModuleSyntax",
        "--target",
        "ES2022",
        "--module",
        resolution === "bundler" ? "ESNext" : resolution,
        "--moduleResolution",
        resolution,
        "consumer.mts",
      ],
      consumer,
    );
  }
  // Consumers without strictNullChecks must see the same positional arguments.
  execFileSync(
    process.execPath,
    [
      tsc,
      "--noEmit",
      "--module",
      "nodenext",
      "--target",
      "ES2022",
      "consumer.mts",
    ],
    consumer,
  );
  execFileSync(process.execPath, ["consumer.mjs"], consumer);
} finally {
  rmSync(cwd, { recursive: true, force: true });
}

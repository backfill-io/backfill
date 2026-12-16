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
import { tmpdir } from "node:os";
import path from "node:path";

const cwd = mkdtempSync(path.join(tmpdir(), "backfill-client-consumer-"));
const consumer = { cwd, stdio: "inherit" };
try {
  execFileSync("npm", ["pack", "--pack-destination", cwd], {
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
    assert(!existsSync(file), `postpack left ${file} behind`);
    assert.deepEqual(
      readFileSync(
        path.join(cwd, "node_modules/@backfill-io/api-client", file),
      ),
      readFileSync(`../../${file}`),
    );
  }

  writeFileSync(
    path.join(cwd, "consumer.mts"),
    `import { BackfillApiClient, operations } from "@backfill-io/api-client";
import { operations as generated } from "@backfill-io/api-client/generated";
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
const accounts = await client.operation("listAccounts");
if (accounts.data.length !== 0) throw new Error("Unexpected response");`,
  );
  for (const resolution of ["bundler", "node16", "nodenext"]) {
    execFileSync(
      "tsc",
      [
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
  execFileSync(process.execPath, ["consumer.mjs"], consumer);
} finally {
  rmSync(cwd, { recursive: true, force: true });
}

// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const generator = fileURLToPath(
  new URL("../scripts/generate-openapi-client.mjs", import.meta.url),
);

function fixture(t) {
  const cwd = mkdtempSync(path.join(tmpdir(), "backfill-generator-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const run = (args, env = {}) =>
    spawnSync(process.execPath, [generator, ...args], {
      cwd,
      encoding: "utf8",
      env: { ...process.env, ...env },
    });
  return { cwd, run };
}

test("generates deterministic declarations and operation metadata from paths relative to the caller", (t) => {
  const { cwd, run } = fixture(t);
  const header = { in: "header", name: "Idempotency-Key" };
  const spec = {
    components: {
      schemas: {
        Data: { type: "object", additionalProperties: false },
        Check: {
          type: "object",
          properties: {
            data: { type: "object", additionalProperties: true },
            check: { type: "object", maxProperties: 0 },
            labels: {
              type: "object",
              additionalProperties: { type: "string" },
            },
          },
        },
      },
    },
    paths: {
      "/example": {
        get: { operationId: "read" },
        post: { operationId: "data", parameters: [header] },
        put: {
          operationId: "check",
          deprecated: true,
          parameters: [{ ...header, required: true }],
        },
      },
    },
  };
  writeFileSync(path.join(cwd, "spec.json"), JSON.stringify(spec));
  const args = ["--input", "spec.json", "--output", "nested/api.ts"];
  const generated = run(args, { LC_ALL: "en_US.UTF-8" });
  assert.equal(generated.status, 0, generated.stderr);
  const checked = run([...args, "--check"], { LC_ALL: "cs_CZ.UTF-8" });
  assert.equal(checked.status, 0, checked.stderr);

  const output = readFileSync(path.join(cwd, "nested/api.ts"), "utf8");
  assert.match(output, /Data: EmptyObject;/);
  assert.match(output, /check\?: EmptyObject;/);
  assert.match(output, /data\?: Record<string, unknown>;/);
  assert.match(output, /labels\?: Record<string, string>;/);
  assert.match(output, /\/\*\* @deprecated \*\/\n {2}check: \{\n/);
  assert.match(output, /check: \{ method: "PUT".*idempotency: "required"/);
  assert.match(output, /data: \{ method: "POST".*idempotency: "optional"/);
  assert.doesNotMatch(output, /read: \{ method: .*idempotency/);
});

test("requires values for generator options before loading the spec", (t) => {
  const { run } = fixture(t);
  for (const flag of ["--input", "--output", "--url"]) {
    for (const args of [[flag], [flag, "--check"]]) {
      const result = run(args);
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, new RegExp(`${flag} requires a value`));
    }
  }
});

test("retains Mix startup errors and separates compiler output from the spec", (t) => {
  const { cwd, run } = fixture(t);
  const args = ["--output", "api.ts"];
  const missing = run(args, { PATH: cwd });
  assert.notEqual(missing.status, 0);
  assert.match(missing.stderr, /mix ENOENT/);

  writeFileSync(
    path.join(cwd, "mix"),
    `#!/bin/sh
echo 'warning: {compiler output}'
echo '{"info":{"version":"test"}}' > "$BACKFILL_OPENAPI_OUTPUT"
`,
    { mode: 0o755 },
  );
  const generated = run(args, { PATH: cwd });
  assert.equal(generated.status, 0, generated.stderr);
  assert.match(readFileSync(path.join(cwd, "api.ts"), "utf8"), /OpenAPI test/);
});

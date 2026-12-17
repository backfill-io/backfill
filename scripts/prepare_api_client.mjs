// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
import { execFileSync } from "node:child_process";
import { copyFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";

const client = new URL("../packages/api-client/", import.meta.url);
const notices = ["LICENSE", "NOTICE"];

if (process.argv[2] === "--cleanup") {
  for (const file of notices) rmSync(new URL(file, client), { force: true });
} else {
  // Both npm pack and npm publish must build from a clean output directory.
  const require = createRequire(new URL("package.json", client));
  const tsc = require.resolve("typescript/bin/tsc");
  rmSync(new URL("dist", client), { recursive: true, force: true });
  execFileSync(process.execPath, [tsc, "--noEmitOnError"], {
    cwd: client,
    stdio: "inherit",
  });
  for (const file of notices) {
    copyFileSync(new URL(`../${file}`, import.meta.url), new URL(file, client));
  }
}

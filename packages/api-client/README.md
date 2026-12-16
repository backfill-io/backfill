# Backfill REST API Client

`@backfill-io/api-client` provides a generated TypeScript client for the
public Backfill REST API. It ships ES modules and type declarations for
Node.js 18+ and browsers with Fetch.

## Install

```bash
npm install @backfill-io/api-client
```

## Usage

```ts
import { BackfillApiClient } from "@backfill-io/api-client";

const client = new BackfillApiClient({
  token: process.env.BACKFILL_API_TOKEN!,
  baseUrl: process.env.BACKFILL_PUBLIC_URL!,
});

const accounts = await client.operation("listAccounts", {
  query: { limit: 50, page: 1 },
});
```

`baseUrl` must be an absolute HTTP or HTTPS URL for your Backfill instance.
It can include a path prefix. Omit credentials, query strings and fragments.
The constructor trims the URL and token, rejects a blank token and copies
the supplied default headers. Keep long-lived API tokens on the server.
The client reads the global `fetch` at request time unless you pass a
custom `fetch` to the constructor.

Omit options when an operation has no required inputs, for example
`await client.operation("listAccounts")`. List operation IDs are plural and
the invoice action is `markPaidInvoice`. The earlier singular IDs and
`mark_paidInvoice` still work with `client.operation()`. The exported
`operationAliases` maps those names to the current OpenAPI IDs. Use current
IDs when indexing `operations` or the generated types.

## Requests and errors

Per-request headers override constructor defaults case-insensitively.
The configured token always supplies the Authorization header. For writes
that support idempotency, send a single key through `idempotencyKey` or an
`Idempotency-Key` header. The client rejects conflicting keys, blanks and
keys outside the server limit of 1–255 visible ASCII characters. Keys on
unsupported operations and missing or empty path parameters fail before Fetch.

HTTP failures throw `BackfillApiError` with `status`, `response`, `body` and,
when available, `code` and `requestId`. If a JSON response is malformed or
empty, the error retains the raw text, even for a 200 response. Statuses
204 and 205 return `undefined`.

## Dataset pages and files

The dataset query returns a JSON object by default. With `format: "csv"`
the client returns the page as a string, including its header row. A format
chosen at runtime gives a union type. Narrow it with `typeof result === "string"`.

```ts
const path = { id: datasetId };
const page = await client.operation("queryDatasetData", {
  path,
  query: { limit: 10, offset: 20 },
});
console.log(page.pagination.total_count);

const csv = await client.operation("queryDatasetData", {
  path,
  query: { format: "csv", limit: 10, offset: 20 },
});
```

`downloadAttachment` returns an `ArrayBuffer` for every file type. API
errors still throw `BackfillApiError` with the parsed JSON error in `body`.

## Creating customers and vendors

Reuse the same key when retrying the same create request.

```ts
await client.operation("createCustomer", {
  body: { name: "Example Inc." },
  idempotencyKey: "customer-import-0001",
});
```

Set `tax_ids` when creating a customer or vendor. The API also accepts
`tax_exempt_status`, `tax_exempt_reason` and `tax_exemption_certificate` when
creating a customer. These fields are create-only. On update, an explicit
`tax_exempt` boolean sets the customer's exemption status to `exempt` or
`none`. Omit it to preserve the current status. Send `category_ids: []` to
clear a customer's or vendor's categories.

## Other writes

- Supply an ISO 8601 `occurred_at` timestamp when creating a payment.
- Omit `allocations` to preserve a bill payment's allocations. To replace
  them, provide a nonempty list.
- Vendor bills and sales receipts start in draft. Use their lifecycle
  operations to change approval status.
- To void a deposit, send only `{ status: "void" }`. Send edits separately.
- Creating an item with account IDs from your tenant needs `finance:write`.
  Editing or deleting an item also needs `finance:read`.
  When editing an item, provide any missing account IDs. Sold items need
  `revenue_account_id`, purchased items without inventory tracking need
  `expense_account_id`, and tracked goods need `asset_account_id` and
  `cogs_account_id`. Root inventory quantities and per-location values
  are separate.

## Journal writes

Pass a unique `idempotencyKey` when creating, updating, confirming, editing
the memo of, or deleting a journal entry. Reuse the key only to retry the
same request. Create, update and confirm accept an optional write-only
`period_unlock_password` in the body.

```ts
await client.operation("confirmJournalEntry", {
  path: { id: entryId },
  idempotencyKey: "confirm-entry-0001",
});
```

## Contributing

From the repository root, regenerate `src/generated/openapi.ts` from the
OpenAPI builder and run the client checks.

```bash
pnpm --filter @backfill-io/api-client generate
pnpm --filter @backfill-io/api-client check:generated
pnpm --filter @backfill-io/api-client test
pnpm --filter @backfill-io/api-client test:pack
```

To use a saved spec, pass `--input`. Both `--input` and `--output` resolve
relative paths from the generator's working directory. With a pnpm filter,
that directory is `packages/api-client`. This example reads a file at the
repository root.

```bash
pnpm --filter @backfill-io/api-client generate --input "$PWD/openapi.json"
```

The pack check installs a fresh archive in an isolated project, runs the
client and emits declarations for a library that uses the client. To run
the same check directly, use `node packages/api-client/scripts/check-package.mjs`
from the repository root.

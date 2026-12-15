# Backfill REST API Client

`@backfill-io/api-client` is the generated TypeScript client surface for the
public Backfill REST API.

The generated operation map and request/response types live in
`src/generated/openapi.ts`. Refresh them from the current OpenAPI builder:

```bash
pnpm --filter @backfill-io/api-client generate
```

The generator can also read a saved OpenAPI JSON file:

```bash
pnpm --filter @backfill-io/api-client generate --input ./openapi.json
```

## Usage

```ts
import { BackfillApiClient } from "@backfill-io/api-client";

const client = new BackfillApiClient({
  token: process.env.BACKFILL_API_TOKEN!,
  baseUrl: process.env.BACKFILL_PUBLIC_URL!,
});

const accounts = await client.operation("listAccount", {
  query: { limit: 50, page: 1 },
});
```

`baseUrl` is required and uses the same origin as your Backfill web UI.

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

Use `idempotencyKey` to retry a mutating `POST` request safely. The client
rejects empty or whitespace-only keys before sending the request.

```ts
await client.operation("createCustomer", {
  body: { name: "Example Inc." },
  idempotencyKey: "customer-import-0001",
});
```

Set `tax_ids` when creating a customer or vendor. The API also accepts
`tax_exempt_status`, `tax_exempt_reason` and `tax_exemption_certificate` when
creating a customer. The update endpoints ignore these fields.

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

Run `pnpm --filter @backfill-io/api-client test` to build the client, check
the TypeScript contracts and test response handling with a local fetch stub.

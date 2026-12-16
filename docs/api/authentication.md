# API Authentication

Backfill REST API routes live on the API host under `/v1`.

- Base URL: your instance origin plus `/v1` (for example, `https://books.example.com/v1`).
- Local development base URL: `http://api.localhost:4000/v1`
- Authentication scheme: `Authorization: Bearer <api_token>`

API tokens are tenant-bound credentials. They use the `bf_live_` prefix and are
stored by SHA-256 hash; the plaintext token is not recoverable after creation.

```bash
curl https://books.example.com/v1/accounts \
  -H "Authorization: Bearer bf_live_..."
```

## Token Lifecycle

API tokens may have:

- `expires_at` - nullable. A token with no expiration remains valid until revoked.
- `last_used_at` - updated during authentication, throttled to at most once per hour.
- `revoked_at` - set when a token is revoked. Revoked tokens are rejected and retained as an audit anchor.

Expired and revoked tokens return `401 unauthorized`.

## Scopes

Scopes restrict what the token can do. Route-level scope checks return a
standard `403 forbidden` envelope when the token is authenticated but lacks the
required scope.

The Settings API-key UI exposes these direct grants today:
`finance:read`, `finance:write`, `reports:read`, and `extensions:deploy`.
Other permissions below are policy-layer permissions that are derived from a
direct grant or may exist on API-client records provisioned outside the Settings
UI.

Common permissions:

| Permission | How obtained | Use |
| --- | --- | --- |
| `finance:read` | Direct API-key grant | Read finance resources such as customers, vendors, invoices, accounts, and transactions. |
| `finance:write` | Direct API-key grant | Create, update, void, delete, or otherwise mutate finance resources. Also derives `ledger:write`. |
| `ledger:read` | Derived from `finance:read` | Read journal entries and ledger activity. |
| `ledger:write` | Derived from `finance:write` | Journal write routes accept either `finance:write` or `ledger:write` (`x-backfill-scope-mode` is `any`). |
| `reports:read` | Direct API-key grant | Generate and export reports and saved datasets. |
| `banking:read` | Policy permission; not exposed in the Settings API-key UI | Read bank accounts. Bank transaction reads use `finance:read`. |
| `banking:write` | Policy permission; not exposed in the Settings API-key UI | Request a bank account sync. Transaction categorization and reconciliation use `finance:write`. |
| `connectors:read` | Derived from `extensions:deploy` or provisioned outside the Settings UI | Read connector, extension, and outbound webhook configuration. |
| `connectors:write` | Derived from `extensions:deploy` or provisioned outside the Settings UI | Mutate connector, extension, and outbound webhook configuration. |
| `extensions:deploy` | Direct API-key grant | Deploy and promote extensions. This also grants connector read/write permissions through the permission map. |

Wildcards are supported by the authorization layer. For example, `finance:*`
satisfies both `finance:read` and `finance:write`, and `*` satisfies any scope.

Some direct grants also provide derived permissions. `finance:read` grants
`ledger:read`, `finance:write` grants `ledger:write`, and `extensions:deploy`
grants connector read/write permissions. OpenAPI `x-backfill-required-scopes`
documents the route-level token grant that the endpoint accepts; Ash resource
policies may consume derived permissions internally. Endpoints that require an
exact grant, such as live extension deploy, document that mode in the OpenAPI
`x-backfill-scope-mode` extension.

Creating an item requires only `finance:write`, including when you supply
account IDs from the same tenant. Updating or deleting an item first loads
the existing record and requires both `finance:read` and `finance:write`.

## Idempotent POST Requests

All authenticated `/v1` `POST` requests accept `Idempotency-Key`.

```bash
curl https://books.example.com/v1/customers \
  -H "Authorization: Bearer bf_live_..." \
  -H "Idempotency-Key: cust-import-2026-07-02-0001" \
  -H "Content-Type: application/json" \
  -d '{"name":"Acme Inc."}'
```

Behavior:

- Keys are scoped to the API client.
- Keys must contain 1–255 visible ASCII bytes (`0x21`–`0x7E`) after trimming.
  Embedded whitespace, control characters, and non-ASCII bytes are rejected with
  `400 invalid_idempotency_key`.
- Completed responses are retained for 24 hours.
- A retry with the same method, path, query string, content type, and body replays the stored response with `idempotency-replayed: true`.
- The first completed response includes `idempotency-replayed: false`.
- Reusing the key for a different request returns `409 idempotency_key_conflict`.
- Retrying while the first request is still processing returns `409 idempotency_key_in_progress`.

## Journal Entry Writes

Send a distinct `Idempotency-Key` for each manual journal command. This header
is required for create, draft update, confirmation, memo update and draft
deletion. A missing key returns `422 validation_error`. Reuse the key only
when retrying the same command. The POST response replay rules above cover
create and confirmation.

Create a journal with `entry_date` and at least two `lines`. Each line needs
an `account_id` and a positive debit or credit. The totals must balance. The
default status is `draft`. To post immediately, set `status` to `posted`.
To post an existing draft, use `POST /v1/journal_entries/:id/confirm`.

Create, draft update and confirmation accept a write-only
`period_unlock_password` in the JSON body for a locked accounting period.
Confirmation needs no body when an unlock is unnecessary. To clear a manual
journal memo, send `{"memo": null}` to `PATCH /v1/journal_entries/:id/memo`.

# API Errors

API errors include a status, code and human-readable message. A journal
validation error can include multiple messages for one field.

```json
{
  "status": "error",
  "code": "validation_error",
  "message": "Invalid payload",
  "request_id": "F7qLx0e8hAA=",
  "errors": [
    {"field": "lines", "code": "invalid", "message": ["must include at least two lines"]}
  ],
  "details": {
    "lines": ["must include at least two lines"]
  },
  "quarantine_id": null
}
```

`request_id` is echoed from `x-request-id` when available. Include it in support
requests and logs.

The top-level `message` is a string. For each optional `errors` entry, handle
`message` as either a string or an array of strings. The `field` may be null
for a general error. When present, `details` may be an object or an array.

Missing datasets return `404 not_found` for metadata, queries and exports.
Invalid dataset pagination or format values return `422 validation_error`.
These errors are JSON even when the requested page format is CSV.

## Common Codes

| HTTP | Code | Retry? | Meaning |
| --- | --- | --- | --- |
| 400 | `invalid_idempotency_key` | No | `Idempotency-Key` is blank, longer than 255 bytes, contains non-visible ASCII bytes, or is repeated in headers. |
| 401 | `unauthorized` | After fixing auth | Missing, expired, revoked, or invalid bearer token. |
| 403 | `forbidden` | No | Token is valid but lacks the required scope or policy permission. |
| 404 | `not_found` | No | The resource does not exist in the authenticated tenant. Cross-tenant lookups also return 404. |
| 409 | `conflict` | Usually no | Resource state does not allow the requested transition. |
| 409 | `idempotency_key_conflict` | No | The key was already used for a different request fingerprint. |
| 409 | `idempotency_key_in_progress` | Yes | The first request for this idempotency key has not completed. |
| 422 | `validation_error` | After fixing request | The body or query failed validation, or a journal write omitted its required `Idempotency-Key`. |
| 422 | `period_closed` | After period unlock | The accounting period is locked for the requested mutation. |
| 429 | `rate_limited` | Yes | Retry after the `retry-after` header value. |
| 500 | `server_error` | Yes | Unexpected server failure. |
| 500 | `workflow_crashed` | Yes | A workflow raised unexpectedly. |

For a completed customer payment, both the payment date and each initial
allocation date must be in an open period. The allocation date comes from
`allocations[].allocated_at`, then `settled_at`, then `occurred_at`. If any
date used falls in a closed period, the API rejects the entire payment with
`422 period_closed`. Later changes to allocations take effect when
accepted.

## Retry Guidance

Retry:

- `429 rate_limited` after `retry-after`.
- `409 idempotency_key_in_progress` with the same request and same key.
- `5xx` failures with an `Idempotency-Key` on `POST` requests.

Do not retry unchanged:

- `401 unauthorized`.
- `403 forbidden`.
- `404 not_found`.
- `409 idempotency_key_conflict`.
- `422 validation_error` or `422 period_closed`.

## Success Envelopes

Record endpoints generally return `id`, `object`, and `data`. Standard list
responses return `object: "list"`, an array in `data`, and pagination metadata. Delete
responses identify the affected resource and include `deleted: true`.
Some actions, [dataset queries and exports](./pagination.md#dataset-queries-and-csv-exports)
have operation-specific success responses.
Use the schema for the operation in the running instance’s [OpenAPI specification](README.md).

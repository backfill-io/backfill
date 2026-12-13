# Invoice Lifecycle

Authenticated Invoice lifecycle routes require `finance:write`. The server
binds each command to the invoice in the path and accepts an `Idempotency-Key`
header. When the header is omitted, the request ID identifies the command.

Create requests require a caller-provided `invoice_id` along with `currency`,
`total_amount` and `lines`. For later requests, use the returned record's
`id` in the path. A response can use `line_item` for a line saved without an
explicit `line_type`.

## State Transitions

| Action | Accepted state | Result |
| --- | --- | --- |
| `POST /v1/invoices/:id/submit` | `draft` | `pending_approval` |
| `POST /v1/invoices/:id/approve` | `pending_approval` | `approved` |
| `POST /v1/invoices/:id/reject` | `pending_approval` | `rejected` |
| `POST /v1/invoices/:id/void` | Non-void invoice with no payments or credits, subject to the checks below | `void` |
| `POST /v1/invoices/:id/mark_paid` | `draft` | Payment status `paid` |
| `POST /v1/invoices/:id/confirm` | `draft` | Deprecated alias for `mark_paid` |

An action that is not legal from the current state returns `409 conflict`.
In particular, `mark_paid` and `confirm` intentionally preserve the existing
draft-only API contract. Approved invoices cannot be marked paid through these
routes.

## Delete Means Tombstone and Void

`DELETE /v1/invoices/:id` appends a canonical tombstone, moves the invoice to
`void`, and may reverse posted journal entries. It requires `finance:write`.

Both delete and void return `409 conflict` if the invoice is already void,
is marked paid or partially paid, has a positive amount paid, or has an
active payment or credit applied. These checks also apply to approved
invoices. Resolve any outstanding settlements before trying again.

The successful delete response includes the following fields.

```json
{
  "id": "7f9c2e8a-4d3b-4f6a-9a71-2f4c9c6c2b1a",
  "object": "invoice",
  "deleted": true,
  "tombstoned": true
}
```

The `deleted` flag describes the delete command. `GET /v1/invoices/:id`
continues to return the invoice with status `void`.

Retry the exact delete request with the same `Idempotency-Key` to receive the
original successful result. A fresh delete command, including one with a new
key, against an already-void Invoice returns `409 conflict`.

Reusing an `Idempotency-Key` for a different Invoice lifecycle action or target
also returns `409 conflict`.

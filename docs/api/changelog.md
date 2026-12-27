# API changelog

## Backfill 0.5.2

These changes apply to upgrades from 0.5.0. Backfill 0.5.1 was never published.

### Proposals

- `evidence` is optional for invoices and payments submitted through
  `POST /v1/proposals` or staged with `POST /v1/proposal_batches/{id}/changes`.
  Omit the field when there is no original file. Sending `[]` or `null`
  still fails validation. Reviewers see when a proposal has no file.
  `GET /v1/book` lists `batch_files_optional` when the server supports this.
- Invoice lines in proposals accept an optional `item_id`, the ID of an active
  product or service from `GET /v1/items` that is sold to customers. The created
  invoice is linked to it, and the reviewer sees its name. `item_names` in a
  proposal batch lists those names. `GET /v1/book` lists `invoice_line_items`.
- If an invoice lacks a required reporting dimension, the Finance Inbox
  leaves both the invoice proposal and any linked payment proposal open.

### Invoices and payments

- With `receivables:write`, `POST /v1/invoices` keeps the supplied
  `document_number` on a draft and defaults to `invoice_id` if omitted.
  Reusing a source ID or invoice number returns `409 conflict`, even for
  simultaneous requests. Invoice number comparisons ignore case and
  surrounding spaces. Retrying the same request with the same
  `Idempotency-Key` within 24 hours still returns the original result.
- `GET /v1/invoices/{id}/settlement` returns zero for `balance_due` on
  invoices marked paid. `amount_paid` still reflects recorded payments.
- `POST /v1/payments` rejects a completed customer payment with
  `422 period_closed` if the payment date or any initial allocation date
  falls in a closed period. Each allocation uses `allocated_at`, then
  `settled_at`, then `occurred_at`. Later changes take effect when accepted.
- Keys with `receivables:write` can now send top-level `dimensions` on
  completed customer payments with `POST /v1/payments`. Missing required
  dimensions or invalid values return `422 validation_error`. Dimensions
  inside individual allocations remain outside this scope.

## Backfill 0.5.0

### Proposals and restricted keys

A client with `proposals:write` can submit a sales invoice or customer payment
for human review with `POST /v1/proposals` and check its status with
`GET /v1/proposals/{id}`. Submission requires an `Idempotency-Key` and records
nothing in the books. A signed-in person reviews and executes proposals in the
Finance Inbox or through `/v1/operator/session` and `/v1/proposal_batches`.
API keys cannot approve proposals.

New keys can be limited to specific access. `GET /v1/access` returns the key's
type and its read, summary and proposal access. Keys created before this
release keep their scopes. The five action scopes at the end of this table
also need `finance:read`, and matching deposits needs `banking:read`.

| Scope | Access |
| --- | --- |
| `reports:summary` | Report totals under `/v1/summary/reports`, without names |
| `finance:activity` | Individual amounts and dates under `/v1/summary/activity`, without names |
| `proposals:write` | Submit invoices and payments for review |
| `receivables:write` | Create customer invoices and record payments |
| `receivables:approve` | Approve invoices waiting for approval |
| `journals:create` | Create draft or posted journal entries |
| `banking:categorize` | Categorize pending bank withdrawals |
| `banking:apply_payment` | Match a USD deposit to one unpaid invoice |

### Other new endpoints

- `GET /v1/book` identifies the company and its posting settings.
- `GET /v1/invoices/{id}/settlement` returns approval and payment status.
- `POST /v1/invoices/{id}/post` submits and approves a reviewed draft.
- `POST /v1/bank/transactions/{id}/apply_payment` applies a pending USD
  deposit to one unpaid invoice in full.

The OpenAPI document at `/openapi.json` describes these endpoints. Version
0.1.0 of `@backfill-io/api-client` on npm predates them.

### Payments and credit memos

- Creating a completed payment, or confirming a pending one, returns
  `422 period_closed` when its date is in a closed period. Retrying a request
  that already succeeded still returns the original result.
- A completed payment that lacks a required dimension returns
  `422 validation_error`.
- A payment that matches a deposit already recorded through bank matching
  returns `409 conflict`.
- Rejecting a draft credit memo returns `409 conflict` instead of
  `500 server_error`.

### Tax identifiers and Form 1099

Customer and vendor responses now return `null` for `data.tax_ids`, including
on retries. Customer responses also return `null` for
`data.tax_exemption_certificate`.
Clients with `finance:read` receive metadata with tax identifier fields
removed. Write-only clients receive `null` for `data.metadata`. Omit
these fields when syncing other changes to avoid replacing stored values.

Customer and vendor updates replace public metadata while preserving omitted
top-level tax identifier keys, including `tax_id_last4`. Sending `metadata: {}`
clears public keys and keeps those hidden values. An explicitly supplied key
replaces its saved value. Nested objects and arrays are replaced as a whole.

The same metadata rules apply when syncing an existing vendor with
`POST /v1/vendors`. Omitting `tax_ids` or `metadata` preserves the stored
field. A supplied `tax_ids` list replaces the previous list. Send `[]` to
clear it.

Both bill payments and expenses accept `is_1099_eligible` and `form_1099_type`
on POST and PUT. Omitting the flag on creation uses the vendor setting.
Responses omit `is_1099_eligible` when the transaction inherits that setting.
Preserve the omission on PUT to keep inheritance. Sending `false` explicitly
sets `form_1099_type` to `excluded`, overriding the vendor setting. To restore
eligibility, send `true` and the desired category. Omitting both fields on
update keeps the existing choice.

Bill payment responses omit `allocations` when there are none. A PUT that
includes `allocations` must supply at least one allocation.

Use `1099-NEC` for nonemployee compensation and `1099-MISC` for general
miscellaneous income. The report also recognizes specific MISC boxes, including
`1099-MISC-1` for rent, `1099-MISC-2` for royalties, `1099-MISC-3` for other
income, `1099-MISC-6` for medical and health care payments, `1099-MISC-8` for
substitute payments, `1099-MISC-9` for crop insurance proceeds and
`1099-MISC-10` for attorney gross proceeds.

For payments settled under the 1099-K rules, set `metadata["1099_k"]` to
`true` if the payment method does not already identify a card or third-party
network transaction. Set `metadata["backup_withholding"]` to `true` when
federal backup withholding applies. This flags the category for reporting even
below its threshold. These flags affect the report only.

## Initial public API (v1)

Use `/v1` for the supported REST API. Each installation serves its endpoint
reference at `/docs/api` and its OpenAPI 3.1 document at `/openapi.json`.
The specification lists the required scopes and request and response shapes
for each operation. Future changes follow the [versioning policy](./versioning.md).

The initial release covers accounting records and document lifecycle actions,
bank reconciliation, attachments, datasets, financial reports and exports, and
outbound webhook registration.

### Compatibility notes

- Standard list responses include `pagination.total_count` and
  `pagination.has_more`. Invalid values for validated list filters return
  `422 validation_error`. Some actions have their own success envelopes. Use
  the response schema for the operation. See [pagination](./pagination.md)
  and the [success envelopes](./errors.md#success-envelopes).
- Authenticated POST requests accept an `Idempotency-Key` of 1–255 visible
  ASCII bytes after trimming. Embedded whitespace, control characters and
  non-ASCII bytes return `400 invalid_idempotency_key`. Rate-limited requests
  return `429 rate_limited` with a `retry-after` header. Errors include a
  request ID. See [authentication and retries](./authentication.md) and
  [errors](./errors.md).
- Manual journal entry writes require an `Idempotency-Key`, including draft
  updates, memo changes and deletion. See [journal entry writes](./authentication.md#journal-entry-writes).
- `POST /v1/invoices` requires `invoice_id`. Invoice responses can include
  the `line_item` line type.
- `DELETE /v1/invoices/:id` requires `finance:write` and tombstones eligible
  invoices. Paid or partially paid invoices and invoices with active payments
  or credits return `409 conflict`. Deletion can reverse posted
  journal entries. Success includes `"deleted": true` and `"tombstoned": true`.
  The invoice remains readable with status `void`. Retrying with the same
  idempotency key replays the result. A fresh delete returns `409 conflict`.
- `POST /v1/invoices/:id/mark_paid` and its deprecated `/confirm` alias
  accept draft invoices. Other invoice states return `409 conflict`.
  See the [invoice lifecycle guide](./invoices.md).
- The generated client requires `issued_at` for purchase order and quote
  creation, `refund_date` for refund receipts and `credit_date` for vendor
  credits. Read responses may omit dates that were never recorded.
- `POST /v1/customers` now passes the generated customer identifier to
  persistence. Creation accepts a name without a caller-provided ID. Reuse
  the same `Idempotency-Key` when retrying the request.
- Customer and vendor records serialize nested values such as `category_ids`
  and `metadata` as JSON strings. Write requests still use arrays
  and objects. [Account responses](./pagination.md#accounts) also distinguish
  create and update fields.
- Report requests and exports require `as_of_date` for a trial balance or
  balance sheet, and both `start_date` and `end_date` for an income statement
  or cash flow statement. The only supported `method` is `accrual`.
  Supply `comparative_as_of_date` or a pair of `comparative_start_date` and
  `comparative_end_date` for a comparison. Use `dimensions[location]=west`
  to filter by a dimension.
- Bank account sync returns a `bank_account_sync` receipt. Bank transaction
  actions return the updated transaction. The generated client returns text
  for [CSV dataset pages](./pagination.md#dataset-queries-and-csv-exports)
  and an `ArrayBuffer` for attachment downloads, including text attachments.

# API Pagination

Standard list endpoints return a Stripe-style list envelope:

```json
{
  "object": "list",
  "data": [
    {"id": "cus_123", "object": "customer", "data": {}}
  ],
  "pagination": {
    "page": 1,
    "limit": 50,
    "total_count": 137,
    "has_more": true
  }
}
```

## Parameters

| Parameter | Default | Maximum | Notes |
| --- | --- | --- | --- |
| `limit` | `50` | `200` | Number of records to return. |
| `page` | `1` | n/a | One-based page number. |

Bank account lists cap `limit` at 100. The effective offset is `(page - 1) * limit`.

Most list endpoints reject malformed pagination parameters before reaching the
controller. Use positive integers for both fields.

## Completion

Clients should page until `pagination.has_more` is `false`.

`pagination.total_count` describes the full filtered result set. Use it to show
progress and rely on `has_more` for completion because records may change while
paging.

## Accounts

`GET /v1/accounts` uses the standard `page`, `limit`, `total_count` and
`has_more` fields in `pagination`. The top-level `as_of_date` is the balance
date and defaults to the current UTC date. The list defaults to active
accounts. Use `active=false` for inactive accounts and keep the same filters
and balance date across pages.

The list, detail and update responses use `account_type`, `is_active`,
`normal_balance` and a nullable `balance`. The create response uses `type`
and a string `active` value (`"true"` or `"false"`).

## Dataset queries and CSV exports

Dataset operations require `reports:read`. `GET /v1/datasets` lists saved
views without a pagination object. The metadata at `GET /v1/datasets/:id`
includes a string `schema_version` such as `"v1"`, a `sort` object and the
scope's `json_schema`.

Use `GET /v1/datasets/:id/data?limit=100&offset=0` to query rows. The
zero-based `offset` defaults to 0 and the `limit` defaults to 100, with a
range of 1 to 1,000. JSON is the default format. The `dataset_query` response
contains the rows in `data`. While `pagination.has_more` is true, advance the
offset by the number of rows returned. The `meta` object repeats the pagination
fields and may include report information such as `as_of_date` or `balanced`.

For CSV, add `format=csv` and send `Accept: text/csv, application/json`.
Successful responses contain CSV text with a header even on an empty page.
CSV carries no pagination metadata. Check the HTTP status before parsing
because errors use [JSON envelopes](./errors.md).

Use `POST /v1/datasets/:id/export` to create a separate CSV download. A
successful request returns HTTP 201 with an `export` JSON receipt containing
`data.download_url`, `data.dataset_id`, `data.dataset_name` and `data.row_count`.
Follow the download URL to retrieve the CSV.

## Sorting

Endpoints that support sorting use a `sort` query parameter:

- `sort=created_at` sorts ascending.
- `sort=-created_at` sorts descending.
- Multiple fields may be comma-separated when the endpoint allows them.

Sort fields are allowlisted per endpoint. Unknown fields return
`422 validation_error` with a `sort` entry in `details` or `errors`.

## Filters

Filter validation is strict for normalized endpoints. Invalid enum, status, and
date filters return `422 validation_error` instead of being silently ignored.
Date filters use ISO `YYYY-MM-DD` unless the endpoint documents a full timestamp.

## Dates, Times, And Money

Date-only parameters are calendar dates in `YYYY-MM-DD` format. When a date
filter is applied to a timestamp-backed field, Backfill expands the boundary in
UTC: `start_date` begins at `00:00:00Z` and `end_date` ends at `23:59:59Z`.
Timestamp response fields are ISO 8601 UTC timestamps.

Money values are decimal strings, not floating-point numbers. Preserve them as
strings in API clients unless your decimal library can round-trip the value
without precision loss.

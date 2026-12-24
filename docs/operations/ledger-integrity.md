# Ledger integrity in the standard Backfill deployment

LedgerCI provides accounting integrity checks and audit evidence.

The supported deployment consists of `apps/backfill_core` and
`apps/backfill_app`, one primary PostgreSQL database, and one Oban installation.
Tenant-scoped data remains protected by forced row-level security. Canonical GL
documents enter through their registered workflow/reactor pipelines.

## Accounting controls

- **Mutation provenance and attribution.** `LedgerMutationGroup` and
  `CanonicalMutation` retain immutable request, actor, executor, connector,
  idempotency, and causal identities. Web mutations continue to pass an Ash
  actor; trusted workers use the explicit internal authorization boundary.
- **Close and period protection.** The primary ledger's period-close settings,
  posting-period checks, and forward-date rules
  remain authoritative.
- **Forward-only correction.** The incident-rewind primitives retain exact
  mutation-group selection, affected-scope resolution, current-state
  reconstruction, and fail-closed write fencing for supported financial resources.
  Corrections use authenticated
  `:repair` mutation context in the primary database and append correction
  versions/reversals; they never rewrite canonical or journal history. The
  retained scope is intentionally resource-specific rather than a generic merge
  engine.

## Recovery

Use the coordinated database, file and configuration backup and recovery
procedure in the [self-hosted operations guide](../../ops/README.md#backup-and-restore).

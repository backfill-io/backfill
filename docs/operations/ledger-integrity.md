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
- **Semantic previews.** The authenticated `/ledger-ci/preview` page evaluates
  hypothetical canonical and policy changes without persisting them. The pure
  planner returns deterministic semantic hashes, read-set fingerprints, policy
  outcomes, and fail-closed invariant results. Cross-document or tombstone cases
  are labeled `requires_expanded_review`; they do not provision another database.
- **Close and period protection.** The primary ledger's period-close settings,
  posting-period checks, planner closed-period invariants, and forward-date rules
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

### Proposal migrations and recovery

Stop writes and workers before upgrading. Take a coordinated backup of the
database, files, configuration and keys. Upgrade every node before resuming
work. Older servers cannot enforce the new API key restrictions.

Proposal history and restricted keys can block a downgrade after some
migrations have already rolled back. Keep writers stopped and preserve the
current data. Reapply missing forward migrations or [restore the full
checkpoint](../../ops/README.md#checkpoints-and-rollback). Never delete
reviews or relax key restrictions to force a rollback. Reconcile receipts,
posted entries, access changes and [deletions](data_retention.md#backup-and-restore-reconciliation)
before restarting.

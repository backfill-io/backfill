# Data retention and deletion

This page describes implemented behavior. Retention periods for a deployment are an operator decision; Backfill does not prescribe a universal accounting retention period. Partitioning and archival proposals are not automatic cleanup policies.

## Current lifecycle

| Data | Implemented retention and deletion |
| --- | --- |
| Company financial records and canonical history | Retained while the company exists. Company deletion removes company database records. Deleting a member account leaves shared company accounting and audit evidence in surviving companies. |
| Temporary S3 document copies | Extraction and review approval use private local copies owned by the executing process. Copies are removed on return, exception, or caller termination. A per-node startup/hourly sweep reclaims abandoned managed copies older than one hour, at most 1,000 per pass. |
| Original uploads, attachments, and generated files | Retained until the relevant deletion workflow. Company deletion records storage coordinates in a durable manifest, removes database records, and queues storage cleanup. Signed application downloads stop when their company no longer exists. |
| Private assistant history and uploads | Conversation history has no automatic age limit. The outbound recent-message limit does not limit stored history. Account deletion removes private conversations/messages, drafts, private upload rows, and preferences even in companies the user previously left; captured upload keys are cleaned asynchronously. Completed accounting proposals remain company evidence. |
| Proposal batches | Batches have no automatic age limit. Account deletion removes the reviewer's batches, unfinished drafts and their source files. Submissions from API keys return to the Inbox. Completed changes and their source files remain company evidence. |
| Audit history | Remains immutable while its company exists. Sensitive attribute changes record a redaction marker rather than old/new values. Company deletion may cascade audit removal; user deletion retains company attribution evidence. |
| Notification email | Delivery requires a currently active account and accepted membership in the exact company. Revocation cancels a queued attempt when it next runs; mail already handed to a provider cannot be recalled. |
| Oban job arguments/errors | Completed, cancelled, and discarded jobs are pruned after seven days. Available, scheduled, retryable, and executing jobs are outside that expiration rule. Company deletion cancels and removes its identified job rows. |
| Local CSV exports | The daily cleanup uses configured `retention_days`, default seven days, including disabled destinations. It also covers current/default export roots. Moving or removing a destination retains its prior path and policy in a scheduled cleanup job until its remaining files expire. Company deletion captures these paths for immediate asynchronous cleanup. |
| Deletion manifests | Retained until cleanup succeeds. Failed storage deletion is retried; daily reconciliation requeues outstanding manifests. Manifests contain IDs and non-secret storage coordinates, not document bodies or provider credentials. |
| Logs and external telemetry | Lifetime and access are operator/provider controlled. Application capability-route logs are suppressed; Sentry request bodies/cookies/query strings and identifying trace fields are omitted. General application error messages and stacktraces can still contain sensitive information and must be handled as private operational data. |
| Backups, object versions, and provider copies | Outside application deletion. Operators must configure retention/expiry and reconcile deletions on restore. S3 cleanup deletes current keys; noncurrent object versions, object lock, replicas, and external snapshots require bucket-specific handling. |

File Cabinet removal, document tombstones, and user deactivation are not equivalent to company or account erasure. Do not describe those operations as erasing all copies.

## Company deletion and storage failures

Before removing a company, the deletion transaction captures the current storage backend/bucket/root and current, default, and retained CSV export roots. It then removes company rows and pending job payloads and commits a cleanup job. The manifest survives the company, so storage outages do not lose cleanup authority. Storage cleanup validates tenant prefixes and refuses unsafe paths or symlinks.

`Backfill.Workers.TenantDeletionCleanupWorker` handles cleanup. If files remain because storage cannot be reached or its coordinates changed, the manifest stays pending and the worker snoozes. Its daily reconciliation recovers lost/discarded work. Monitor outstanding manifests and investigate repeated retries rather than claiming physical erasure is complete immediately after the UI succeeds.

Keep the old storage endpoint reachable until its manifests finish. Credentials are read from current configuration, not retained in the manifest. If an S3 endpoint/region changes, restore access to the captured location through a reviewed maintenance procedure; do not point old deletion instructions at a different bucket or volume.

Local manifests capture the storage root's device and inode. Retired CSV cleanup jobs capture the same identity for their export root, and company deletion preserves those original identities in its manifest. A missing or replaced captured root leaves cleanup pending, even if the replacement directory is empty. A missing default export root with no known use is recorded as empty; a missing configured or retired root is treated as unavailable. Different retired volumes at the same path retain separate cleanup instructions until each has been processed. Restore the original volume before retrying. If a verified recovery changes that identity, inspect the original manifest or retained job and recovered files, then use a reviewed maintenance transaction to update only those verified cleanup coordinates. Historical reconciliation deliberately preserves an existing manifest's original coordinates; rerunning it does not approve a replacement volume.

## Temporary document copies

Cloud document processing uses a separate local scratch directory with mode
`0700` and files with mode `0600`. It defaults to `backfill-upload-blobs` under the
application node's system temporary directory. `UPLOAD_TEMP_PATH` (or
`:backfill_core, :upload_temp_path`) can select a dedicated local directory;
create its parent first and keep the root private to the app's OS account. Do not
share this directory between application nodes or independent installations.
The application refuses a symlink or non-private existing root. Local stored
originals are borrowed without being removed by the scratch-file lifecycle.

The per-node owner removes files after successful and failed processing and
monitors callers that are killed. After VM/host failure, startup and hourly
sweeps remove unowned managed files at least one hour old. Live registered files,
symlinks, hard links, and names outside the managed namespace are excluded.
Each pass removes at most 1,000 files; a large backlog takes additional passes.
Cleanup requires the node and its original scratch volume to be online. Monitor
`Upload scratch cleanup failed` and `Upload scratch file could not be removed`
errors; an inaccessible volume or failed unlink remains an outstanding cleanup
obligation. In a reviewed release session, `Backfill.Uploads.TempFiles.cleanup()`
can run another bounded pass on that node.

## Backup and restore reconciliation

Maintain a protected record of completed company/account deletions and their dates outside any backup that could precede them. Apply the deployment's expiry policy to encrypted backups, checkpoints, displaced restore projects, S3 noncurrent versions, and replicas. Deleting the live database row does not edit an existing backup archive.

Restore into a private stopped environment using the operations guide. Before exposing it or starting workers, reconcile every deletion completed since the checkpoint, remove or cancel resurrected jobs, apply any pending migrations, and complete eligible file cleanup. Only then reopen access. Include this reconciliation in restore rehearsals.

# Self-hosted Backfill

The supported recipe is one release image, PostgreSQL 18, and two persistent
volumes. No provider account is needed for local login, recovery, or manual
bookkeeping. This is the release recipe; the root `docker-compose.yml` is for
source development.

## Prerequisites and release selection

Backfill and PostgreSQL run in Docker. For a fresh install, you need Docker
with Compose v2 and a shell where the Bash launcher can run `python3` (3.9+).

- **Mac:** Start Docker Desktop and use Terminal. On Apple silicon, run
  `export DOCKER_DEFAULT_PLATFORM=linux/amd64` in that terminal so Docker uses
  emulation for the release image. [Docker Desktop for Mac](https://docs.docker.com/desktop/setup/install/mac-install/)
- **Windows:** Start Docker Desktop in Linux container mode and run the commands
  in your WSL 2 distribution. Keep the installation in your WSL home directory
  so its secrets have Unix file permissions. [Docker Desktop WSL setup](https://docs.docker.com/desktop/features/wsl/)
- **Linux:** Use Docker Engine with the Compose plugin.

Backfill `0.2.0` ships a `linux/amd64` image. Release CI tests the full installation
and recovery procedure on Linux x86-64. The Docker Desktop instructions are
for trying a fresh install.

Download `backfill-ops.tar.gz` and `release.json` from the same published
[GitHub Release](https://github.com/backfill-io/backfill/releases). Extract the
archive into a private directory owned by the operator and place `release.json`
beside `backfill`. Public installations need no source checkout or GitHub account.
The manifest pins the image digest. To try Backfill from a checkout, use the
[source demo](https://github.com/backfill-io/backfill#try-it-locally).

## First installation

If you use rootless Podman, set `CONTAINER_ENGINE=podman` and point
`PODMAN_COMPOSE_PROVIDER` at the Docker Compose v2 executable before running
the launcher.

```sh
cd /path/to/private/backfill-ops
./backfill configure
./backfill initialize
./backfill start
./backfill status
```

`configure` creates `.env` with mode 0600 and independent random database, encryption,
session and signing secrets. It refuses to replace an existing file. Preserve
those values across restarts and upgrades. Never regenerate a lost encryption
key: recover it from your encrypted backup.

`initialize` starts PostgreSQL, applies migrations using maintenance credentials,
and verifies the schema and decryption of stored credentials. It is safe to repeat
with the same persistent keys. Container startup applies pending migrations when
maintenance credentials are available; an already-current database only needs
read access. This managed recipe migrates through the maintenance container first.
Startup still checks the exact migration set, database-role privileges, and the
encryption-key check before starting HTTP or jobs.

A fresh installation starts at migration `20261204010000`. Startup and explicit
migration reject unknown migration histories.

The database container is unpublished on a private internal network. Only that
connection uses plaintext TCP. The application receives the `backfill_app`
password, **not** the PostgreSQL maintenance password. The maintenance container
runs only explicit release commands, with no web server or Oban supervision tree.
Tables are owned by the migration role, with FORCE RLS and grants to the app role.

`./backfill configure IMAGE` remains available for local qualification and reviewed
baselines. It does not make an arbitrary image eligible for managed upgrades.

The version at the bottom of the navigation sidebar links to the release notes for that version. Run
`./backfill version` to print the active release number, including while a
managed installation is stopped. Before configuration, the command prints the
version of the downloaded bundle or source checkout.

## Upgrade and rollback

Managed upgrades check free space in the container engine's data directory.
This requires a local engine whose storage is accessible from the launcher
shell. Docker Desktop normally keeps that storage inside its VM.

Run maintenance from the original installation directory:

```sh
./backfill status
./backfill upgrade --dry-run
./backfill upgrade
```

`upgrade` selects the latest published stable release once. To choose a specific
release, run `./backfill upgrade VERSION`. Prereleases require an explicit
version. The command verifies the release and supported origin before downtime,
caches the image and operations tools, stops HTTP and workers, and saves an
encrypted checkpoint. It then migrates, checks accounting and credential
decryption, and waits for readiness. The checkpoint covers every company, keys,
roles, database, files, image and configuration. There is no manual image edit or
separate migration step in a routine upgrade.

An empty `upgrade_from` list means the release supports fresh installations only,
as with `0.2.0`. Follow [First installation](#first-installation).
Releases supporting upgrades name one exact previous release.
If versions were skipped, install the reported intermediate
version first. Custom recipes,
multiple replicas, external databases, S3 and PostgreSQL changes require their
own reviewed maintenance procedure. `--dry-run` checks prerequisites without
stopping the app or changing configuration; it does not rehearse migrations.

Fresh installations mount the `database` volume at `/var/lib/postgresql`.
If you already run PostgreSQL 16, keep that installation's Compose file and
volume together. Moving existing books to PostgreSQL 18 requires a separate
database migration with `pg_upgrade` or a logical dump and restore into a new
cluster. Backfill's encrypted backup restores the Compose recipe recorded in
the archive, including its PostgreSQL version. [PostgreSQL major upgrades](https://www.postgresql.org/docs/18/upgrading.html)

### Checkpoints and rollback

The first upgrade creates `.backfill/backup.key` and stores encrypted checkpoints
in `backups/`. Copy that private key and the backups to separate secure off-host
locations. A missing recorded key is an error; it is never regenerated. Preserve
the entire private `.backfill/` directory: it records the active Compose project,
configuration, cached tools and recovery state. `status` shows the active `.env`
path, which can change after an upgrade or restore. Edit that file for later
configuration changes; keep using the original `./backfill` launcher.

To return to the checkpoint from the most recent upgrade:

```sh
./backfill rollback
```

For a month-end rehearsal, pass `--cutoff YYYY-MM-DD` to the candidate
upgrade command. The default is the UTC date when the source stops. New
checkpoints retain the cutoff and report implementation. The candidate tools
compare restored balances and fingerprints before marking rollback verified.
See [manual qualification](../docs/operations/qualification.md#manually-qualify-the-installation-holding-your-books)
for the isolated-host procedure and report exports.

A failure before candidate startup restores and restarts the verified previous
installation automatically; the failed upgrade still exits nonzero. Once startup
has been attempted, rollback asks you to type `rollback`, restores into a fresh
Compose project, and leaves HTTP and workers stopped. **The restored books do not
include changes made after the checkpoint.** The displaced database and files are
retained so those changes can be inspected and reconciled. The command works with
cached artifacts even when GitHub and the registry are unavailable.

Before restarting a restored live installation, compare provider activity since
the displayed checkpoint with retained records: payment IDs, bank imports,
emails/webhooks, connector cursors, and queued or retrying Oban jobs. A database
restore cannot undo provider actions, and restored jobs may replay them. Reconcile
the affected records and jobs using the relevant provider procedure or a reviewed
maintenance session before `./backfill start`. Do not start the retained project
alongside the restore. When no provider action needs reconciliation:

```sh
./backfill start
./backfill status
```

If maintenance is interrupted, `status` reports its durable phase and directs you
to `rollback`. Repeating an already completed rollback does not rewind it again.
For automation, `./backfill status --json` includes version, readiness, checkpoint,
project, and configuration paths; it contains no secret values. Live rollback
requires an interactive terminal and cannot silently accept confirmation.

### Retention

No upgrade or rollback deletes old checkpoints, retained projects or cached images.
After verifying the restored or upgraded installation and retaining required
off-host evidence, inspect `.backfill/state.json` for the exact `rescues` project
and directory names. Remove a retired project only with its own recorded recipe,
environment and explicit `--project-name`; never target the active project. Keep
the current checkpoint, its key, source tools and digest image. Pruning is an
operator maintenance decision, not an automatic part of recovery.

### First Backfill admin and recovery without email

After startup, prepare a password file owned by and readable only by the operator.
Use a unique strong password of 12–72 UTF-8 bytes; do not put it in shell history
or command arguments. Run these commands from the original operations directory:

```sh
chmod 600 /secure/owner-password
./backfill owner bootstrap --email owner@example.com \
  --company-name 'Example Books' --password-file /secure/owner-password
rm -- /secure/owner-password
```

The CLI uses the saved container engine, Compose project, active `.env` and recipe,
including after upgrades and rollbacks. It streams the password through standard
input to a mode-0600 temporary file in the running app and removes that file when
the command exits. It does not print the password or start a stopped installation.
`status` displays the active project and configuration path; `status --json`
provides them for custom maintenance commands. Do not infer the project from the
active configuration directory's name.

To recover an existing identity, prepare a new private password file and run:

```sh
./backfill owner recover --email owner@example.com \
  --password-file /secure/owner-password
rm -- /secure/owner-password
```

Recovery revokes sessions and preserves company memberships, IDs and TOTP. Add
`--reset-totp` only when deliberately removing a lost second factor; enroll a new
authenticator after signing in. The flag is valid only for recovery. After a
rollback, finish the provider/recovery review and explicitly `./backfill start`
before using owner commands. Owner creation is separate from database
initialization; no demo data is inserted automatically.

## Try the sample books

With Backfill running and your owner account set up, run:

```sh
./backfill demo
```

Refresh the app and select **Wavelength Labs** in the company switcher using your
existing login. The sample covers 18 calendar months for a design studio with
15 customers and 15 vendors. Explore 33 invoices, 195 paid sales receipts,
207 expenses and 18 vendor bills. The most recent months include open invoices
and bills on 30-day terms. For a longer view, open the income statement and compare
revenue and costs such as rent, hosting and travel across months.

Background workers post the journals. Rerunning the command preserves edits to
the existing demo company. If the instance has multiple active system
administrators, use `./backfill demo --email owner@example.com`
to select who gets the membership.

## Configuration and one public origin

`BACKFILL_PUBLIC_URL` is the complete origin, initially `http://localhost:4000`.
UI, REST API (`/v1`), browser bank-link calls, signed downloads, generated payment
URLs and websocket origin checks share it. HTTP is accepted only for loopback
hosts; a remote hostname requires HTTPS. Paths, userinfo, query strings and
wildcards are rejected. Set `BACKFILL_PORT` and the URL port together if changing
the published loopback port.

For a public hostname, install Caddy on the host, set
`BACKFILL_PUBLIC_URL=https://books.example.com`, and supply `BACKFILL_HOST` to the
included `Caddyfile`. Restart the app after changing the URL. Caddy terminates TLS
and proxies to `127.0.0.1:4000`; keep the upstream listener private. HTTPS cookies
are Secure, websocket origins are exact, and the app uses forwarded protocol
only behind this private proxy boundary. Do not expose the upstream port on all
interfaces. HTTP localhost cookies remain usable without TLS. HMAC/token API
authentication and browser CSRF protection remain required on the shared origin.

| Runtime setting | Purpose |
| --- | --- |
| `DATABASE_URL` | Unprivileged app connection; Compose constructs it internally |
| `BACKFILL_APP_DATABASE_PASSWORD` | `./backfill configure` generates the application role's password. Custom production migrations require a dedicated strong value, including on localhost. |
| `SECRET_KEY_BASE` | Persistent signing secret, at least 64 bytes |
| `CREDENTIALS_KEY` | Persistent Base64-encoded 32-byte encryption key |
| `BACKFILL_SESSION_SIGNING_SALT`, `BACKFILL_SESSION_ENCRYPTION_SALT` | Independent persistent session secrets |
| `LOCAL_STORAGE_PATH` | Private durable object root; Compose uses `/data/storage` |
| `CSV_EXPORTS_PATH` | Durable report/export root; Compose uses `/data/exports` |
| `POOL_SIZE` | Database connections per application instance (default 10) |

The release image and its maintenance commands derive the Erlang distribution cookie
from `SECRET_KEY_BASE` at launch. Restoring the installation's environment
restores its cookie. Custom deployments that set `RELEASE_COOKIE` directly
must supply the same private value to the server and its maintenance commands.
Native Windows source builds require an explicit `RELEASE_COOKIE`.

The image contains `/app/release.sha256`, a digest of the assembled release's
files, including compiled connector packages, migrations, configuration and
assets. Runtime supplies this to execution manifests automatically. It is a
**release-content digest**, distinct from the registry's OCI digest. Explicit
`BACKFILL_RELEASE_DIGEST` overrides remain available for existing deployments
whose retained evidence names an OCI image. Source development builds use their
existing development identity; `mix release` packages a content identity.

### Optional services and external databases

Configure only services you use in `.env`: Stripe API/publishable keys for
Financial Connections; `ANTHROPIC_API_KEY` for extraction; `POSTMARK_API_KEY` plus a verified
`BACKFILL_MAIL_FROM` sender address for email; `SENTRY_DSN` for optional error reporting. Hosted invoice payment collection additionally requires
`STRIPE_PAYMENT_COLLECTION_ENABLED=true` and a billing webhook secret. These
are operator-owned provider accounts and may incur provider charges.
See [banking setup](../docs/operations/financial_connections_webhooks.md).

For SMTP delivery, set `SMTP_HOST` and `BACKFILL_MAIL_FROM`. Set both
`SMTP_USERNAME` and `SMTP_PASSWORD` if the relay requires authentication.
The default is STARTTLS on port 587. Set `SMTP_SECURITY=tls` for implicit
TLS on port 465, or use `SMTP_PORT` for a custom port. Both modes verify
the relay certificate. A configured Postmark key takes precedence.

A custom deployment can use `STORAGE_BACKEND=s3` with `STORAGE_BUCKET`,
`SPACES_ENDPOINT`, `SPACES_REGION`, `SPACES_KEY`, and `SPACES_SECRET`.
The supplied recovery script covers **local storage only**. An S3 deployment must
coordinate its own object-store snapshot with the stopped database backup.

For managed PostgreSQL, supply separate app and maintenance URLs in a private
Compose override and use verified TLS: omit `DATABASE_SSL=false` and
`ALLOW_INSECURE_DATABASE_SSL=true`; optionally set `DATABASE_SSL_CA_CERT_PATH` to
a mounted CA bundle. Runtime defaults to peer and hostname verification. Do not
copy the private-container plaintext exception to an Internet database. Existing
databases whose app role owns tables require a reviewed ownership/grant migration
before this release will boot; never remedy the guard by granting BYPASSRLS.

## Files, restart and retention

The named `files` volume contains uploads, receipts, stored PDFs, and exports.
The release runs as UID 65534 and initializes `/data` ownership for a fresh named
volume. Bind mounts must be writable by that UID. Never mount these files under
a public static directory. Local downloads use tenant-scoped signed URLs;
filesystem paths are not browser URLs. Storage rejects traversal and symlinks.
Export cleanup still follows configured retention; backups preserve files that
exist when taken, not files already expired by that policy.

Company deletion revokes application downloads immediately and queues file
cleanup using a durable manifest. Disabled CSV destinations still expire files;
removed or relocated destinations retain cleanup work for their old paths.
See [data retention and deletion](../docs/operations/data_retention.md) for
pending cleanup, shared accounting evidence, and backup/object-version exceptions. Reconcile deletions
completed after a checkpoint before reopening any restored installation.

`./backfill stop` / `./backfill start` and image replacement preserve both named
volumes. **Do not use `compose down -v` on an instance you intend to retain.**

## Backup and restore

Before backing up real books, check the recovery tools in the shell where you
run `./recovery`. It uses `age` and `age-keygen` for encryption, `flock` for
locking, and GNU-compatible `find`, `sort`, `sha256sum`, and `tar` for the
archive. On macOS, make sure the GNU utilities are on your path under those
names. On Windows, install the tools inside WSL. [age installation](https://age-encryption.org/)

Create an age identity once and store its private key separately from backups.
Backups contain books, database role/password information, files and `.env` keys;
keep the encrypted artifact and its decryption identity in separate secure
locations. Provide free temporary disk space for the uncompressed backup.

```sh
age-keygen -o /secure/backfill-backup.key
./recovery backup /secure/backfill-backup.age age1RECIPIENT
# A manual backup leaves the app stopped.
./backfill start
```

The backup stops the app, including jobs, before fingerprinting and dumping the
database and copying files. No other application replicas or database writers
may remain active. It records every public table, checks decryption of every
registered ciphertext, and includes role DDL, release identity, Compose recipe,
keys and checksums inside the encrypted archive. Routine upgrades invoke this
mechanism automatically and compare accounting reports at the same cutoff.
Changing an image does not reverse a schema migration; use `./backfill rollback`
for the managed checkpoint or a coordinated whole-instance restore.

Restore into a **new private operations directory and unused Compose project**:

```sh
# Extract the full matching operations bundle, but do not create .env.
export COMPOSE_PROJECT_NAME=backfill-recovery-drill
./recovery restore /secure/backfill-backup.age /secure/backfill-backup.key
./preflight.sh
# Inspect the verification output. Only explicitly start once this instance
# is intended to take over; never run competing ingestion against live books.
./backfill start
```

Restore rejects existing projects, nonempty databases and existing file content.
It restores the recorded image configuration, roles, database and files;
verifies the release digest, file content, all table fingerprints and decryption;
and leaves app/workers **stopped**. Verification uses only the private database
network, so it cannot call banking, AI, payment, email or webhook providers.
The operator then decides when to enable workers by starting the app. Do not
replay a backup alongside its live source instance with providers enabled.

Backup and restore covers the entire Backfill installation, including every
company, its database records, stored files, and encryption keys.

## Testing changes to the installation

Matching pull requests run the release and maintenance unit tests. To exercise
the full deployment before merging, manually run the **Self-hosted installation,
upgrade and rollback** workflow on the candidate branch and select the source
revision to upgrade from. Release publication checks installation and restore against
the staged release artifacts. Every release declaring an upgrade origin also
rehearses upgrade and rollback from that origin.

To run the disposable installation test locally:

```sh
docker build -t backfill:local .
scripts/qualify_self_hosting.sh backfill:local
```

Run these commands from the repository root. The script also needs Python 3,
creates its own secrets and Compose projects, and deletes those projects and
volumes on exit. It checks first-owner setup and recovery, synthetic invoice
posting, signed file downloads, encrypted backup and restore, and
migration retry. It needs no provider credentials and publishes nothing.
Live provider acceptance requires separate checks. The schema-changing upgrade
fixture uses a local registry and separate disposable source, candidate and
failing migration images:

```sh
scripts/qualify_upgrade_fixture.sh backfill:local origin/main
```

The second argument selects the source Git revision (default `origin/main`).
The fixture builds that revision's image and packages its operations tools.
It uses the supplied image and this checkout's operations tools for the candidate.

`scripts/qualify_upgrade.sh SOURCE_ARTIFACTS CANDIDATE_ARTIFACTS` rehearses an
actual release pair. Each directory contains the exact `release.json` and
`backfill-ops.tar.gz`. `BACKFILL_RELEASE_DIR` is an explicit trusted local artifact
source used by these tests and offline operators; it is not a remote release
discovery setting. Local registry digests are accepted only through this path.
The fixture includes migration failure, accounting evidence, UUID accounts without
codes, credential decryption, post-upgrade writes and stopped rollback while the
registry is unavailable. Synthetic fixtures cannot approve a production baseline.

Maintainers prepare version and notes PRs with `./scripts/release VERSION`. See
the [release guide](../docs/operations/releasing.md) for the gated workflow and
one-time publication enablement.

## Release commands

The image includes small wrappers in `bin/` for commands used outside Mix:

| Command | Purpose |
| --- | --- |
| `bin/server` | Applies pending migrations, then starts HTTP and workers; the image's default entry point |
| `bin/migrate` | Applies database migrations with maintenance credentials |
| `bin/currency-history-plan` | Produces a read-only classification plan for historical currency records |
| `bin/currency-history-classify` | Applies an explicitly reviewed currency classification plan |

# Contributing to Backfill

Backfill is an Elixir/Phoenix application with a PostgreSQL ledger. Changes must
preserve tenant isolation, financial history, and the posting workflows.
Read the [framework conventions](docs/framework-conventions.md) before changing application code.

## Accounting and authorization rules

- Identify accounts by the UUID `account_id`. Account codes are optional
  display or integration fields. Cover an account without a code in register,
  journal-line and reporting tests.
- Route writes for GL-posting documents through their registered workflows.
  The workflow records canonical versions, queues policies and produces journal
  entries. Update the mutation registry and test actual posting when adding a
  writer. See the [canonical object guide](docs/playbooks/adding-a-canonical-object.md).
- Enable **and force** PostgreSQL row-level security on every tenant-scoped
  table. Apply the `tenant_isolation` policy for reads and writes and test it
  with the restricted app role. Use `Repo.with_tenant/2` for raw tenant SQL.
  Ash resources use `Ash.Policy.Authorizer`, `Backfill.ResourceRls` and
  `Backfill.ResourcePolicy`. Select permissions for finance, banking or
  connectors according to the operation. See the [RLS guide](docs/security/rls.md).
- Put authenticated LiveViews in the `:authenticated` live session and
  authenticated browser controllers behind the `:require_auth` pipeline.
  Guard admin actions by role. Pass the authenticated `actor:` from the socket
  or connection to every Ash mutation, including API writes, for authorization
  and audit attribution. Reserve `authorize?: false` for trusted internal
  operations.
- Guard database work and PubSub subscriptions in LiveView mount with
  `connected?/1`, or defer the data load with an async assign. Sanitize rendered
  user Markdown. Check the router's CSP when adding external assets.
- Validate webhooks against the original raw request body. Pattern match
  string keys when processing Oban jobs, and test retries, tenant scope and
  idempotency. Keep test-only code behind compile-time environment guards.

When participating in issues and pull requests, follow the [code of conduct](CODE_OF_CONDUCT.md).

## Contributor license agreement

Backfill, Inc. requires a contributor license agreement (CLA) before merging
outside contributions. External contribution intake is paused while Backfill,
Inc. finalizes the individual and corporate agreements and their signing
channel. You can still file issues and discuss proposed changes. Keep signatures,
legal names and employer records out of public issues and pull requests.

The [application and REST API client](LICENSE) are distributed under
AGPL-3.0-only. The [connector SDK](packages/connector-sdk/LICENSE) is
distributed under Apache-2.0. Identify any third-party material you include,
its source and its license in your pull request.

### Maintainer review

Before opening intake, publish the approved agreements and private signing
instructions here. Require the commit status `contribution/cla` in the
`main` branch rules. Opening a PR or pushing a new head requests a review.
A pending or absent required status blocks the merge.

For each PR, record the head SHA you review. Verify the actual authors,
including coauthors, and match their contributions to the private agreements
on file. Where an employer owns the work, verify signing authority and
coverage for the contributing employee. Company-owned changes can be
cleared on the basis of documented ownership. Check third-party material
separately against its license. Retain the agreement version, signer identity
and scope privately.

Once coverage is established for that exact head, an authorized maintainer
can record the result from the repository checkout. Set `reviewed_sha` to the
full commit SHA you verified.

```sh
gh api --method POST "repos/{owner}/{repo}/statuses/${reviewed_sha:?}" \
  -f context=contribution/cla -f state=success \
  -f description='Contribution rights verified for this revision'
```

## Development prerequisites

CI runs on Linux x86-64. Install Elixir 1.19.7, Erlang/OTP 28.5.0.8, Node.js 24.22.3, pnpm 10.34.9 or
newer on the 10.x line, PostgreSQL 16, Python 3.11 or newer, Git, OpenSSL, and a C/C++ compiler with make. The Elixir and
Node versions are pinned in `.tool-versions`; `mise install` installs those tools.
Install pnpm separately (`corepack enable` and `corepack prepare pnpm@10.34.9 --activate`
when using Corepack). Native dependencies may download precompiled binaries;
this is not an offline build. Docker or Podman is needed for workflow lint and
the optional disposable installation test. Browser tests also need Chromium.

All dependency sources in `mix.lock` and `pnpm-lock.yaml` are public. Git
references are pinned by the lockfile; keep both lockfiles in changes that update
dependencies. Node/pnpm build the web UI and REST client; connectors use Elixir.

## First checkout

```sh
git clone https://github.com/backfill-io/backfill.git
cd backfill
mise install
# Skip this if you already have a local PostgreSQL 16 instance.
docker compose up -d --wait postgres
```

Create a private key file once. This command refuses to overwrite an existing file:

```sh
(umask 077; set -C; printf 'export CREDENTIALS_KEY="%s"\n' "$(openssl rand -base64 32)" > .env.dev)
. ./.env.dev
```

Keep `.env.dev` with the database throughout development; losing or replacing the
key makes encrypted data unreadable. Development and test web servers derive
separate session signing keys from this seed at startup. Changing the seed also
invalidates their existing sessions. Git and container builds ignore `.env.dev`.
Do not use development credentials or data in a real installation.

Source `.env.dev` before running tests. The test vault derives a separate
encryption key from `CREDENTIALS_KEY` when it starts. Use the same file for
each process that opens the same test database. If an existing test database
was initialized with the former fixture key, use a fresh disposable test
database.

Run setup with the local database maintenance role. It creates/migrates the database,
creates the restricted application role, seeds reference data, installs pnpm
packages, and builds assets. It creates no user or sample books.

```sh
DB_USER=postgres DB_PASSWORD=postgres mix setup
export DB_USER=backfill_app DB_PASSWORD=postgres
mix phx.server
```

The example uses the private local PostgreSQL credentials from `docker-compose.yml`.
The migration derives the local application-role password from `DB_PASSWORD`;
use the matching password afterward. For a separate development database, set
`DB_NAME`; `DB_HOST` and `DB_PORT` also apply. Never run tests against real books.
For later migrations stop the server, run the maintenance command below, then
restart using the application role:

```sh
DB_USER=postgres DB_PASSWORD=postgres mix ecto.migrate
```

Web modules reload during development. Restart the server after core, connector,
or configuration changes so long-lived database and worker processes keep valid
modules while running.

The UI and API share `http://localhost:4000`. Provision a Backfill admin using
[a private password file](docs/security/native-authentication.md#local-first-owner-setup)
in another terminal with the same key and application credentials. Optional email
uses the local mailbox at `/dev/mailbox`; no provider account is needed. The
[release installation guide](ops/README.md) has separate production operations.

## Synthetic demo

After creating a local admin, run:

```sh
mix backfill.seed_demo --email owner@example.com
```

Select **Wavelength Labs** in the company switcher. The `service_company_usd`
scenario creates invented customers, accounts, an invoice, and an expense
through the ordinary workflows. It checks posting and emits evidence
under `tmp/`; it makes no live banking or AI calls. Rerunning preserves the demo.
`--reset` replaces only that scenario company; it is an explicit destructive
option for disposable data. Demo tooling is disabled in production.

## Checks

Run focused tests from their owning application. To reproduce the full
restricted-role job, prepare a disposable test database with the local owner,
then run the core and web suites with the application login. These credentials
match the local Compose example above. Use the password assigned to your test
application role if you provisioned it separately.

```sh
(
  export MIX_ENV=test DB_NAME=backfill_test
  export DB_USER=postgres DB_PASSWORD=postgres
  mix ecto.create -r Backfill.Repo
  mix ecto.migrate -r Backfill.Repo
  mix run -e 'Backfill.Policies.sync_templates!()'

  export MIGRATION_DB_USER="$DB_USER" MIGRATION_DB_PASSWORD="$DB_PASSWORD"
  export DB_USER=backfill_app DB_PASSWORD=postgres
  (cd apps/backfill_core && mix test --warnings-as-errors)
  (cd apps/backfill_app && mix test --warnings-as-errors)
)
```

In the restricted run, untagged tests authenticate directly as `backfill_app`.
Tagged administration tests open a separate maintenance connection. Tests that
need both roles use `SET LOCAL ROLE backfill_app` on that connection so the
application can see uncommitted fixture data while PostgreSQL enforces its
permissions. Only the maintenance step switches back to the owner. PRs run the
restricted suites across four independent databases. Pushes to `main` also run
the complete owner suite.

The shared gate requires Hex 2.5.1 or newer so local runs include the same
advisory checks as CI. Update an older installation with `mix local.hex --force`.

```sh
mix backfill.check
(cd apps/backfill_core && DB_USER=postgres DB_PASSWORD=postgres mix test test/backfill/testing/runner_test.exs)
(cd apps/backfill_app && DB_USER=postgres DB_PASSWORD=postgres mix test test/backfill_web/controllers/invoice_pay_controller_test.exs)
pnpm --dir apps/backfill_app/assets test
python3 -m unittest discover -s scripts/tests
python3 -m unittest discover -s tests
```

For a PR, run `mix backfill.check --base origin/main`, or the actual base branch
for a stacked PR, plus focused tests. The gate covers formatting, changed-code
Credo, accounting invariants, authorization harness, security/dependency checks,
license headers, and workflow lint. Run `mix backfill.license_header` to add
missing notices in the application and connector SDK. Review any conflicting
notice before changing it. To cap local resource use, set `ELIXIR_ERL_OPTIONS="+S 2:2"`,
`EXUNIT_MAX_CASES=2`, and `ECTO_POOL_SIZE=3`. `mix test --failed` reruns failures.
Ordinary PR checks use synthetic provider fixtures and require no vendor secrets.

[Installation and restore tests](ops/README.md#testing-changes-to-the-installation)
exercise the release image separately. Live bank/AI acceptance is controlled
release work; fixtures do not prove provider access.

## Closing audit findings

Treat a security or financial-correctness finding as a broken invariant across a
family of operations. Before calling it fixed, identify the entry points that
can violate the same rule and record the coverage in the PR. A passing example
or a large suite count is not evidence that the other paths were reviewed.

For each finding, the PR description must include:

1. The concrete trigger, observed harm, severity and affected invariant. P1 means
   a reachable authorization/privacy breach, material financial misstatement or
   data loss that needs fixing before release. P2 covers narrower or recoverable
   failures; document assumptions instead of increasing severity speculatively.
2. A coverage table naming related paths and their executable regression tests.
   Review payments **and** bill payments; invoices **and** vendor bills; create,
   replace, complete, void, delete and retry; web, API, connector and worker
   ingress; reads, search, downloads and exports. Mark inapplicable paths with a
   reason. Exercise both orders of conflicting operations and delayed jobs.
3. Positive and negative assertions: valid work still succeeds, rejected work
   leaves no document, settlement, version, job or journal side effects, and
   retries cannot duplicate accepted work. Use committed concurrent transactions
   for locking tests. A test sandbox transaction cannot prove a worker's tenant
   context survives a real connection boundary.
4. Validation against the final branch: the full shared gate, focused tests, and
   production-shaped checks using a non-superuser without BYPASSRLS. The CI
   application-role steps run the full core and web suites. The cron and API
   write-route inventories fail when a new entry point lacks a reviewed case.
5. Review by someone other than the implementer, naming the areas reviewed,
   counterexamples considered, and any resulting fixes. Review the completed
   diff again after material changes. Do not treat an automated pass as a human
   security signoff.

Close a finding only after its family coverage and final validation pass. Track
remaining product limitations and deployment actions separately with an owner
and acceptance criterion. Verify operator actions separately. Release review must
state the audited commit, any unresolved release-blocking findings, the reviewed
scope and exclusions. Do not label the whole codebase “all clear” from a
subset of tests or imply that an audit guarantees no future defects.

## Integrations and changes

Use the [native connector guide](docs/platform/native-connectors.md) and the
[separate package example](connectors/example/README.md). The host owns
credentials, checkpoints, IDs and financial writes. Packages are trusted Elixir
dependencies, explicitly registered in the consuming release. Keep integrations
in their own repository rather than patching core for each provider.

Use tagged commit subjects with descriptive bodies. Keep a PR focused, explain
user-visible behavior and validation, and preserve existing document navigation.
Never attach real financial data or credentials to an issue, test fixture or PR.
See [SECURITY.md](SECURITY.md) for private reporting.

## Repository tooling

The repository uses these GitHub Actions workflows.

| Workflow | Purpose |
| --- | --- |
| `cla.yml` | Requests a maintainer contribution-rights review for each PR head |
| `main.yml` | PR tests, quality checks, migration rehearsal, and impact-selected application checks |
| `self-hosting.yml` | Runs release-tool unit tests on matching PRs. Manual runs also rehearse installation, backup, upgrade failure and rollback |
| `publish-release.yml` | Opt-in release publication after quality, installation, upgrade and rollback qualification; runs for a version change or an explicit retry |

Mercury's persisted-import fixture suite runs through impact-selected PR checks.
Run `bash connectors/mercury/qualification/check.sh` explicitly for connector work.
The ledger planner/engine equivalence suite checks that hypothetical accounting
previews agree with actual posting. Its small corpus runs in core tests; run
`mix backfill.ledger_ci.corpus --size large --evidence tmp/ledgerci-corpus` when
qualifying broader accounting changes. These checks need no nightly schedules or
live provider credentials.

| Tool | Purpose |
| --- | --- |
| `bin/actionlint` | Runs a pinned workflow linter in Podman/Docker using only copied workflow files; part of `mix backfill.check` |
| `scripts/collect_licenses.mjs` | Bundles dependency and asset license notices into release images |
| `scripts/prepare_api_client.mjs` | Copies LICENSE/NOTICE into the REST-client package before packing |
| `scripts/qualify_self_hosting.sh` | Exercises the supported installation and backup/restore commands |
| `scripts/run_browser_tests.sh` | Starts the browser-test harness and runs Playwright checks |

Credo runs its standard checks, ExSlop, ExDNA, and two local Ash checks. The
Ash checks flag reads inside `Enum.map` or `Enum.reduce` callbacks (including
one local helper call) and in-memory pagination of unbounded read results.
BF002 checks that web-layer Ash calls and domain reads carry the acting user,
including through shared options or an actor-scoped query or changeset.

Accounting, currency,
authorization, and tenant-isolation rules have their own focused checks; arbitrary
counts of private helper functions are not release requirements.

Elixir tests and synthetic fixtures belong to their owning application under
`apps/*/test/`; connector packages have their own tests. Root Python suites live
in `scripts/tests/` (release tooling) and `tests/` (operations and recovery).
Run the two `python3 -m unittest discover` commands above when changing that
tooling. They use synthetic fixtures; container qualification runs separately.

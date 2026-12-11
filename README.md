# Backfill

**Fast, modern, self-hosted bookkeeping and accounting — built with Elixir, Phoenix LiveView, and Ash.**

Most accounting software is slow, dated, and locks your financial history behind someone else's server. Backfill pairs a clean, responsive, keyboard-friendly UI with a serious double-entry general ledger you run yourself and own completely.

![Screen recording of Backfill with the Wavelength Labs sample books: opening an invoice, viewing the journal entry behind it, searching for the profit and loss report and switching to the balance sheet](docs/images/wavelength-demo.webp)

## What You Get

- **Built for speed & clarity:** Real-time Phoenix LiveView UI with dark and light themes, a `⌘K` command palette, inline line-item editors, saved views, and instant ledger exploration.
- **Complete bookkeeping & reporting:** Invoices, expenses, bills, payments, credit memos, vendor credits, bank transfers, deposits, journal entries, chart of accounts, reconciliation, trial balance, P&L, balance sheet, cash flow, and full audit history.
- **Bank feeds & reconciliation:** Import transactions with Stripe Financial Connections, match them to existing entries, and reconcile against bank statements.
- **Optional AI assistance** lets you extract receipts and bills for inbox review or ask chat to categorize pending transactions for a bank account. Chat saves the categories in the register and shows which transactions changed. Posting to the ledger is a separate action.
- **Truly self-hosted:** Local email/password + TOTP auth with offline owner recovery, encrypted whole-instance backups, and no hosted Backfill account, subscription, or mandatory external providers.

## Try It Locally

With Docker Compose, `pnpm`, and the tools in `.tool-versions` installed, run one command from the checkout:

```bash
./scripts/demo
```

This starts an isolated local database, creates an owner account with a generated password, and seeds synthetic books for **Wavelength Labs** — no bank, AI, or email keys required. Open `http://localhost:4001` and sign in using the password file printed by the script. Demo keys stay under `.backfill/demo`.

Already running the release? Run `./backfill demo` from your operations directory, then refresh the app and select **Wavelength Labs** using your existing owner login.

## Under the Hood

Backfill is engineered for correctness, auditability, and long-term data ownership:

- **Immutable, bitemporal ledger:** Financial documents are never overwritten in place. Edits create new canonical versions, and the general ledger corrects itself via reverse-and-repost with line-level provenance and period-close locks.
- **Reactor-gated GL posting:** Every posting document flows through an atomic workflow/reactor pipeline — invalid payloads go to Quarantine instead of silently corrupting the books.
- **Database-enforced isolation:** Multi-company isolation via PostgreSQL `ENABLE` + `FORCE ROW LEVEL SECURITY`, encrypted tenant credentials, and actor-attributed audit trails.
- **Extensible by design:** Compile-time OpenAPI 3.1 REST API (`/docs/api` and `/openapi.json`), a generated TypeScript client, and an Apache-2.0 native [Elixir connector SDK](docs/platform/native-connectors.md) (`packages/connector-sdk`) with capability-bound HTTP isolation — no embedded JS runtime or extension marketplace.

## Self-Hosting & Release Status

Follow the [self-hosted operations guide](ops/README.md) for the release image, PostgreSQL, persistent files, single public origin, optional providers, explicit upgrades, and encrypted whole-instance backup/restore.

> **Backfill is in beta.** The first numbered release, `0.2.0`, supports fresh installations only. Its image runs on `linux/amd64`. Release CI tests installation and recovery on Linux x86-64. You can also try a fresh install with Docker Desktop on macOS or Windows.

## Develop & Contribute

Start with [CONTRIBUTING.md](CONTRIBUTING.md) for pinned tools, clean checkout setup, database migrations, running the test suite, and the contributor license agreement policy. No private dependency registry or provider account is needed for ordinary tests.

- [Documentation index](docs/README.md)
- [Architecture](docs/ARCHITECTURE.md)
- [REST API](docs/api/README.md) — the running app serves `/docs/api` and `/openapi.json`
- [Separate connector example](connectors/example/README.md)
- [Security reporting](SECURITY.md)

## License

Copyright 2026 Backfill, Inc. The application and REST API client are licensed under **AGPL-3.0-only**. The connector SDK in `packages/connector-sdk` is licensed under **Apache-2.0**.
See the [application license](LICENSE), [SDK license](packages/connector-sdk/LICENSE), [NOTICE](NOTICE), and [third-party notices](licenses/README.md). Third-party assets retain their own licenses.

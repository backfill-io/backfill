# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# Match PostgreSQL string lengths and bound values containing combining marks.
config :ash, default_string_length_count: :codepoints

# Keep connector date conversion deterministic and network-free; this package's
# default is a bundled IANA database with updates disabled.
config :elixir, :time_zone_database, TimeZoneInfo.TimeZoneDatabase

# Local CSV export storage — defaults to repo-local tmp directory for dev.
config :backfill_core,
  csv_export_base_dir: Path.expand("../tmp/exports", __DIR__)

config :backfill_core, :environment, config_env()

config :backfill_core,
  ecto_repos: [Backfill.Repo],
  generators: [timestamp_type: :utc_datetime]

# Ecto SQL logs include all bind values, even for sensitive Ash attributes.
# Query timings and parameterized statements remain available via telemetry.
config :backfill_core, Backfill.Repo, log: false

# The application assembly explicitly registers its reviewed native package.
# A separate deployment can replace this list with its own release dependencies.
mercury_path = Path.expand("../connectors/mercury", __DIR__)

mercury_digest =
  ["mix.exs", "lib/**/*.ex", "priv/**/*"]
  |> Enum.flat_map(&Path.wildcard(Path.join(mercury_path, &1)))
  |> Enum.filter(&File.regular?/1)
  |> Enum.sort()
  |> Enum.map(fn path -> [Path.relative_to(path, mercury_path), 0, File.read!(path), 0] end)
  |> then(&:crypto.hash(:sha256, &1))
  |> Base.encode16(case: :lower)

config :backfill_core, Backfill.Connectors.Registry, [
  {BackfillMercury.Connector,
   package_digest: mercury_digest, source_revision: "backfill-mercury-" <> mercury_digest}
]

# Configures the main app endpoint
config :backfill_app, BackfillWeb.Endpoint,
  url: [host: System.get_env("PHX_HOST") || "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: BackfillWeb.ErrorHTML, json: BackfillWeb.ErrorJSON],
    layout: false
  ],
  force_ssl: false,
  pubsub_server: Backfill.PubSub,
  live_view: [signing_salt: "JF9oNBt7"]

# Configures the mailer
config :backfill_core, Backfill.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.28.2",
  backfill: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=. --loader:.jsx=jsx),
    cd: Path.expand("../apps/backfill_app/assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.5",
  backfill: [
    args: ~w(
      --input=apps/backfill_app/assets/css/app.css
      --output=apps/backfill_app/priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configures Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [
    :capability,
    :request_id,
    :trace_id,
    :span_id,
    :tenant_id,
    :user_id,
    :reason,
    :mode,
    :table,
    :query,
    :redacted_headers,
    # Import worker metadata
    :import_job_id,
    :item_id,
    :retry_after,
    :page_imported,
    :page_failed,
    :page_skipped,
    :total_imported,
    :has_more,
    :connector,
    :stream,
    # Credential refresh metadata
    :credential_id,
    :provider,
    :attempt,
    # Egress metadata
    :destination,
    :connection_id,
    :state_id,
    :error,
    :failed_scopes,
    :outbox_id,
    :snooze_seconds,
    :active_import_job_id,
    :active_stream,
    :defer_seconds,
    :resource_id,
    # Policy engine metadata
    :policy_id,
    :canonical_document_version_id,
    :reversal_entry_id,
    :quarantine_error,
    :policy_run_id,
    :version_id,
    :document_id,
    :incoming_version_id,
    :quarantine_id,
    # QBO import metadata
    :start_position,
    :resource_type,
    :streams,
    :failures,
    # Dedup metadata
    :key,
    :digest_kind,
    :email_key,
    :period_start,
    # Document routing metadata
    :balance_transaction_id,
    :doc_type,
    :source_id,
    :type,
    :workflow,
    :source_system,
    :error_summary,
    :validation_fields,
    # Webhook metadata
    :event_id,
    :stripe_event_id,
    # Destination delivery metadata
    :operation,
    :entity_type,
    :code,
    :message,
    :refresh_error,
    :error_category,
    :error_code,
    :error_message,
    :retryable,
    # Invoice matching metadata
    :doc_number,
    :count,
    :amount,
    # Customer resolver metadata
    :customer_id,
    :display_name,
    :currency,
    :confidence,
    :threshold,
    :name,
    # Daily summary metadata
    :summary_date,
    :journal_entry_id,
    :transaction_count,
    # CSV import/export metadata
    :invoice_id,
    :row_number,
    :rows,
    :idempotency_key,
    # CSV export cleanup metadata
    :base_dir,
    :retention_days,
    :destination_id,
    # Period close metadata
    :period_id,
    :closing_entry_id,
    :closed_by,
    # Finance metadata
    :account_id,
    :account_type,
    :accounts,
    :amount_received,
    :bank_account_id,
    :bank_transaction_id,
    :bank_transfer_id,
    :bank_txn_id,
    :cc_transaction_id,
    :cc_txn_id,
    :coa_account_id,
    :coa_account_name,
    :recurring_template_id,
    :vendor_bill_id,
    :context,
    :created,
    :credits,
    :customer_name,
    :debits,
    :description,
    :difference,
    :document_type,
    :edge_id,
    :entry_number,
    :error_count,
    :errors,
    :event_key,
    :event_type,
    :expense_id,
    :extension_key,
    :failed,
    :failed_count,
    :fc_account_id,
    :gl_account_id,
    :has_client_secret,
    :has_data,
    :imported,
    :in_txn_id,
    :input,
    :institution,
    :invoice_total,
    :job_id,
    :keys,
    :mask,
    :matching_transaction_id,
    :model,
    :notification_id,
    :out_txn_id,
    :pair_id,
    :params,
    :payment_id,
    :payment_intent_id,
    :payment_link_id,
    :posted,
    :retry_count,
    :row_sample,
    :rule_name,
    :sales_receipt_id,
    :sample_failures,
    :scope,
    :session_id,
    :skipped,
    :source_name,
    :status,
    :stripe_payment_link_id,
    :successful,
    :to,
    :tool,
    :total,
    :transaction_id,
    :transaction_type,
    :unmapped_accounts,
    :upload_id,
    :warning,
    :body,
    :data_keys,
    :results_count,
    # Bank categorization metadata
    :llm_confidence,
    :rule_id,
    :merchant,
    :response,
    :account_code,
    # Company import/export metadata
    :tenant_name,
    :file_path,
    :total_failed,
    :export_id,
    :file_name,
    :counts,
    # Audit metadata
    :action,
    # Financial Connections metadata
    :fc_source_id,
    :original_source,
    :trigger_source,
    # CSV stream metadata
    :tax_code_id,
    :bill_id,
    :transfer_id,
    :deposit_id,
    :vendor_id,
    :product_id,
    :receipt_id
  ]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Keep parameter names for debugging. Values can contain tax identifiers under
# arbitrary metadata keys or inside a JSON string in a LiveView submission.
config :phoenix, :filter_parameters, {:keep, []}

config :ex_money,
  default_currency: :USD,
  rounding_mode: :half_even,
  default_cldr_backend: Backfill.Cldr,
  exchange_rates: [
    callback_module: Money.ExchangeRates.Callback,
    fetch_every: :no_fetch
  ]

config :backfill_core, :ash_domains, [
  Backfill.Domains.Assistant,
  Backfill.Domains.Platform,
  Backfill.Domains.LedgerCI,
  Backfill.Domains.Document,
  Backfill.Domains.Workflow,
  Backfill.Domains.Banking,
  Backfill.Domains.Ledger,
  Backfill.Domains.Finance,
  Backfill.Domains.Stripe,
  Backfill.Domains.Procurement,
  Backfill.Domains.Import,
  Backfill.Domains.Inbox,
  Backfill.Domains.Notifications
]

# Database functions are installed by privileged migrations, never app startup.
config :oban_met, auto_start: false

config :backfill_core, Oban,
  repo: Backfill.Repo,
  shutdown_grace_period: :timer.seconds(8),
  plugins: [
    {Oban.Plugins.Pruner, max_age: 604_800},
    {Oban.Plugins.Cron,
     crontab: [
       # Check for scheduled imports every minute
       {"* * * * *", Backfill.Workers.ImportSchedulerWorker},
       # Check for due recurring invoice/vendor bill templates every minute
       {"* * * * *", Backfill.Workers.RecurringTemplateScheduler},
       # Cleanup local CSV exports daily (retention_days)
       {"15 3 * * *", Backfill.Workers.CsvExportCleanupWorker},
       {"30 3 * * *", Backfill.Workers.TenantDeletionCleanupWorker},
       # Cleanup expired API idempotency records hourly
       {"30 * * * *", Backfill.Workers.IdempotencyCleanupWorker},
       # Reconcile missing scheduled import jobs every hour
       {"0 * * * *", Backfill.Workers.ScheduledImportReconcilerWorker},
       # Sync bank transactions from Stripe FC daily at 6 AM UTC
       {"0 6 * * *", Backfill.Workers.FcSyncWorker, args: %{sync_all_tenants: true}},
       # Re-evaluate pending bank transactions after the daily bank-feed sync
       {"15 6 * * *", Backfill.Workers.BankTransactionRuleEvaluationWorker,
        args: %{evaluate_all_tenants: true}},
       # Check tenant-local digest windows hourly
       {"30 * * * *", Backfill.Workers.DigestScheduler}
     ]}
  ],
  queues: [
    policy_dispatch: 5,
    default: 10,
    imports: 3,
    exports: 3,
    scheduler: 1,
    bank_sync: 5,
    ledger: 5,
    ocr: 3,
    email: 5,
    audit: 10,
    webhooks: 5
  ]

# External error reporting is disabled until an operator supplies SENTRY_DSN.
config :sentry,
  environment_name: config_env(),
  dsn: nil,
  enable_source_code_context: false,
  before_send: {BackfillWeb.SentryEventFilter, :before_send},
  enable_logs: false,
  integrations: []

config :opentelemetry,
  span_processor: :undefined,
  sampler: {:always_off, %{}},
  traces_exporter: :none

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"

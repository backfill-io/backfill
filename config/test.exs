import Config

config :bcrypt_elixir, log_rounds: 4

config :backfill_core,
  public_url: "http://localhost:4002",
  notification_from_email: "noreply@localhost"

ownership_timeout =
  (System.get_env("ECTO_OWNERSHIP_TIMEOUT") || "120000")
  |> String.to_integer()

# Match ExUnit's default of two cases per scheduler, with at least ten database
# connections. Set ECTO_POOL_SIZE to override the default on constrained hosts.
pool_size =
  (System.get_env("ECTO_POOL_SIZE") || to_string(max(10, System.schedulers_online() * 2)))
  |> String.to_integer()

config :backfill_core, Backfill.Repo,
  adapter: Ecto.Adapters.Postgres,
  username: System.get_env("DB_USER", "postgres"),
  password: System.get_env("DB_PASSWORD", "postgres"),
  hostname: System.get_env("DB_HOST", "localhost"),
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  database: System.get_env("DB_NAME", "backfill_test"),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: pool_size,
  ownership_timeout: ownership_timeout,
  ownership_mode: :auto

config :backfill_core, :webhook_secret, "test-secret"

config :backfill_app,
  app_base_url: "http://localhost:4002",
  signing_salt: "test-session-signing-salt",
  encryption_salt: "test-session-encryption-salt"

# Configure your application
config :backfill_core,
  environment: :test,
  ecto_repos: [Backfill.Repo]

config :backfill_core, Backfill.Vault, ciphers: :derive_test_key

# Configure Phoenix
config :backfill_app, BackfillWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  live_view: [signing_salt: "2+G4F3C2B1A0Z9Y8X7W6V5U4T3S2R1Q0"],
  url: [host: "localhost", port: 4002],
  render_errors: [view: BackfillWeb.ErrorHTML, accepts: ~w(html json), layout: false],
  pubsub_server: Backfill.PubSub,
  check_origin: false

# Print only warnings and errors during test
config :logger, level: :warning

# Configure `mix test` to start the sandbox in Ecto.
config :ecto_sql, sandbox: Ecto.Adapters.SQL.Sandbox

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

config :backfill_app,
       :polymorphic_loader,
       BackfillWeb.Live.DocumentLive.PolymorphicLoaderMock

config :backfill_core, :stripe_signature_module, Backfill.Stripe.SignatureMock
config :backfill_core, :stripe_platform_webhook_secret, "whsec_platform_test"
config :backfill_core, :stripe_api_key, "sk_test_fake_key"

# Other example configurations for test below
# ...
# config :backfill, Backfill.Mailer, adapter: Swoosh.Adapters.Test
config :backfill_core, Backfill.Mailer, adapter: Swoosh.Adapters.Test
# Keep startup notifications off the database while tests take ownership of the sandbox.
config :backfill_core, Oban, queues: false, plugins: false, notifier: Oban.Notifiers.Isolated

# Ignore Ash missed notifications in tests - these occur when Ash operations happen
# inside transactions without passing return_notifications?: true. In tests, we
# typically don't need these notifications to be processed.
config :ash, :missed_notifications, :ignore

# HTTP Allowlist: route requests through Req.Test adapter in tests
config :backfill_core, Backfill.Platform.HttpAllowlist,
  req_options: [plug: {Req.Test, Backfill.Platform.HttpTest}]

config :sentry, send_result: :none, test_mode: true

# Disable OpenTelemetry tracing in tests
config :opentelemetry,
  traces_exporter: :none,
  span_processor: :undefined,
  sampler: {:always_off, %{}}

defmodule BackfillCore.MixProject do
  use Mix.Project

  @version_file Path.expand("../../VERSION", __DIR__)
  @external_resource @version_file
  @version @version_file |> File.read!() |> String.trim()

  def project do
    [
      app: :backfill_core,
      version: @version,
      source_url: "https://github.com/backfill-io/backfill",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: [:boundary] ++ Mix.compilers(),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :runtime_tools],
      mod: {Backfill.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    json_polyfill_dep =
      if Code.ensure_loaded?(:json) do
        # OTP 27+ provides :json. Keep the fallback package declared without
        # compiling it so the shared lockfile remains valid on older OTP
        # releases and `mix deps.unlock --check-unused` is deterministic.
        [{:json_polyfill, "~> 0.2.2", compile: false, app: false}]
      else
        [{:json_polyfill, "~> 0.2.2"}]
      end

    [
      {:backfill_connector_sdk, path: "../../packages/connector-sdk", override: true},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, "~> 0.23.1"},
      {:jason, "~> 1.2"},
      {:ash, "~> 3.43.1"},
      {:ash_postgres, "~> 2.16"},
      {:decimal, "~> 3.1.2"},
      {:picosat_elixir, "~> 0.2", runtime: false},
      {:ash_state_machine, "~> 0.3.1"},
      {:reactor, "~> 1.0"},
      {:oban, "2.24.3"},
      {:oban_met, "~> 1.1"},
      {:ex_money, "~> 6.0"},
      {:ex_json_schema, "~> 0.11.4"},
      {:yaml_elixir, "~> 2.12"},
      {:cloak_ecto, "~> 1.3"},
      {:req, "~> 0.6"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:html_sanitize_ex, "~> 1.4"},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_html, "~> 4.4"},
      {:bcrypt_elixir, "~> 3.0"},
      {:gen_smtp, "~> 1.1"},
      {:swoosh, "~> 1.16"},
      {:dns_cluster, "~> 0.2.0"},
      {:plug_crypto, "~> 2.2 and >= 2.2.1"},
      {:phoenix_pubsub, "~> 2.0"},
      {:crontab, "~> 1.1"},
      {:time_zone_info, "~> 0.7.14"},
      {:inet_cidr, "~> 1.0.0"},
      # PDF generation
      {:typst, "~> 0.4.5"},
      # Spreadsheet parsing (XLSX)
      {:xlsx_reader, "~> 0.8"},
      # OpenTelemetry core
      {:opentelemetry, "~> 1.7"},
      {:opentelemetry_api, "~> 1.5"},
      {:opentelemetry_exporter, "~> 1.10"},
      {:opentelemetry_semantic_conventions, "~> 1.27"},
      # OpenTelemetry instrumentation
      {:opentelemetry_ecto, "~> 1.2"},
      {:opentelemetry_oban, "~> 1.2"},
      # Log correlation — adds trace_id/span_id to Logger metadata
      {:opentelemetry_logger_metadata, "~> 0.2"},
      # Dev/Test deps
      {:credo, "~> 1.7", only: :test, runtime: false},
      {:boundary, "~> 0.10", runtime: false},
      {:ex_machina, "~> 2.7", only: :test},
      {:faker, "~> 0.17", only: :test},
      {:mox, "~> 1.1", only: :test},
      {:phoenix_live_view, "~> 1.1.36", only: :test},
      # XLSX generation for test fixtures
      {:elixlsx, "~> 0.6", only: :test}
    ] ++ json_polyfill_dep
  end

  defp aliases do
    # The application login runs against an owner-prepared test database.
    test_setup =
      if System.get_env("DB_USER") == "backfill_app",
        do: [],
        else: ["ecto.create --quiet", "ecto.migrate --quiet"]

    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: test_setup ++ ["test"]
    ]
  end
end

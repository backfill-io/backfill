defmodule BackfillApp.MixProject do
  use Mix.Project

  @version_file Path.expand("../../VERSION", __DIR__)
  @external_resource @version_file
  @version @version_file |> File.read!() |> String.trim()

  def project do
    [
      app: :backfill_app,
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
      aliases: aliases(),
      deps: deps(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :runtime_tools] ++ extra_apps(Mix.env()),
      mod: {BackfillWeb.Application, []}
    ]
  end

  defp extra_apps(:prod), do: [:os_mon]
  defp extra_apps(_), do: []

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:backfill_core, in_umbrella: true},
      {:backfill_mercury, path: "../../connectors/mercury", env: Mix.env()},
      {:phoenix, "~> 1.8.0"},
      {:phoenix_ecto, "~> 4.5"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.1.36"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.8.3"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      {:gettext, "~> 1.0"},
      {:tidewave, "~> 0.5", only: :dev},
      {:bandit, "~> 1.15"},
      {:oban_web, "~> 2.11"},
      {:ash_phoenix, "~> 2.0 and >= 2.3.27"},
      {:mdex, "~> 0.15.0"},
      {:boundary, "~> 0.10", runtime: false},
      {:dotenv, "~> 3.0", only: [:dev, :test]},
      {:ecto_psql_extras, "~> 0.8"},
      {:logger_json, "~> 7.0"},
      {:inet_cidr, "~> 1.0.0"},
      {:sobelow, "~> 0.19.0", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sentry, "~> 12.0"},
      # OpenTelemetry instrumentation for Bandit + Phoenix
      {:opentelemetry_bandit, "~> 0.3"},
      {:opentelemetry_phoenix, "~> 2.0"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "assets.setup", "assets.build"],
      "assets.setup": [
        "cmd --cd ../.. pnpm install --frozen-lockfile",
        "tailwind.install --if-missing",
        "esbuild.install --if-missing"
      ],
      "assets.build": ["tailwind backfill", "esbuild backfill"],
      "assets.deploy": [
        "tailwind backfill --minify",
        "esbuild backfill --minify",
        "phx.digest"
      ]
    ]
  end
end

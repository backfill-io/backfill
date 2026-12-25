# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Release do
  @moduledoc "Release-only entry points for migrations, backup verification, and ledger integrity reports."

  @app :backfill_core

  alias Backfill.Accounts.OperatorAccess
  alias Backfill.Ledger.CurrencyHistory

  alias Backfill.LedgerCI.{CanonicalJSON, DriftAnalysis}
  alias Backfill.Platform.VaultKeyIsolation

  alias Backfill.Release.{
    Configuration,
    Installation,
    Recovery,
    Startup,
    Upgrade
  }

  @doc "Locally provisions the first owner using operator environment and a password file."
  def owner_bootstrap(opts \\ []) do
    attrs = operator_credentials!(opts)
    company = Keyword.get(opts, :company_name) || System.fetch_env!("BACKFILL_OPERATOR_COMPANY")

    case OperatorAccess.bootstrap(Map.put(attrs, :company_name, company)) do
      {:ok, _} -> IO.puts("Owner and company created. Sign in with your chosen password.")
      {:error, _} -> raise "Owner setup failed; check input and that the instance is empty."
    end
  end

  @doc "Locally recovers an existing identity without email, preserving its IDs and roles."
  def owner_recover(opts \\ []) do
    attrs = operator_credentials!(opts)

    reset_totp? =
      Keyword.get(opts, :reset_totp?, System.get_env("BACKFILL_OPERATOR_RESET_TOTP") == "true")

    case OperatorAccess.recover(attrs.email, attrs, reset_totp?: reset_totp?) do
      {:ok, _} -> IO.puts("Password updated and all sessions revoked.")
      {:error, _} -> raise "Recovery failed; check password requirements and active user email."
    end
  end

  defp operator_credentials!(opts) do
    password =
      (Keyword.get(opts, :password_file) || System.fetch_env!("BACKFILL_OPERATOR_PASSWORD_FILE"))
      |> File.read!()
      |> String.trim_trailing("\n")
      |> String.trim_trailing("\r")

    %{
      email:
        (Keyword.get(opts, :email) || System.fetch_env!("BACKFILL_OPERATOR_EMAIL"))
        |> String.trim(),
      password: password,
      password_confirmation: password
    }
  end

  def migrate do
    load_app()

    with_vault(fn ->
      for repo <- repos() do
        {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Startup.migrate!/1)
      end
    end)
  end

  @doc "Applies pending migrations before the container starts HTTP or workers."
  def prepare_startup do
    load_app()
    original = Application.fetch_env!(@app, Backfill.Repo)
    database_url = System.fetch_env!("DATABASE_URL")
    migration_url = System.get_env("BACKFILL_MIGRATION_DATABASE_URL")
    url = Configuration.migration_database_url!(database_url, migration_url)

    try do
      Application.put_env(@app, Backfill.Repo, Keyword.put(original, :url, url))
      with_repo_and_vault(&Startup.migrate!/1)
    after
      Application.put_env(@app, Backfill.Repo, original)
    end
  end

  @doc "Verifies database initialization after explicit migrations; never starts jobs or HTTP."
  def initialize do
    with_repo_and_vault(&Installation.initialize!/1)
    IO.puts("Instance initialized. Start the app, then provision its first owner.")
  end

  @doc "Writes aggregate recovery evidence without starting application processes or external providers."
  def recovery_snapshot do
    snapshot = with_repo_and_vault(&Recovery.snapshot!/1)
    File.write!(System.fetch_env!("BACKFILL_RECOVERY_REPORT"), CanonicalJSON.encode!(snapshot))
    IO.puts("Recovery decryption and database fingerprint completed.")
  end

  @doc "Writes fixed-cutoff upgrade evidence without starting HTTP, workers, or providers."
  def upgrade_snapshot do
    cutoff = Upgrade.cutoff!()
    report = with_repo_and_vault(&Upgrade.write!(&1, cutoff))
    IO.puts("Upgrade accounting and identity evidence completed.")
    report
  end

  @doc "Validates app credentials, schema and Vault without starting HTTP or jobs."
  def preflight do
    with_repo_and_vault(fn repo ->
      Installation.verify_schema!(repo)
      Installation.verify_role!(repo)
      :ok = VaultKeyIsolation.verify(repo)
    end)

    IO.puts("Release preflight passed.")
  end

  @doc "Reverts the first unwanted migration and every later one, including the given version."
  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc "Emits the content-addressed historical-currency classification plan."
  def currency_history_plan do
    report =
      with_repo(fn _repo ->
        release_digest = System.fetch_env!("BACKFILL_RELEASE_DIGEST")

        System.fetch_env!("BACKFILL_CURRENCY_HISTORY_TENANT_ID")
        |> CurrencyHistory.plan_tenant!()
        |> Map.put(:release_digest, release_digest)
      end)

    IO.puts(CanonicalJSON.encode!(report))
    report
  end

  @doc "Applies an exact historical-currency plan with optional operator attestation."
  def currency_history_classify do
    report =
      with_repo(fn _repo ->
        tenant_id = System.fetch_env!("BACKFILL_CURRENCY_HISTORY_TENANT_ID")
        release_digest = System.fetch_env!("BACKFILL_RELEASE_DIGEST")

        expected_release_digest =
          System.fetch_env!("BACKFILL_CURRENCY_HISTORY_EXPECTED_RELEASE_DIGEST")

        if release_digest != expected_release_digest do
          raise ArgumentError,
                "currency-history release digest changed: expected " <>
                  "#{inspect(expected_release_digest)}, found #{release_digest}"
        end

        opts =
          [
            expected_plan_digest:
              System.fetch_env!("BACKFILL_CURRENCY_HISTORY_EXPECTED_PLAN_DIGEST")
          ]

        opts =
          case System.get_env("BACKFILL_CURRENCY_HISTORY_ATTESTED_CURRENCY") do
            nil ->
              opts

            currency ->
              opts ++
                [
                  attested_currency: currency,
                  expected_attestable_count:
                    System.fetch_env!("BACKFILL_CURRENCY_HISTORY_EXPECTED_ATTESTABLE_COUNT")
                    |> parse_non_negative_integer!(
                      "BACKFILL_CURRENCY_HISTORY_EXPECTED_ATTESTABLE_COUNT"
                    ),
                  attestation_ref: System.fetch_env!("BACKFILL_CURRENCY_HISTORY_ATTESTATION_REF")
                ]
          end

        tenant_id
        |> CurrencyHistory.classify_tenant!(opts)
        |> Map.put(:release_digest, release_digest)
      end)

    IO.puts(CanonicalJSON.encode!(report))
    report
  end

  @doc "Release-eval entry point for an affected-scope drift report benchmark."
  def ledger_ci_drift_report(tenant_id, version_ids) do
    load_app()
    {:ok, _started} = Application.ensure_all_started(@app)
    {:ok, artifact} = DriftAnalysis.run(tenant_id, version_ids)

    result = %{
      "content_hash" => artifact.content_hash,
      "filename" => artifact.filename,
      "status" => Atom.to_string(artifact.status),
      "version_count" => length(version_ids)
    }

    IO.puts(CanonicalJSON.encode!(result))
    result
  end

  defp repos, do: Application.fetch_env!(@app, :ecto_repos)

  defp with_repo(fun) when is_function(fun, 1) do
    load_app()
    {:ok, result, _started_apps} = Ecto.Migrator.with_repo(Backfill.Repo, fun)
    result
  end

  defp with_repo_and_vault(fun) when is_function(fun, 1) do
    load_app()

    with_vault(fn ->
      {:ok, result, _started_apps} = Ecto.Migrator.with_repo(Backfill.Repo, fun)
      result
    end)
  end

  defp with_vault(fun) when is_function(fun, 0) do
    started_vault? =
      case Process.whereis(Backfill.Vault) do
        nil ->
          {:ok, _pid} = Backfill.Vault.start_link()
          true

        _pid ->
          false
      end

    try do
      fun.()
    after
      if started_vault? and Process.whereis(Backfill.Vault) do
        GenServer.stop(Backfill.Vault)
      end
    end
  end

  defp parse_non_negative_integer!(value, name) do
    case Integer.parse(value) do
      {integer, ""} when integer >= 0 -> integer
      _ -> raise ArgumentError, "#{name} must be a non-negative integer"
    end
  end

  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end

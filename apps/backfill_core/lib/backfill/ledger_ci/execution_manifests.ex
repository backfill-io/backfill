# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.LedgerCI.ExecutionManifests do
  @moduledoc """
  Captures and persists the deterministic inputs to a policy execution.

  The manifest is resolved before a `PolicyRun` is created. The returned
  execution config is the same resolved account/currency configuration that the
  engine passes to the policy module, preventing the recorded account map from
  drifting from the map used by that execution.
  """

  alias Backfill.Domains.{Finance, Ledger, Workflow}
  alias Backfill.Finance.FxRates
  alias Backfill.LedgerCI.CanonicalJSON
  alias Backfill.Policies
  alias Backfill.Policies.{AccountResolver, Config, JournalParty}
  alias Backfill.Resources.Finance.ExchangeRate

  require Ash.Query

  @schema_version 1

  @type capture_result ::
          {:ok,
           %{
             manifest: Backfill.Resources.ExecutionManifest.t(),
             execution_config: map()
           }}
          | {:error, term()}

  @doc """
  Resolves, hashes, and stores the inputs for one policy execution.
  """
  @spec capture(Ash.Resource.record(), map(), Ash.Resource.record(), atom()) :: capture_result()
  def capture(canonical_version, policy_meta, tenant, posting_mode) do
    %{components: components, execution_config: execution_config} =
      resolve(canonical_version, policy_meta, tenant, posting_mode)

    capture_resolved(tenant, components, execution_config)
  end

  @doc "Persists one already-resolved execution snapshot without re-reading mutable config."
  @spec capture_resolved(Ash.Resource.record(), map(), map()) :: capture_result()
  def capture_resolved(tenant, components, execution_config)
      when is_map(components) and is_map(execution_config) do
    with {:ok, manifest} <- persist(tenant.id, components) do
      {:ok, %{manifest: manifest, execution_config: execution_config}}
    end
  end

  @doc """
  Reuses immutable manifests without updating the shared row during posting.
  Concurrent first inserts can still require retrying the whole repeatable-read transaction.
  """
  def persist(tenant_id, components) do
    opts = [tenant: tenant_id, authorize?: false]

    with {:ok, nil} <-
           Workflow.get_execution_manifest_by_hash(
             components.composite_hash,
             Keyword.put(opts, :not_found_error?, false)
           ) do
      attrs =
        components
        |> Map.take([
          :schema_version,
          :config_component,
          :config_hash,
          :code_component,
          :code_hash,
          :clock_component,
          :clock_hash,
          :composite_hash
        ])
        |> Map.put(:tenant_id, tenant_id)

      Workflow.create_execution_manifest(attrs, opts)
    end
  end

  @doc """
  Resolves the complete policy input snapshot without persisting it.

  Both the production engine and the speculative planner consume the returned
  `execution_config`; callers must not reload mutable configuration after this
  boundary. Persistence is deliberately kept in `capture/4` so a speculative
  preview can remain artifact-free.
  """
  @spec resolve(Ash.Resource.record() | map(), map(), Ash.Resource.record() | map(), atom()) ::
          %{components: map(), execution_config: map()}
  def resolve(canonical_version, policy_meta, tenant, posting_mode) do
    account_map = Config.account_map_for_tenant(tenant.id)
    rules = posting_rules(tenant.id)
    item_cache = item_cache(tenant.id, canonical_version)
    party_name = JournalParty.resolve(tenant.id, policy_meta.module, canonical_version.payload)
    definitions = dimension_definitions(tenant.id)
    rates = exchange_rates(tenant.id, canonical_version, tenant)

    components =
      build_components(%{
        canonical_version: canonical_version,
        policy_meta: policy_meta,
        tenant: tenant,
        posting_mode: posting_mode,
        account_map: account_map,
        posting_rules: rules,
        item_assignments: item_assignments(item_cache),
        journal_party_name: party_name,
        dimension_definitions: definitions,
        exchange_rates: rates,
        extension_versions: []
      })

    execution_config = %{
      account_map: account_map,
      tenant_id: tenant.id,
      transaction_currency: canonical_version.currency,
      functional_currency: tenant.functional_currency,
      currency_capability: tenant.currency_capability,
      policy_config: Map.get(policy_meta, :policy_config, %{}),
      posting_mode: posting_mode,
      posting_rules: rules,
      item_cache: item_cache,
      journal_party_name: party_name,
      dimension_definitions: definitions,
      exchange_rates: rates,
      period_lock: %{
        books_closed_through: tenant.books_closed_through,
        closing_date_enforcement: tenant.closing_date_enforcement
      },
      tenant_settings: %{
        approval_settings: tenant.approval_settings,
        dimension_settings: tenant.dimension_settings,
        posting_mode: tenant.posting_mode,
        timezone: tenant.timezone
      },
      manifest_components: components,
      planner_input?: true
    }

    %{components: components, execution_config: execution_config}
  end

  @doc """
  Builds content-addressed components from already-resolved inputs.

  This function is intentionally pure so contract tests and future historical
  replayers can prove hashing behavior without a database.
  """
  @spec build_components(map()) :: map()
  def build_components(inputs) do
    policy_meta = Map.fetch!(inputs, :policy_meta)
    tenant = Map.fetch!(inputs, :tenant)

    config_component =
      normalize_component(%{
        "account_map" => Map.fetch!(inputs, :account_map),
        "dimension_definitions" => Map.get(inputs, :dimension_definitions, []),
        "exchange_rates" => Map.get(inputs, :exchange_rates, []),
        "item_account_assignments" => Map.get(inputs, :item_assignments, []),
        "period_lock" => %{
          "books_closed_through" => tenant.books_closed_through,
          "closing_date_enforcement" => tenant.closing_date_enforcement
        },
        "policy" => %{
          "exclusive" => Map.get(policy_meta, :exclusive, false),
          "id" => Map.fetch!(policy_meta, :id),
          "policy_config" => Map.get(policy_meta, :policy_config, %{}),
          "posting_mode" => Map.fetch!(inputs, :posting_mode),
          "priority" => Map.get(policy_meta, :priority, 100)
        },
        "posting_rules" => Map.get(inputs, :posting_rules, []),
        "tenant_settings" => %{
          "approval_settings" => tenant.approval_settings,
          "currency_capability" => tenant.currency_capability,
          "dimension_settings" => tenant.dimension_settings,
          "functional_currency" => tenant.functional_currency,
          "posting_mode" => tenant.posting_mode
        }
      })

    config_component =
      case Map.get(inputs, :journal_party_name) do
        nil -> config_component
        name -> Map.put(config_component, "journal_party_name", name)
      end

    policy_module = Map.fetch!(policy_meta, :module)

    code_component =
      normalize_component(%{
        "extensions" => Map.get(inputs, :extension_versions, []),
        "policy_module" => %{
          "digest" => module_digest(policy_module),
          "name" => inspect(policy_module)
        },
        "release_digest" => release_digest()
      })

    clock_component =
      normalize_component(%{
        "calendar" => "gregorian",
        "tenant_timezone" => tenant.timezone
      })

    config_hash = CanonicalJSON.sha256(config_component)
    code_hash = CanonicalJSON.sha256(code_component)
    clock_hash = CanonicalJSON.sha256(clock_component)

    composite_hash =
      CanonicalJSON.sha256(%{
        "schema_version" => @schema_version,
        "config_hash" => config_hash,
        "code_hash" => code_hash,
        "clock_hash" => clock_hash
      })

    %{
      schema_version: @schema_version,
      config_component: config_component,
      config_hash: config_hash,
      code_component: code_component,
      code_hash: code_hash,
      clock_component: clock_component,
      clock_hash: clock_hash,
      composite_hash: composite_hash
    }
  end

  @doc "Returns a SHA-256 digest of the loaded BEAM object for a policy module."
  @spec module_digest(module()) :: String.t()
  def module_digest(module) when is_atom(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        case :code.get_object_code(module) do
          {^module, beam, _path} -> sha256_binary(beam)
          :error -> raise ArgumentError, "policy module #{inspect(module)} has no BEAM object"
        end

      {:error, reason} ->
        raise ArgumentError,
              "policy module #{inspect(module)} is not loadable: #{inspect(reason)}"
    end
  end

  @doc "Returns the exact code component identity that may survive release-only drift."
  @spec release_stripped_code_component(map()) :: map()
  def release_stripped_code_component(code_component) when is_map(code_component) do
    Map.delete(code_component, "release_digest")
  end

  @doc "Hashes the exact release-stripped code component identity."
  @spec release_stripped_code_hash(map()) :: String.t()
  def release_stripped_code_hash(code_component) when is_map(code_component) do
    code_component
    |> release_stripped_code_component()
    |> CanonicalJSON.sha256()
  end

  defp posting_rules(tenant_id) do
    tenant_id
    |> Policies.list_posting_rules(active_only: true)
    |> Enum.map(
      &Map.take(&1, [
        :id,
        :name,
        :policy_type,
        :category,
        :status,
        :policy_config,
        :priority,
        :inserted_at,
        :exclusive,
        :is_template,
        :template_key
      ])
    )
    |> Enum.sort_by(&{&1.priority, &1.inserted_at, &1.id})
  end

  defp item_cache(tenant_id, canonical_version) do
    payload = canonical_version.payload || %{}

    lines =
      [
        Map.get(canonical_version, :lines),
        Map.get(payload, "lines"),
        Map.get(payload, :lines),
        Map.get(payload, "line_items"),
        Map.get(payload, :line_items)
      ]
      |> Enum.find([], &(is_list(&1) and &1 != []))

    AccountResolver.load_item_cache(tenant_id, AccountResolver.collect_product_ids(lines))
  end

  defp item_assignments(item_cache) do
    item_cache
    |> Map.values()
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(
      &Map.take(&1, [
        :id,
        :source_id,
        :revenue_account_id,
        :expense_account_id,
        :asset_account_id,
        :cogs_account_id
      ])
    )
    |> Enum.sort_by(& &1.id)
  end

  @doc "Loads the active definitions and values used by policy execution and settlement checks."
  def dimension_definitions(tenant_id) do
    Ledger.list_active_dimension_definitions!(tenant: tenant_id, authorize?: false)
    |> Enum.map(fn definition ->
      values =
        Ledger.list_active_dimension_values_for_definition!(definition.id,
          tenant: tenant_id,
          authorize?: false
        )
        |> Enum.map(&Map.take(&1, [:id, :value, :parent_id, :path, :depth, :metadata]))
        |> Enum.sort_by(& &1.id)

      definition
      |> Map.take([:id, :key, :type, :required_scopes, :config])
      |> Map.put(:values, values)
    end)
    |> Enum.sort_by(& &1.id)
  end

  defp exchange_rates(tenant_id, canonical_version, tenant) do
    rate_date =
      canonical_version.effective_date || canonical_version.document_date ||
        recorded_date(canonical_version.recorded_at)

    currencies =
      [canonical_version.currency, tenant.functional_currency, "USD"]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if rate_date do
      oldest_date = Date.add(rate_date, -FxRates.default_max_age_days())

      capture_exchange_rates(
        tenant_id,
        canonical_version,
        tenant,
        currencies,
        oldest_date,
        rate_date
      )
    else
      []
    end
  end

  defp capture_exchange_rates(
         tenant_id,
         canonical_version,
         tenant,
         currencies,
         oldest_date,
         requested_date
       ) do
    query =
      ExchangeRate
      |> Ash.Query.filter(
        active == true and rate_type == :spot and rate_date >= ^oldest_date and
          rate_date <= ^requested_date and from_currency in ^currencies and
          to_currency in ^currencies
      )

    rates = Finance.list_exchange_rates!(query: query, tenant: tenant_id, authorize?: false)

    [stale_direct_rate(tenant_id, canonical_version, tenant, oldest_date) | rates]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.id)
    |> Enum.map(
      &Map.take(&1, [
        :id,
        :rate_date,
        :from_currency,
        :to_currency,
        :rate,
        :rate_type,
        :source,
        :source_reference,
        :observed_at,
        :supersedes_rate_id
      ])
    )
    |> Enum.sort_by(& &1.id)
  end

  defp stale_direct_rate(tenant_id, canonical_version, tenant, oldest_date)
       when is_binary(canonical_version.currency) and is_binary(tenant.functional_currency) and
              canonical_version.currency != tenant.functional_currency do
    stale_query =
      ExchangeRate
      |> Ash.Query.filter(
        active == true and rate_type == :spot and rate_date < ^oldest_date and
          from_currency == ^canonical_version.currency and
          to_currency == ^tenant.functional_currency
      )
      |> Ash.Query.sort(rate_date: :desc, observed_at: :desc, id: :asc)
      |> Ash.Query.limit(1)

    Finance.list_exchange_rates!(query: stale_query, tenant: tenant_id, authorize?: false)
    |> List.first()
  end

  defp stale_direct_rate(_tenant_id, _canonical_version, _tenant, _oldest_date), do: nil

  @doc false
  def extension_content_digest(source_files, compiled_files, manifest) do
    CanonicalJSON.sha256(%{
      "source_files" => source_files,
      "compiled_files" => compiled_files,
      "manifest" => manifest
    })
  end

  defp release_digest do
    System.get_env("BACKFILL_RELEASE_DIGEST") ||
      System.get_env("FLY_IMAGE_REF") ||
      System.get_env("K_REVISION") ||
      System.get_env("SENTRY_RELEASE") ||
      "backfill_core:" <> to_string(Application.spec(:backfill_core, :vsn) || "unknown")
  end

  defp recorded_date(%DateTime{} = recorded_at), do: DateTime.to_date(recorded_at)
  defp recorded_date(_recorded_at), do: nil

  # Components are stored as JSONB. Hash the exact JSON-compatible form so a
  # persisted manifest can verify itself after temporal, decimal, and atom
  # values have crossed the database boundary.
  defp normalize_component(component) do
    component
    |> CanonicalJSON.encode!()
    |> Jason.decode!()
  end

  defp sha256_binary(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
  end
end

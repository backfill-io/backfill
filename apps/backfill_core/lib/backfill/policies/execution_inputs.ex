# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.ExecutionInputs do
  @moduledoc """
  Hydrates a captured execution manifest into policy inputs without live reads.

  JSONB round-tripping turns nested atom keys into strings. This module performs
  a controlled conversion of the fields policy packs consume; it never creates
  atoms from untrusted manifest values.
  """

  alias Backfill.LedgerCI.CanonicalJSON
  alias Backfill.Policies.Registry

  @enum_values %{
    closing_date_enforcement: %{
      "hard_block" => :hard_block,
      "soft_warning" => :soft_warning,
      "disabled" => :disabled
    },
    currency_capability: %{
      "single_currency" => :single_currency,
      "foreign_posting" => :foreign_posting,
      "multi_currency" => :multi_currency
    },
    posting_mode: %{
      "auto_post" => :auto_post,
      "require_approval" => :require_approval
    }
  }

  @doc "Returns one prepared policy bundle from an immutable manifest record or map."
  @spec from_manifest(map(), map()) :: {:ok, map()} | {:error, term()}
  def from_manifest(manifest, canonical_version) when is_map(manifest) do
    with :ok <- validate_schema_version(manifest),
         :ok <- verify_hashes(manifest),
         {:ok, config, code} <- manifest_sections(manifest),
         {:ok, module} <- policy_module(code),
         {:ok, policy} <- manifest_policy(config) do
      build_prepared_bundle(manifest, canonical_version, config, policy, module)
    end
  end

  defp validate_schema_version(manifest) do
    case field(manifest, :schema_version) do
      1 -> :ok
      version -> {:error, {:unsupported_execution_manifest_schema_version, version}}
    end
  end

  defp manifest_sections(manifest) do
    case {field(manifest, :config_component), field(manifest, :code_component)} do
      {config, code} when is_map(config) and is_map(code) -> {:ok, config, code}
      _invalid -> {:error, :invalid_execution_manifest}
    end
  end

  defp manifest_policy(config) do
    case field(config, :policy) do
      policy when is_map(policy) -> {:ok, policy}
      _invalid -> {:error, :invalid_execution_manifest}
    end
  end

  defp build_prepared_bundle(manifest, canonical_version, config, policy, module) do
    components = manifest_components(manifest)
    execution_config = execution_config(manifest, canonical_version, config, policy, components)

    {:ok,
     %{
       manifest: components,
       policy_meta: %{
         id: field(policy, :id),
         module: module,
         priority: field(policy, :priority) || 100,
         exclusive: field(policy, :exclusive) == true,
         policy_config: execution_config.policy_config
       },
       execution_config: execution_config
     }}
  end

  defp execution_config(manifest, canonical_version, config, policy, components) do
    tenant_settings = field_or(config, :tenant_settings, %{})
    period_lock = field_or(config, :period_lock, %{})
    assignments = field_or(config, :item_account_assignments, [])

    %{
      account_map: config |> field_or(:account_map, %{}) |> normalize_account_map(),
      tenant_id: Map.get(canonical_version, :tenant_id),
      transaction_currency: Map.get(canonical_version, :currency),
      functional_currency: field(tenant_settings, :functional_currency),
      currency_capability:
        enum(:currency_capability, field(tenant_settings, :currency_capability)),
      policy_config: field_or(policy, :policy_config, %{}),
      posting_mode: enum(:posting_mode, field(policy, :posting_mode)),
      posting_rules: field_or(config, :posting_rules, []),
      item_cache: item_cache(assignments),
      journal_party_name: field(config, :journal_party_name),
      dimension_definitions:
        config |> field_or(:dimension_definitions, []) |> normalize_dimensions(),
      exchange_rates: config |> field_or(:exchange_rates, []) |> normalize_rates(),
      period_lock: normalized_period_lock(period_lock),
      tenant_settings: normalized_tenant_settings(manifest, tenant_settings),
      manifest_components: components,
      planner_input?: true
    }
  end

  defp normalized_period_lock(period_lock) do
    %{
      books_closed_through: date(field(period_lock, :books_closed_through)),
      closing_date_enforcement:
        enum(:closing_date_enforcement, field(period_lock, :closing_date_enforcement))
    }
  end

  defp normalized_tenant_settings(manifest, tenant_settings) do
    clock = field_or(manifest, :clock_component, %{})

    %{
      approval_settings: field_or(tenant_settings, :approval_settings, %{}),
      dimension_settings: field_or(tenant_settings, :dimension_settings, %{}),
      posting_mode: enum(:posting_mode, field(tenant_settings, :posting_mode)),
      timezone: field(clock, :tenant_timezone)
    }
  end

  defp verify_hashes(manifest) do
    config = field(manifest, :config_component)
    code = field(manifest, :code_component)
    clock = field(manifest, :clock_component)
    schema_version = field(manifest, :schema_version)
    config_hash = field(manifest, :config_hash)
    code_hash = field(manifest, :code_hash)
    clock_hash = field(manifest, :clock_hash)

    composite_hash =
      CanonicalJSON.sha256(%{
        "schema_version" => schema_version,
        "config_hash" => config_hash,
        "code_hash" => code_hash,
        "clock_hash" => clock_hash
      })

    if CanonicalJSON.sha256(config) == config_hash and CanonicalJSON.sha256(code) == code_hash and
         CanonicalJSON.sha256(clock) == clock_hash and
         composite_hash == field(manifest, :composite_hash) do
      :ok
    else
      {:error, :execution_manifest_hash_mismatch}
    end
  end

  defp policy_module(code) do
    code
    |> field(:policy_module)
    |> case do
      module when is_map(module) -> Registry.module_from_name(field(module, :name))
      _other -> {:error, :policy_module_not_found}
    end
  end

  defp manifest_components(manifest) do
    %{
      schema_version: field(manifest, :schema_version),
      config_component: field(manifest, :config_component),
      config_hash: field(manifest, :config_hash),
      code_component: field(manifest, :code_component),
      code_hash: field(manifest, :code_hash),
      clock_component: field(manifest, :clock_component),
      clock_hash: field(manifest, :clock_hash),
      composite_hash: field(manifest, :composite_hash)
    }
  end

  defp normalize_account_map(account_map) do
    Map.new(account_map, fn {slot, account} ->
      account =
        if is_map(account) do
          account
          |> dual_key(:id)
          |> dual_key(:code)
          |> dual_key(:account_id)
          |> dual_key(:account_code)
          |> dual_key(:source_id)
        else
          account
        end

      {to_string(slot), account}
    end)
  end

  defp item_cache(assignments) do
    Enum.reduce(assignments, %{}, fn assignment, cache ->
      item =
        assignment
        |> dual_key(:id)
        |> dual_key(:source_id)
        |> dual_key(:revenue_account_id)
        |> dual_key(:expense_account_id)
        |> dual_key(:asset_account_id)
        |> dual_key(:cogs_account_id)

      cache
      |> maybe_put(field(item, :id), item)
      |> maybe_put(field(item, :source_id), item)
    end)
  end

  defp normalize_dimensions(definitions) do
    Enum.map(definitions, fn definition ->
      definition
      |> dual_key(:id)
      |> dual_key(:key)
      |> dual_key(:type, &dimension_type/1)
      |> dual_key(:required_scopes)
      |> dual_key(:config)
      |> dual_key(:values)
    end)
  end

  defp normalize_rates(rates) do
    Enum.map(rates, fn rate ->
      rate
      |> dual_key(:id)
      |> dual_key(:rate_date, &date/1)
      |> dual_key(:from_currency)
      |> dual_key(:to_currency)
      |> dual_key(:rate, &decimal/1)
      |> dual_key(:rate_type, &rate_type/1)
      |> dual_key(:source)
      |> dual_key(:source_reference)
      |> dual_key(:observed_at, &datetime/1)
      |> dual_key(:supersedes_rate_id)
    end)
  end

  defp dual_key(map, key, transform \\ &Function.identity/1) do
    string_key = Atom.to_string(key)
    value = Map.get(map, key, Map.get(map, string_key))
    if is_nil(value), do: map, else: Map.put(map, key, transform.(value))
  end

  defp maybe_put(map, nil, _value), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp enum(_kind, value) when is_atom(value), do: value
  defp enum(kind, value), do: get_in(@enum_values, [kind, value])

  defp dimension_type(value) when is_atom(value), do: value

  defp dimension_type(value) do
    Map.get(
      %{
        "enum" => :enum,
        "number" => :number,
        "boolean" => :boolean,
        "string" => :string,
        "reference" => :reference
      },
      value
    )
  end

  defp rate_type(value) when is_atom(value), do: value
  defp rate_type("spot"), do: :spot
  defp rate_type(_value), do: nil

  defp date(%Date{} = value), do: value
  defp date(nil), do: nil

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, parsed} -> parsed
      _error -> nil
    end
  end

  defp datetime(%DateTime{} = value), do: value
  defp datetime(nil), do: nil

  defp datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, parsed, _offset} -> parsed
      _error -> nil
    end
  end

  defp decimal(%Decimal{} = value), do: value

  defp decimal(value) do
    case Decimal.cast(value) do
      {:ok, parsed} -> parsed
      :error -> nil
    end
  end

  defp field(nil, _key), do: nil
  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp field_or(map, key, default) do
    case field(map, key) do
      value when value in [nil, false] -> default
      value -> value
    end
  end
end

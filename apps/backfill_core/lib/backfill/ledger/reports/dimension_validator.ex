# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Ledger.Reports.DimensionValidator do
  @moduledoc """
  Validation logic for dimensions against DimensionDefinition and DimensionValue.

  This module provides functions to:
  - Validate dimension keys are defined in the tenant's dimension definitions
  - Validate dimension values against allowed value sets (for enum types)
  - Check that required dimensions are present for a given posting scope
  - Report unknown or invalid dimensions for quarantine/warning

  ## Usage in Policy Packs

      dimensions = %{"class" => "retail", "location" => "us_west"}
      case DimensionValidator.validate_for_posting(tenant_id, "invoice", dimensions) do
        :ok -> # proceed with posting
        {:error, errors} -> # handle validation errors
      end

  ## Validation Modes

  The validator supports different modes via options:

  - `:strict` - Unknown keys are errors (default for posting)
  - `:warn` - Unknown keys are warnings (for ingestion with quarantine)
  - `:permissive` - Unknown keys are allowed (for legacy data migration)
  """

  alias Backfill.Domains.Ledger
  alias Backfill.Resources.Finance.DimensionValue

  @type validation_error ::
          {:unknown_key, String.t()}
          | {:invalid_value, String.t(), String.t()}
          | {:missing_required, String.t()}
          | {:type_mismatch, String.t(), atom(), any()}

  @type validation_result :: :ok | {:error, [validation_error()]} | {:warn, [validation_error()]}

  @doc """
  Validates dimensions for posting in a specific scope.

  This is the main validation function used during policy execution.
  It ensures:
  - All dimension keys are defined
  - All dimension values are valid for their type
  - All required dimensions for the scope are present

  ## Parameters

  - `tenant_id` - The tenant UUID
  - `scope` - The posting scope (e.g., "invoice", "vendor_bill", "journal_entry")
  - `dimensions` - The dimensions map to validate
  - `opts` - Options:
    - `:mode` - `:strict` (default), `:warn`, or `:permissive`
    - `:actor` - Ash actor for authorization

  ## Returns

  - `:ok` if validation passes
  - `{:error, errors}` if validation fails in strict mode
  - `{:warn, warnings}` if issues found in warn mode
  """
  @spec validate_for_posting(Ecto.UUID.t(), String.t(), map(), keyword()) :: validation_result()
  def validate_for_posting(tenant_id, scope, dimensions, opts \\ []) do
    mode = Keyword.get(opts, :mode, :strict)
    actor = Keyword.get(opts, :actor)

    with {:ok, definitions} <- load_definitions(tenant_id, actor),
         {:ok, required_defs} <- load_required_definitions(tenant_id, scope, actor) do
      errors = []

      # Check for unknown keys
      defined_keys = MapSet.new(definitions, & &1.key)
      unknown_keys = find_unknown_keys(dimensions, defined_keys)
      errors = errors ++ Enum.map(unknown_keys, &{:unknown_key, &1})

      # Check required dimensions are present
      required_keys = MapSet.new(required_defs, & &1.key)
      missing_required = find_missing_required(dimensions, required_keys)
      errors = errors ++ Enum.map(missing_required, &{:missing_required, &1})

      # Check value validity for enum types
      enum_defs = Enum.filter(definitions, &(&1.type == :enum))
      value_errors = validate_enum_values(tenant_id, dimensions, enum_defs, actor)
      errors = errors ++ value_errors

      # Check type validity
      type_errors = validate_types(dimensions, definitions)
      errors = errors ++ type_errors

      format_result(errors, mode)
    end
  end

  @doc """
  Validates a single dimension key-value pair.

  ## Parameters

  - `tenant_id` - The tenant UUID
  - `key` - The dimension key
  - `value` - The dimension value
  - `opts` - Options (same as `validate_for_posting/4`)

  ## Returns

  - `:ok` if valid
  - `{:error, reason}` if invalid
  """
  @spec validate_dimension(Ecto.UUID.t(), String.t(), any(), keyword()) ::
          :ok | {:error, validation_error()}
  def validate_dimension(tenant_id, key, value, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    case Ledger.get_dimension_definition_by_key(key,
           tenant: tenant_id,
           actor: actor,
           authorize?: false
         ) do
      {:ok, [definition]} ->
        validate_value_for_definition(tenant_id, definition, key, value, actor)

      {:ok, []} ->
        {:error, {:unknown_key, key}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns a list of unknown dimension keys that are not defined for the tenant.

  ## Parameters

  - `tenant_id` - The tenant UUID
  - `dimensions` - The dimensions map to check
  - `opts` - Options:
    - `:actor` - Ash actor for authorization

  ## Returns

  A list of unknown key names.
  """
  @spec find_unknown_keys_for_tenant(Ecto.UUID.t(), map(), keyword()) :: [String.t()]
  def find_unknown_keys_for_tenant(tenant_id, dimensions, opts \\ []) when is_map(dimensions) do
    actor = Keyword.get(opts, :actor)

    case load_definitions(tenant_id, actor) do
      {:ok, definitions} ->
        defined_keys = MapSet.new(definitions, & &1.key)
        find_unknown_keys(dimensions, defined_keys)

      {:error, _} ->
        # If we can't load definitions, treat all keys as unknown
        Map.keys(dimensions)
    end
  end

  @doc """
  Returns a list of required dimensions that are missing for a scope.

  ## Parameters

  - `tenant_id` - The tenant UUID
  - `scope` - The posting scope
  - `dimensions` - The dimensions map to check
  - `opts` - Options:
    - `:actor` - Ash actor for authorization

  ## Returns

  A list of missing required dimension keys.
  """
  @spec find_missing_required_for_scope(Ecto.UUID.t(), String.t(), map(), keyword()) :: [
          String.t()
        ]
  def find_missing_required_for_scope(tenant_id, scope, dimensions, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    case load_required_definitions(tenant_id, scope, actor) do
      {:ok, required_defs} ->
        required_keys = MapSet.new(required_defs, & &1.key)
        find_missing_required(dimensions, required_keys)

      {:error, _} ->
        []
    end
  end

  @doc "Validates dimensions against definitions captured in an execution manifest."
  @spec validate_snapshot([map()], String.t(), map(), keyword()) :: validation_result()
  def validate_snapshot(definitions, scope, dimensions, opts \\ [])
      when is_list(definitions) and is_binary(scope) and is_map(dimensions) do
    mode = Keyword.get(opts, :mode, :strict)
    scope = posting_scope(scope)
    definitions_by_key = Map.new(definitions, &{snapshot_field(&1, :key), &1})
    defined_keys = MapSet.new(Map.keys(definitions_by_key))

    required_keys =
      definitions
      |> Enum.filter(fn definition ->
        definition
        |> snapshot_field(:required_scopes)
        |> List.wrap()
        |> Enum.any?(&(posting_scope(to_string(&1)) in [scope, "all"]))
      end)
      |> MapSet.new(&snapshot_field(&1, :key))

    errors =
      Enum.map(find_unknown_keys(dimensions, defined_keys), &{:unknown_key, &1}) ++
        Enum.map(find_missing_required(dimensions, required_keys), &{:missing_required, &1}) ++
        snapshot_value_errors(dimensions, definitions_by_key)

    format_result(errors, mode)
  end

  # Private helper functions

  defp load_definitions(tenant_id, actor) do
    Ledger.list_active_dimension_definitions(tenant: tenant_id, actor: actor, authorize?: false)
  end

  defp load_required_definitions(tenant_id, scope, actor) do
    Ledger.list_dimensions_required_for_scope(posting_scope(scope),
      tenant: tenant_id,
      actor: actor,
      authorize?: false
    )
  end

  # Dimension definitions use short names even when a canonical version uses finance.*.
  defp posting_scope("finance." <> scope), do: scope
  defp posting_scope(scope), do: scope

  defp find_unknown_keys(dimensions, defined_keys) when is_map(dimensions) do
    dimensions
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(defined_keys, &1))
  end

  defp find_missing_required(dimensions, required_keys) when is_map(dimensions) do
    Enum.filter(required_keys, fn key ->
      case Map.get(dimensions, key) do
        nil -> true
        value when is_binary(value) -> String.trim(value) == ""
        _ -> false
      end
    end)
  end

  defp validate_enum_values(tenant_id, dimensions, enum_defs, actor) do
    Enum.flat_map(enum_defs, fn def ->
      case Map.get(dimensions, def.key) do
        nil ->
          []

        value ->
          # Check if using value set
          if Map.get(def.config, "use_value_set", false) do
            case validate_against_value_set(tenant_id, def.id, def.key, value, actor) do
              :ok -> []
              {:error, error} -> [error]
            end
          else
            # Enum without value set - any value is allowed
            []
          end
      end
    end)
  end

  defp validate_against_value_set(tenant_id, definition_id, key, value, actor) do
    case Ledger.get_dimension_value_by_value(definition_id, value,
           tenant: tenant_id,
           actor: actor,
           authorize?: false
         ) do
      {:ok, [%DimensionValue{active: true}]} ->
        :ok

      {:ok, [%DimensionValue{active: false}]} ->
        {:error, {:invalid_value, key, "value '#{value}' is inactive"}}

      {:ok, []} ->
        {:error, {:invalid_value, key, "value '#{value}' is not in the allowed value set"}}

      {:error, _} ->
        {:error, {:invalid_value, key, "failed to validate value '#{value}'"}}
    end
  end

  defp validate_value_for_definition(tenant_id, definition, key, value, actor) do
    case definition.type do
      :enum ->
        if Map.get(definition.config, "use_value_set", false) do
          validate_against_value_set(tenant_id, definition.id, key, value, actor)
        else
          :ok
        end

      :number ->
        if is_number(value) or (is_binary(value) and match?({_, ""}, Float.parse(value))) do
          :ok
        else
          {:error, {:type_mismatch, key, :number, value}}
        end

      :boolean ->
        if is_boolean(value) or value in ["true", "false"] do
          :ok
        else
          {:error, {:type_mismatch, key, :boolean, value}}
        end

      :string ->
        if is_binary(value) do
          :ok
        else
          {:error, {:type_mismatch, key, :string, value}}
        end

      :reference ->
        # Reference validation would require looking up the referenced entity
        # For now, just ensure it's a valid UUID format
        if is_binary(value) and match?({:ok, _}, Ecto.UUID.cast(value)) do
          :ok
        else
          {:error, {:type_mismatch, key, :reference, value}}
        end

      _ ->
        :ok
    end
  end

  defp validate_types(dimensions, definitions) do
    def_by_key = Map.new(definitions, &{&1.key, &1})

    Enum.flat_map(dimensions, fn {key, value} ->
      case Map.get(def_by_key, key) do
        nil ->
          # Unknown key - already handled by find_unknown_keys
          []

        definition ->
          case validate_type_for_value(definition.type, key, value) do
            :ok -> []
            {:error, error} -> [error]
          end
      end
    end)
  end

  defp snapshot_value_errors(dimensions, definitions_by_key) do
    Enum.flat_map(dimensions, fn {key, value} ->
      definitions_by_key
      |> Map.get(key)
      |> snapshot_definition_errors(key, value)
    end)
  end

  defp snapshot_definition_errors(nil, _key, _value), do: []

  defp snapshot_definition_errors(definition, key, value) do
    type = snapshot_field(definition, :type)
    config = snapshot_field(definition, :config) || %{}
    values = snapshot_field(definition, :values) || []

    snapshot_enum_errors(type, config, values, key, value) ++
      snapshot_type_errors(type, key, value)
  end

  defp snapshot_enum_errors(:enum, config, values, key, value) do
    if Map.get(config, "use_value_set", false) and
         not Enum.any?(values, &(snapshot_field(&1, :value) == value)) do
      [{:invalid_value, key, "value '#{value}' is not in the allowed value set"}]
    else
      []
    end
  end

  defp snapshot_enum_errors(_type, _config, _values, _key, _value), do: []

  defp snapshot_type_errors(type, key, value) do
    case validate_type_for_value(type, key, value) do
      :ok -> []
      {:error, error} -> [error]
    end
  end

  defp snapshot_field(map, key),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp validate_type_for_value(:number, _key, value) when is_number(value), do: :ok

  defp validate_type_for_value(:number, key, value) when is_binary(value) do
    case Float.parse(value) do
      {_, ""} -> :ok
      _ -> {:error, {:type_mismatch, key, :number, value}}
    end
  end

  defp validate_type_for_value(:number, key, value),
    do: {:error, {:type_mismatch, key, :number, value}}

  defp validate_type_for_value(:boolean, _key, value) when is_boolean(value), do: :ok
  defp validate_type_for_value(:boolean, _key, value) when value in ["true", "false"], do: :ok

  defp validate_type_for_value(:boolean, key, value),
    do: {:error, {:type_mismatch, key, :boolean, value}}

  defp validate_type_for_value(:string, _key, value) when is_binary(value), do: :ok

  defp validate_type_for_value(:string, key, value),
    do: {:error, {:type_mismatch, key, :string, value}}

  defp validate_type_for_value(_type, _key, _value), do: :ok

  defp format_result([], _mode), do: :ok
  defp format_result(errors, :strict), do: {:error, errors}
  defp format_result(errors, :warn), do: {:warn, errors}
  defp format_result(_errors, :permissive), do: :ok
end

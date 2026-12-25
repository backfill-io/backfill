# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.Execution do
  @moduledoc """
  Executes a resolved policy snapshot without persisting ledger state.

  The posting engine and LedgerCI transition preparation share this boundary so
  policy invocation, currency valuation, and dimension validation cannot drift
  between a speculative plan and the real engine path.
  """

  alias Backfill.Ledger.PostingPeriod
  alias Backfill.Ledger.Reports.DimensionValidator
  alias Backfill.Policies.CurrencyValuation

  require Logger

  @type execution_result ::
          {:ok, %{entry: map(), lines: [map()]}}
          | {:ok, :no_lines}
          | {:error, term()}

  @spec run(module(), map(), map(), :auto_post | :require_approval, map()) ::
          execution_result()
  def run(module, canonical_version, tenant, posting_mode, config) do
    execute(module, canonical_version, tenant, posting_mode, config)
  rescue
    error ->
      {:error,
       %{
         message: Exception.message(error),
         stacktrace: Exception.format_stacktrace(__STACKTRACE__)
       }}
  end

  @doc "Attaches the posting dates and policy lineage used by both persistence and drift replay."
  def journal_entry_attributes(entry, run, version) do
    effective_date = effective_date(version)

    Map.merge(entry, %{
      tenant_id: run.tenant_id,
      policy_id: run.id,
      lineage_kind: :policy_run,
      lineage_key: "policy_run:#{run.id}",
      canonical_document_version_id: run.canonical_document_version_id,
      canonical_document_id: version.document_id,
      effective_date: effective_date,
      posting_period: PostingPeriod.for_date(effective_date)
    })
  end

  @doc "Returns the effective date of the entries a version posts."
  def effective_date(version), do: version.effective_date || version.document_date

  defp execute(module, canonical_version, tenant, posting_mode, config) do
    with {:ok, policy_output} <- module.execute(canonical_version, config),
         {:ok, valued_output} <- value(policy_output, tenant, canonical_version, config),
         :ok <-
           validate_dimensions(
             valued_output,
             canonical_version.document_type,
             posting_mode,
             config
           ) do
      {:ok, valued_output}
    end
  end

  defp value(:no_lines, _tenant, _canonical_version, _config), do: {:ok, :no_lines}

  defp value(%{entry: entry, lines: lines}, tenant, canonical_version, config)
       when is_list(lines) do
    case Map.fetch(config, :exchange_rates) do
      {:ok, exchange_rates} ->
        tenant_snapshot = %{
          id: tenant.id,
          functional_currency: Map.fetch!(config, :functional_currency),
          currency_capability: Map.fetch!(config, :currency_capability)
        }

        CurrencyValuation.value_from_snapshot(
          tenant_snapshot,
          canonical_version,
          entry,
          lines,
          exchange_rates
        )

      :error ->
        CurrencyValuation.value(tenant, canonical_version, entry, lines)
    end
  end

  defp value(other, _tenant, _canonical_version, _config),
    do: {:error, {:invalid_policy_execution_result, other}}

  @doc "Enforce the posting requirements that were warnings while generating a draft."
  def validate_draft_dimensions(lines, type, config) do
    validate_dimensions(%{lines: lines}, type, :auto_post, config)
  end

  defp validate_dimensions(:no_lines, _document_type, _posting_mode, _config), do: :ok

  defp validate_dimensions(%{lines: lines}, document_type, posting_mode, config) do
    mode = if posting_mode == :auto_post, do: :strict, else: :warn
    definitions = Map.get(config, :dimension_definitions, [])

    defined_keys =
      MapSet.new(definitions, fn definition ->
        Map.get(definition, :key) || Map.get(definition, "key")
      end)

    errors =
      lines
      |> Enum.with_index(1)
      |> Enum.flat_map(
        &dimension_errors(&1, definitions, defined_keys, document_type, mode, config)
      )

    if errors == [] do
      :ok
    else
      {:error,
       %{
         type: :dimension_validation,
         errors:
           Enum.map(errors, fn {line_number, error} ->
             %{line: line_number, error: format_dimension_error(error)}
           end)
       }}
    end
  end

  defp dimension_errors(
         {line, line_number},
         definitions,
         defined_keys,
         document_type,
         mode,
         config
       ) do
    fpa_dimensions =
      line
      |> Map.get(:dimensions, %{})
      |> Enum.filter(fn {key, _value} -> MapSet.member?(defined_keys, key) end)
      |> Map.new()

    case DimensionValidator.validate_snapshot(
           definitions,
           document_type,
           fpa_dimensions,
           mode: mode
         ) do
      :ok ->
        []

      {:error, line_errors} ->
        Enum.map(line_errors, &{line_number, &1})

      {:warn, warnings} ->
        Enum.each(warnings, fn warning ->
          Logger.warning(
            "Dimension validation warning on line #{line_number}: #{inspect(warning)}",
            tenant_id: Map.get(config, :tenant_id),
            document_type: document_type
          )
        end)

        []
    end
  end

  defp format_dimension_error({:unknown_key, key}), do: "Unknown dimension key: #{key}"

  defp format_dimension_error({:invalid_value, key, message}),
    do: "Invalid value for #{key}: #{message}"

  defp format_dimension_error({:missing_required, key}),
    do: "Missing required dimension: #{key}"

  defp format_dimension_error({:type_mismatch, key, expected, _value}),
    do: "Type mismatch for #{key}: expected #{expected}"

  defp format_dimension_error(error), do: inspect(error)
  @doc "Orders active runs identically for the policy engine and the transition planner."
  def active_run_sort_key(run) do
    rank =
      case run.status do
        status when status in [:pending, :running] -> 0
        :completed -> 1
        :pending_reversal -> 2
      end

    {rank, run.canonical_document_version_id || "", run.id || ""}
  end
end

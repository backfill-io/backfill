# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.LedgerCI.DriftAnalysis do
  @moduledoc """
  Runs an operational drift check in a read-only transaction on the primary database.

  The check reads completed policy output and its historical execution manifest,
  resolves the same canonical version against the current execution manifest,
  executes that policy without persistence, and feeds the two semantic states to
  the drift report. Alarm reports are returned as successful artifacts: drift is
  diagnostic and must never become a certification gate.
  """

  alias Backfill.Domains.{Ledger, Workflow}
  alias Backfill.Ledger.DeferredPosting
  alias Backfill.LedgerCI.{Comparator, DriftReport, ExecutionManifests, LedgerState}
  alias Backfill.LedgerCI.{SemanticHash, SnapshotTransaction}
  alias Backfill.Policies.{Execution, Registry}
  alias Backfill.Resources.PolicyRun
  alias Backfill.Tenants

  require Ash.Query

  @telemetry_event [:backfill, :ledger_ci, :drift_report, :stop]

  @doc "Runs drift analysis for an explicit affected set of canonical versions."
  @spec run(Ecto.UUID.t(), [Ecto.UUID.t()], keyword()) :: {:ok, map()} | {:error, term()}
  def run(tenant_id, version_ids, opts \\ [])

  def run(tenant_id, version_ids, opts)
      when is_binary(tenant_id) and is_list(version_ids) and version_ids != [] do
    started_at = System.monotonic_time()

    result =
      case Keyword.get(opts, :collector) do
        collector when is_function(collector, 2) -> collector.(tenant_id, version_ids)
        nil -> collect_from_primary(tenant_id, version_ids)
      end
      |> case do
        {:ok, items} when is_list(items) -> {:ok, DriftReport.render_download(items)}
        {:error, _reason} = error -> error
        _invalid -> {:error, :invalid_drift_collector_result}
      end

    emit_telemetry(result, tenant_id, version_ids, started_at)
    result
  end

  def run(_tenant_id, _version_ids, _opts), do: {:error, :invalid_drift_scope}

  @doc "Writes a deterministic JSON attachment without treating alarm status as failure."
  @spec write_report(Ecto.UUID.t(), [Ecto.UUID.t()], Path.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def write_report(tenant_id, version_ids, path, opts \\ []) when is_binary(path) do
    with {:ok, artifact} <- run(tenant_id, version_ids, opts),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, artifact.body) do
      {:ok, artifact |> Map.delete(:body) |> Map.put(:path, path)}
    end
  end

  defp collect_from_primary(tenant_id, version_ids) do
    SnapshotTransaction.run(tenant_id, fn -> collect_items!(tenant_id, version_ids) end)
  rescue
    exception -> {:error, exception}
  end

  defp collect_items!(tenant_id, version_ids) do
    {:ok, tenant} = Tenants.get_tenant(tenant_id)

    runs =
      PolicyRun
      |> Ash.Query.filter(
        status == :completed and
          canonical_document_version_id in ^version_ids and
          not is_nil(journal_entry_id)
      )
      |> Ash.Query.load([:canonical_document_version, journal_entry: [:lines]])
      |> Ash.read!(tenant: tenant_id, authorize?: false)
      |> Enum.sort_by(&{&1.canonical_document_version_id, &1.policy_id, &1.id})

    if runs == [] do
      raise ArgumentError, "drift scope contains no completed policy output"
    end

    accounts =
      Ledger.list_canonical_accounts!(tenant: tenant_id, authorize?: false)
      |> Map.new(&{&1.id, &1})

    Enum.map(runs, &observation!(&1, tenant, accounts))
  end

  defp observation!(run, tenant, accounts) do
    version = run.canonical_document_version
    policy = current_policy!(run, version)
    resolution = ExecutionManifests.resolve(version, policy, tenant, run.posting_mode)

    actual_entries = [SemanticHash.from_journal_entry(run.journal_entry, run)]
    replay_entries = replay_entries!(run, version, policy, tenant, resolution.execution_config)

    comparison =
      Comparator.compare(
        LedgerState.new(financial_entries: actual_entries, accounts: accounts),
        LedgerState.new(financial_entries: replay_entries, accounts: accounts)
      )

    %{
      document_id: run.canonical_document_id,
      document_version_id: run.canonical_document_version_id,
      policy_id: run.policy_id,
      actual_manifest: actual_manifest(run),
      replay_manifest: resolution.components,
      actual_semantic_hash: SemanticHash.hash(actual_entries),
      replay_semantic_hash: SemanticHash.hash(replay_entries),
      line_diff: Map.take(comparison.financial, [:lines_added, :lines_removed, :lines_changed])
    }
  end

  defp current_policy!(run, version) do
    version
    |> Registry.list_applicable_to_document()
    |> Registry.resolve_conflicts(version)
    |> Enum.find(&(&1.id == run.policy_id))
    |> case do
      nil -> raise ArgumentError, "policy #{run.policy_id} is not active for the drift replay"
      policy -> policy
    end
  end

  defp actual_manifest(%{manifest_hash: nil}), do: nil

  defp actual_manifest(run) do
    case Workflow.get_execution_manifest_by_hash(run.manifest_hash,
           tenant: run.tenant_id,
           authorize?: false
         ) do
      {:ok, manifest} -> manifest
      {:error, _reason} -> %{composite_hash: run.manifest_hash}
    end
  end

  defp replay_entries!(run, version, policy, tenant, execution_config) do
    case Execution.run(policy.module, version, tenant, run.posting_mode, execution_config) do
      {:ok, %{entry: entry, lines: lines}} when is_map(entry) and is_list(lines) ->
        replay_entry =
          entry
          |> Execution.journal_entry_attributes(run, version)
          |> DeferredPosting.replay_dates(run.journal_entry)
          |> Map.put(:lines, lines)

        [SemanticHash.from_journal_entry(replay_entry, run)]

      {:ok, :no_lines} ->
        []

      {:error, reason} ->
        raise "current-manifest drift replay failed: #{inspect(reason)}"

      other ->
        raise "current-manifest drift replay returned invalid output: #{inspect(other)}"
    end
  end

  defp emit_telemetry(result, tenant_id, version_ids, started_at) do
    {status, alarm_count} =
      case result do
        {:ok, %{status: status, body: body}} ->
          alarm_count =
            case Jason.decode(body) do
              {:ok, %{"alarms" => alarms}} when is_list(alarms) -> length(alarms)
              _other -> 0
            end

          {status, alarm_count}

        {:error, _reason} ->
          {:failed, 0}
      end

    :telemetry.execute(
      @telemetry_event,
      %{
        duration: System.monotonic_time() - started_at,
        version_count: length(version_ids),
        alarm_count: alarm_count
      },
      %{
        status: status,
        tenant_id: tenant_id
      }
    )
  end
end

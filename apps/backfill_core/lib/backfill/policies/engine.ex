# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Policies.Engine do
  @moduledoc """
  Orchestrates the execution of accounting policies against canonical documents.

  Responsible for:
  1. Identifying applicable policies for a given canonical document version.
  2. Managing the lifecycle of a PolicyRun (pending -> running -> completed/failed).
  3. Persisting the resulting Journal Entries and Lines.
  4. Handling version supersession and reversal based on posting mode.

  ## Version Handling

  When a new version arrives for a document that already has journal entries:

  - **Draft JE**: Supersede it (never hit the GL)
  - **Posted JE + auto_post mode**: Create and post reversal, then post new
  - **Posted JE + require_approval mode**: Create draft reversal + new JE in approval set
  - **Pending reversal**: Supersede draft entries, carry forward original to new approval set
  - **Closed period**: An unchanged replacement posts with its reversal on the first open
    date. A payment, or a replacement that changes the journal, is rejected.
  - **Late version**: Skip it when posting it in order would have repeated the journal
    next to it. Otherwise quarantine it, because its accounting never reached the ledger.
  """

  import Ecto.Query, only: [from: 2]

  alias Backfill.Domains.Ledger
  alias Backfill.Domains.Workflow
  alias Backfill.Inbox.TaskGenerator

  alias Backfill.ApprovalSettings
  alias Backfill.Ledger.DeferredPosting
  alias Backfill.Ledger.JournalEntryReversal
  alias Backfill.Ledger.PeriodLock
  alias Backfill.LedgerCI.{ExecutionManifests, SnapshotTransaction}
  alias Backfill.Policies.AppliedVoid
  alias Backfill.Policies.Config
  alias Backfill.Policies.Execution, as: PolicyExecution
  alias Backfill.Policies.JournalParty
  alias Backfill.Policies.PaymentLifecycle
  alias Backfill.Policies.Registry
  alias Backfill.Policies.Transition
  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Quarantine
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalVersion
  alias Backfill.Resources.ExecutionManifest
  alias Backfill.Resources.Finance.JournalEntry
  alias Backfill.Resources.PolicyRun
  require Ash.Query
  require Logger

  @doc """
  Triggers policy execution for a specific canonical document version.
  Finds all applicable policies and runs them in priority order.

  Policies are resolved with conflict detection:
  - Ordered by priority (lower number = higher priority)
  - Exclusive policies stop further policy execution
  - Telemetry emitted when policies are skipped due to conflicts

  ## Tombstone Handling

  Standalone tombstones reverse active postings within the same serialized
  boundary. Non-GL documents retain their existing caller-owned Ash void
  transaction, including any required reversals.
  """
  def run_for_canonical(canonical_version) do
    cond do
      tombstone?(canonical_version) ->
        run_document_reversal_transition(canonical_version, :tombstone_reversed)

      PaymentLifecycle.payment?(canonical_version) and
          not PaymentLifecycle.completed?(canonical_version) ->
        run_document_reversal_transition(canonical_version, :payment_not_completed)

      not PaymentLifecycle.payment?(canonical_version) and
          superseded_posting?(canonical_version) ->
        late_version_result(canonical_version)

      true ->
        run_policies_for_canonical(canonical_version)
    end
  end

  @doc "Retries one exact failed policy run with a caller-authenticated execution snapshot."
  def retry_failed_run_exact(canonical_version, failed_run, policy_meta, expected_components)
      when is_map(policy_meta) and is_map(expected_components) do
    SnapshotTransaction.assert_active!()

    PaymentLifecycle.run_current(canonical_version, fn current ->
      if PaymentLifecycle.payment?(current) and not PaymentLifecycle.completed?(current),
        do: {:error, :payment_policy_not_completed},
        else: retry_current_run_exact(current, failed_run, policy_meta, expected_components)
    end)
  end

  def retry_failed_run_exact(_version, _run, _policy_meta, _components),
    do: {:error, :policy_retry_evidence_invalid}

  defp retry_current_run_exact(canonical_version, failed_run, policy_meta, expected_components) do
    tenant_id = canonical_version.tenant_id
    tenant = load_tenant(tenant_id)
    posting_mode = Config.get_posting_mode(policy_meta, tenant, canonical_version.document_type)

    resolved = ExecutionManifests.resolve(canonical_version, policy_meta, tenant, posting_mode)
    current = resolved.components

    release_stripped_code_component =
      ExecutionManifests.release_stripped_code_component(current.code_component)

    with true <- failed_run.tenant_id == tenant_id,
         true <- failed_run.status == :failed,
         true <- failed_run.policy_id == policy_meta.id,
         true <- failed_run.canonical_document_version_id == canonical_version.id,
         true <- failed_run.canonical_document_id == canonical_version.document_id,
         true <- current.config_hash == expected_components["config_hash"],
         true <- current.clock_hash == expected_components["clock_hash"],
         true <-
           get_in(current, [:code_component, "policy_module"]) ==
             expected_components["policy_module"],
         true <-
           release_stripped_code_component ==
             expected_components["release_stripped_code_component"],
         true <-
           ExecutionManifests.release_stripped_code_hash(current.code_component) ==
             expected_components["release_stripped_code_hash"] do
      run_single_policy_execution(
        canonical_version,
        policy_meta,
        posting_mode,
        tenant_id,
        false,
        execution_snapshot: resolved
      )
    else
      false -> {:error, :policy_retry_evidence_changed}
    end
  end

  if Application.compile_env(:backfill_core, :environment) == :test do
    @doc false
    def transition_helper_for_test(:mark_journal_entry_reversed, journal_entry, tenant_id) do
      mark_journal_entry_reversed(journal_entry, tenant_id)
    end

    defp transition_checkpoint(stage) do
      case Process.get(:policy_transition_fault) do
        {^stage, fault} when is_function(fault, 0) -> fault.()
        _ -> :ok
      end
    end
  else
    defp transition_checkpoint(_stage), do: :ok
  end

  defp tombstone?(%{version_type: :tombstone}), do: true
  defp tombstone?(%{version_type: "tombstone"}), do: true
  defp tombstone?(_), do: false

  defp run_document_reversal_transition(version, outcome) do
    execute = fn ->
      PaymentLifecycle.run_current(version, &reverse_current_version(&1, outcome))
    end

    registered_posting? =
      Enum.any?(
        GlMutationRegistry.resources() ++
          GlMutationRegistry.posting_sources() ++ [GlMutationRegistry.manual_journal()],
        &(version.document_type in &1.document_types)
      )

    if Repo.in_transaction?() and not registered_posting? do
      execute.()
    else
      Transition.run(
        version,
        execute,
        &record_transition_failure(version, nil, &1)
      )
    end
  end

  @successor_states_including_drafts [:draft, :pending, :posted, :pending_reversal, :reversed]

  defp reverse_current_version(current, :tombstone_reversed) do
    receipt =
      Repo.with_tenant(current.tenant_id, fn ->
        Repo.get_by(AppliedVoid,
          version_id: current.id,
          document_id: current.document_id,
          tenant_id: current.tenant_id
        )
      end)

    case receipt do
      %{confirmed: true} ->
        {:ok, {:tombstone_reversed, 0}}

      %{confirmed: false} ->
        reverse_document_postings(current, :tombstone_reversed)

      nil ->
        reverse_unprocessed_version(current, :tombstone_reversed)
    end
  end

  defp reverse_current_version(current, outcome),
    do: reverse_unprocessed_version(current, outcome)

  defp reverse_unprocessed_version(current, outcome) do
    if superseded_posting?(current, @successor_states_including_drafts) do
      late_version_result(current)
    else
      if outcome == :tombstone_reversed, do: emit_tombstone_telemetry(current)
      reverse_document_postings(current, outcome)
    end
  end

  defp approval_required_but_not_approved?(tenant, version) do
    ApprovalSettings.unapproved_document?(
      version.document_type,
      version.payload,
      ApprovalSettings.requires_approval?(tenant, version.document_type)
    )
  end

  defp reverse_document_postings(canonical_version, outcome) do
    eligible_versions =
      if tombstone?(canonical_version) do
        preceding_versions(from(v in CanonicalVersion, select: v.id), canonical_version)
      end

    tenant_id = canonical_version.tenant_id
    document_id = canonical_version.document_id

    Logger.info(
      "Reversing active journal entries for an inactive document",
      version_id: canonical_version.id,
      document_id: document_id,
      tenant_id: tenant_id
    )

    # Find all active (non-reversed) JEs for this document and reverse them
    active_entries =
      find_active_journal_entries_for_document(document_id, tenant_id, eligible_versions)

    runs = find_active_runs_to_reverse(document_id, tenant_id, eligible_versions)

    with :ok <- verify_void_lineage(canonical_version, active_entries, runs),
         {:ok, reversals} <- reverse_active_entries(canonical_version, active_entries),
         :ok <- reverse_active_runs(tenant_id, runs),
         :ok <-
           if(tombstone?(canonical_version), do: AppliedVoid.record(canonical_version), else: :ok) do
      {:ok, {outcome, length(reversals)}}
    end
  end

  defp verify_void_lineage(version, entries, runs) do
    # Pre-version journals can be reversed at the head. Once another version
    # exists we cannot attribute them to either side of this void.
    if tombstone?(version) and
         Enum.any?(entries ++ runs, &is_nil(&1.canonical_document_version_id)) and
         Repo.with_tenant(version.tenant_id, fn -> Repo.exists?(later_versions(version)) end) do
      {:error, {:ambiguous_void_lineage, version.id}}
    else
      :ok
    end
  end

  defp reverse_active_entries(version, entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, reversals} ->
      case reverse_inactive_entry(entry, version) do
        {:ok, result} -> {:cont, {:ok, [result | reversals]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp reverse_inactive_entry(%{status: status} = journal, version)
       when status in [:draft, :pending] do
    # Draft entries can just be superseded (never hit the GL).
    with :ok <- supersede_journal_entry(journal, nil, version.tenant_id),
         do: {:ok, :superseded}
  end

  defp reverse_inactive_entry(%{status: status} = journal, version)
       when status in [:posted, :pending_reversal] do
    reverse_posted_tombstone_entry(
      journal,
      status,
      version.tenant_id,
      version.document_id,
      version
    )
  end

  defp reverse_inactive_entry(_journal, _version), do: {:ok, :skipped}

  defp reverse_posted_tombstone_entry(
         je,
         status,
         tenant_id,
         document_id,
         canonical_version
       ) do
    case supersede_pending_reversal_drafts(je, status, tenant_id) do
      :ok ->
        case create_reversal_entry(je, :posted, nil, tenant_id, canonical_version) do
          {:ok, reversal_je} ->
            case mark_journal_entry_reversed(je, tenant_id) do
              :ok ->
                Logger.info("Created reversal JournalEntry #{reversal_je.id} for #{je.id}")
                {:ok, :reversed}

              {:error, reason} ->
                Logger.error(
                  "Failed to mark tombstone JournalEntry reversed after reversal creation",
                  journal_entry_id: je.id,
                  reversal_entry_id: reversal_je.id,
                  document_id: document_id,
                  tenant_id: tenant_id,
                  reason: inspect(reason)
                )

                {:error, reason}
            end

          {:error, {:active_reversal_exists, reversal_entry_id}} ->
            Logger.warning(
              "Skipping tombstone reversal because an active reversal already exists",
              journal_entry_id: je.id,
              reversal_entry_id: reversal_entry_id,
              document_id: document_id,
              tenant_id: tenant_id
            )

            {:ok, :skipped}

          {:error, reason} ->
            Logger.error(
              "Tombstone reversal JournalEntry creation failed",
              journal_entry_id: je.id,
              document_id: document_id,
              tenant_id: tenant_id,
              reason: inspect(reason)
            )

            {:error, reason}
        end

      {:error, reason} ->
        Logger.error(
          "Failed to supersede tombstone pending-reversal drafts",
          journal_entry_id: je.id,
          document_id: document_id,
          tenant_id: tenant_id,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  defp supersede_pending_reversal_drafts(je, :pending_reversal, tenant_id) do
    supersede_approval_set_drafts(je.approval_set_id, tenant_id)
  end

  defp supersede_pending_reversal_drafts(_je, _status, _tenant_id), do: :ok

  defp find_active_journal_entries_for_document(document_id, tenant_id, eligible_versions) do
    query =
      from(e in JournalEntry,
        where:
          e.tenant_id == ^tenant_id and
            e.canonical_document_id == ^document_id and
            e.status in [:draft, :pending, :posted, :pending_reversal] and
            is_nil(e.reverses_entry_id)
      )

    Repo.with_tenant(tenant_id, fn ->
      Repo.all(restrict_reversal_versions(query, eligible_versions))
    end)
  end

  defp restrict_reversal_versions(query, nil), do: query

  defp restrict_reversal_versions(query, eligible_versions) do
    from(record in query,
      where:
        is_nil(record.canonical_document_version_id) or
          record.canonical_document_version_id in subquery(eligible_versions)
    )
  end

  defp find_active_runs_to_reverse(document_id, tenant_id, eligible_versions) do
    query =
      from(r in PolicyRun,
        where:
          r.tenant_id == ^tenant_id and
            r.canonical_document_id == ^document_id and
            r.status not in [:reversed, :superseded, :failed]
      )

    Repo.with_tenant(tenant_id, fn ->
      Repo.all(restrict_reversal_versions(query, eligible_versions))
    end)
  end

  defp reverse_active_runs(tenant_id, runs) do
    Enum.reduce_while(runs, :ok, fn run, :ok ->
      case supersede_run(run, tenant_id) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp run_policies_for_canonical(canonical_version) do
    # Use document_type from the version itself (no need to load document)
    document_info = %{
      document_type: canonical_version.document_type,
      tenant_id: canonical_version.tenant_id,
      id: canonical_version.document_id
    }

    # Get policies ordered by priority
    all_policies = Registry.list_applicable_to_document(document_info)

    # Resolve conflicts (handles exclusive policies)
    policies = Registry.resolve_conflicts(all_policies, document_info)

    results =
      Enum.map(policies, fn policy ->
        run_single_policy(canonical_version, policy)
      end)

    case Enum.find(results, &match?({:error, :payment_policy_busy}, &1)) do
      nil -> {:ok, results}
      busy -> busy
    end
  end

  @doc """
  Replay policies on a set of canonical versions.

  Used for:
  - Re-processing documents after policy changes
  - Backfilling journal entries for historical documents
  - Testing policy changes before deploying

  ## Options

  - `:dry_run` (boolean) - When true, executes policies but doesn't persist results.
    Returns what would be created without modifying the database. Default: false.
  - `:force` (boolean) - When true, re-runs policies even if already posted.
    Default: false (skips already-posted versions).
  - `:policy_ids` (list) - Specific policy IDs to run. Default: all applicable.

  ## Examples

      # Dry run to preview what would happen
      {:ok, results} = Engine.replay_policies(tenant_id, version_ids, dry_run: true)

      # Force replay all policies
      {:ok, results} = Engine.replay_policies(tenant_id, version_ids, force: true)

      # Replay specific policy only
      {:ok, results} = Engine.replay_policies(tenant_id, version_ids,
        policy_ids: ["uuid-here"])
  """
  def replay_policies(tenant_id, version_ids, opts \\ []) do
    dry_run = Keyword.get(opts, :dry_run, false)
    force = Keyword.get(opts, :force, false)
    policy_ids_filter = Keyword.get(opts, :policy_ids)

    emit_replay_start_telemetry(tenant_id, version_ids, opts)
    start_time = System.monotonic_time()

    results =
      version_ids
      |> load_versions(tenant_id)
      |> Enum.map(fn version ->
        replay_single_version(version, tenant_id, dry_run, force, policy_ids_filter)
      end)

    summary = summarize_replay_results(results)
    emit_replay_complete_telemetry(tenant_id, summary, start_time, opts)

    {:ok, %{results: results, summary: summary}}
  end

  defp load_versions(version_ids, tenant_id) do
    require Ash.Query

    Backfill.Resources.CanonicalVersion
    |> Ash.Query.filter(id in ^version_ids)
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.read!()
  end

  defp replay_single_version(version, tenant_id, dry_run, force, policy_ids_filter) do
    # Skip tombstones
    if tombstone?(version) do
      %{version_id: version.id, status: :skipped, reason: :tombstone}
    else
      replay_version_policies(version, tenant_id, dry_run, force, policy_ids_filter)
    end
  end

  defp replay_version_policies(version, tenant_id, dry_run, force, policy_ids_filter) do
    # Use document_type from the version itself (no need to load document)
    document_info = %{
      document_type: version.document_type,
      tenant_id: tenant_id,
      id: version.document_id
    }

    all_policies = Registry.list_applicable_to_document(document_info)
    policies = Registry.resolve_conflicts(all_policies, document_info)

    # Filter by specific policy IDs if provided
    policies =
      if policy_ids_filter do
        Enum.filter(policies, &(&1.id in policy_ids_filter))
      else
        policies
      end

    results =
      Enum.map(policies, fn policy ->
        replay_single_policy(version, policy, dry_run, force)
      end)

    %{version_id: version.id, policy_results: results}
  end

  defp replay_single_policy(version, policy_meta, dry_run, force) do
    tenant_id = version.tenant_id
    policy_id = policy_meta.id
    module = policy_meta.module

    existing = find_existing_run(policy_id, version.id, tenant_id)

    cond do
      # Already completed and not forcing - skip
      existing && existing.status == :completed && !force ->
        %{policy_id: policy_id, status: :skipped, reason: :already_completed}

      # Dry run mode - execute but don't persist
      dry_run ->
        execute_dry_run(version, module, policy_meta)

      # Normal execution
      true ->
        policy_id
        |> format_replay_result(run_single_policy(version, policy_meta, force: force))
    end
  end

  defp format_replay_result(policy_id, {:ok, :already_processed}),
    do: %{policy_id: policy_id, status: :skipped, reason: :already_processed}

  defp format_replay_result(policy_id, {:ok, :late_data_quarantined}),
    do: %{policy_id: policy_id, status: :skipped, reason: :late_data_quarantined}

  defp format_replay_result(policy_id, {:ok, :no_lines}),
    do: %{policy_id: policy_id, status: :skipped, reason: :no_lines}

  defp format_replay_result(policy_id, {:ok, :skipped_unapproved}),
    do: %{policy_id: policy_id, status: :skipped, reason: :unapproved_document}

  defp format_replay_result(policy_id, {:ok, reason})
       when reason in [
              :skipped_superseded_payment,
              :skipped_superseded_version,
              :skipped_payment_not_completed
            ],
       do: %{policy_id: policy_id, status: :skipped, reason: reason}

  defp format_replay_result(policy_id, {:ok, run}),
    do: %{policy_id: policy_id, status: :success, run_id: run.id}

  defp format_replay_result(policy_id, {:error, reason}),
    do: %{policy_id: policy_id, status: :error, reason: reason}

  defp execute_dry_run(version, module, policy_meta) do
    config = %{
      account_map: Config.account_map_for_tenant(version.tenant_id),
      journal_party_name: JournalParty.resolve(version.tenant_id, module, version.payload),
      tenant_id: version.tenant_id
    }

    try do
      case module.execute(version, config) do
        {:ok, %{entry: entry_attrs, lines: line_attrs}} ->
          %{
            policy_id: policy_meta.id,
            status: :dry_run_success,
            would_create: %{
              journal_entry: entry_attrs,
              lines: line_attrs,
              line_count: length(line_attrs)
            }
          }

        {:ok, :no_lines} ->
          %{policy_id: policy_meta.id, status: :skipped, reason: "No journal lines needed"}

        {:error, reason} ->
          %{policy_id: policy_meta.id, status: :dry_run_error, reason: reason}
      end
    rescue
      e ->
        %{
          policy_id: policy_meta.id,
          status: :dry_run_error,
          reason: Exception.message(e)
        }
    end
  end

  defp summarize_replay_results(results) do
    flat_policy_results =
      results
      |> Enum.flat_map(fn
        %{policy_results: pr} -> pr
        %{status: status, reason: reason} -> [%{status: status, reason: reason}]
      end)

    %{
      total_versions: length(results),
      total_policies: length(flat_policy_results),
      success: Enum.count(flat_policy_results, &(&1.status == :success)),
      skipped: Enum.count(flat_policy_results, &(&1.status == :skipped)),
      dry_run_success: Enum.count(flat_policy_results, &(&1.status == :dry_run_success)),
      errors: Enum.count(flat_policy_results, &(&1.status in [:error, :dry_run_error]))
    }
  end

  defp emit_replay_start_telemetry(tenant_id, version_ids, opts) do
    :telemetry.execute(
      [:backfill, :policy, :replay, :start],
      %{version_count: length(version_ids)},
      %{
        tenant_id: tenant_id,
        dry_run: Keyword.get(opts, :dry_run, false),
        force: Keyword.get(opts, :force, false)
      }
    )
  end

  defp emit_replay_complete_telemetry(tenant_id, summary, start_time, opts) do
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:backfill, :policy, :replay, :complete],
      %{
        duration: duration,
        success_count: summary.success,
        skipped_count: summary.skipped,
        error_count: summary.errors
      },
      %{
        tenant_id: tenant_id,
        dry_run: Keyword.get(opts, :dry_run, false),
        force: Keyword.get(opts, :force, false)
      }
    )
  end

  defp run_single_policy(canonical_version, policy_meta, opts \\ []) do
    run_single_policy_execution(
      canonical_version,
      policy_meta,
      nil,
      canonical_version.tenant_id,
      Keyword.get(opts, :force, false)
    )
  end

  defp run_single_policy_execution(
         canonical_version,
         policy_meta,
         posting_mode,
         tenant_id,
         force?,
         opts \\ []
       ) do
    execute = fn current ->
      execute_current_policy(current, policy_meta, posting_mode, tenant_id, force?, opts)
    end

    # The transition owns rollback and durable failure evidence; payment locks
    # and current-head checks must run inside that same snapshot.
    Transition.run(
      canonical_version,
      fn -> PaymentLifecycle.run_current(canonical_version, execute) end,
      &record_transition_failure(canonical_version, policy_meta, &1)
    )
    |> case do
      {:error, {:transition_execution_failed, failure}} -> {:error, failure.reason}
      result -> result
    end
  end

  defp execute_current_policy(current, policy_meta, posting_mode, tenant_id, force?, opts) do
    tenant = load_tenant(tenant_id)

    posting_mode =
      posting_mode || Config.get_posting_mode(policy_meta, tenant, current.document_type)

    cond do
      PaymentLifecycle.payment?(current) and not PaymentLifecycle.completed?(current) ->
        with {:ok, _} <- reverse_document_postings(current, :payment_not_completed),
             do: {:ok, :skipped_payment_not_completed}

      approval_required_but_not_approved?(tenant, current) ->
        {:ok, :skipped_unapproved}

      # Check drafts under the document lock, after skipping unapproved
      # submissions. An older job must never supersede a newer review.
      superseded_posting?(current, @successor_states_including_drafts) ->
        late_version_result(current, [policy_meta])

      true ->
        with :ok <- apply_preceding_voids(current) do
          transition_policy_run(current, policy_meta, posting_mode, tenant_id, force?, opts)
        end
    end
  end

  # A correction can reach the worker before a previously recorded void. Apply
  # that void before deciding what needs approval.
  # The document lock and snapshot cover both the reversal and the correction.
  defp apply_preceding_voids(current) do
    voids =
      from(v in CanonicalVersion,
        left_join: receipt in AppliedVoid,
        on: receipt.version_id == v.id and receipt.tenant_id == v.tenant_id and receipt.confirmed,
        where: v.version_type == :tombstone and is_nil(receipt.version_id),
        order_by: [asc_nulls_first: v.version_sequence, asc: v.recorded_at, asc: v.id]
      )
      |> preceding_versions(current)

    Repo.with_tenant(current.tenant_id, fn -> Repo.all(voids) end)
    |> Enum.reduce_while(:ok, fn void, :ok ->
      case reverse_document_postings(void, :tombstone_reversed) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = failure -> {:halt, failure}
      end
    end)
  end

  defp preceding_versions(query, version) do
    query =
      from(v in query,
        where:
          v.tenant_id == ^version.tenant_id and
            v.document_id == ^version.document_id and v.id != ^version.id
      )

    case {Map.get(version, :version_sequence), Map.get(version, :recorded_at)} do
      {nil, nil} ->
        from(v in query, where: false)

      {nil, at} ->
        from(v in query, where: v.recorded_at < ^at)

      {sequence, nil} ->
        from(v in query, where: v.version_sequence < ^sequence)

      {sequence, at} ->
        from(v in query,
          where:
            v.version_sequence < ^sequence or
              (is_nil(v.version_sequence) and v.recorded_at < ^at)
        )
    end
  end

  defp transition_policy_run(
         canonical_version,
         policy_meta,
         posting_mode,
         tenant_id,
         force?,
         opts
       ) do
    # Handle existing runs at document level (not version level)
    case handle_existing_runs(canonical_version, policy_meta, posting_mode, tenant_id, force?) do
      {:ok, :already_processed} ->
        # This exact version already has a completed run
        Logger.info(
          "Policy #{policy_meta.id} already completed for version #{canonical_version.id}"
        )

        {:ok, :already_processed}

      {:ok, {:create_new, nil}} ->
        # No existing runs or all superseded - create fresh
        create_and_execute_run(canonical_version, policy_meta, posting_mode, nil, opts)

      {:ok, {:create_draft_with_approval_set, approval_set_id}} ->
        # require_approval mode with existing posted JE - create draft linked to approval set
        create_and_execute_run(
          canonical_version,
          policy_meta,
          :require_approval,
          approval_set_id,
          opts
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Load tenant for posting mode resolution
  defp load_tenant(tenant_id) do
    Backfill.Resources.Tenant
    |> Ash.Query.filter(id == ^tenant_id)
    |> Ash.read_one!()
  end

  @doc """
  Handles existing PolicyRuns for a document when a new version arrives.

  Returns:
  - `{:ok, :already_processed}` - This exact version already has a completed run
  - `{:ok, {:create_new, nil}}` - No active runs, create fresh
  - `{:ok, {:create_draft_with_approval_set, approval_set_id}}` - Create draft linked to approval set
  - `{:error, reason}` - Error occurred
  """
  def handle_existing_runs(canonical_version, policy_meta, posting_mode, tenant_id) do
    handle_existing_runs(canonical_version, policy_meta, posting_mode, tenant_id, false)
  end

  defp handle_existing_runs(canonical_version, policy_meta, posting_mode, tenant_id, force?) do
    policy_id = policy_meta.id
    version_id = canonical_version.id

    # First check if this exact version already has a run
    case find_existing_run_for_version(policy_id, version_id, tenant_id) do
      %{status: :completed} when force? ->
        handle_document_level_runs(canonical_version, policy_meta, posting_mode, tenant_id)

      %{status: :completed} = _run ->
        {:ok, :already_processed}

      %{status: status} when status in [:pending, :running, :pending_reversal] ->
        # Replaying the original must not replace its pending correction.
        {:ok, :already_processed}

      %{status: :failed} = failed_run ->
        handle_failed_run_for_retry(
          failed_run,
          canonical_version,
          policy_meta,
          posting_mode,
          tenant_id
        )

      %{status: status} = run when status in [:reversed, :superseded] ->
        Logger.info(
          "PolicyRun #{run.id} is already #{status} for version #{version_id}; skipping retry"
        )

        {:ok, :already_processed}

      _ ->
        # Check for existing runs at document level
        handle_document_level_runs(canonical_version, policy_meta, posting_mode, tenant_id)
    end
  end

  defp handle_document_level_runs(canonical_version, policy_meta, posting_mode, tenant_id) do
    policy_id = policy_meta.id
    document_id = canonical_version.document_id

    # Query for active runs at document level
    # Active = not in terminal states (reversed, superseded, failed)
    existing_runs = find_active_runs_for_document(policy_id, document_id, tenant_id)

    if existing_runs == [] do
      {:ok, {:create_new, nil}}
    else
      # Process each existing run
      process_existing_runs(existing_runs, canonical_version, posting_mode, tenant_id)
    end
  end

  defp process_existing_runs(existing_runs, canonical_version, posting_mode, tenant_id) do
    Enum.reduce_while(existing_runs, {:ok, {:create_new, nil}}, fn run, _acc ->
      case process_single_existing_run(run, canonical_version, posting_mode, tenant_id) do
        {:ok, :continue} ->
          {:cont, {:ok, {:create_new, nil}}}

        {:ok, {:create_draft_with_approval_set, approval_set_id}} ->
          {:halt, {:ok, {:create_draft_with_approval_set, approval_set_id}}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp process_single_existing_run(run, canonical_version, posting_mode, tenant_id) do
    case run.status do
      status when status in [:pending, :running] ->
        # New version arrived before old finished - supersede it
        case supersede_run(run, tenant_id) do
          :ok -> {:ok, :continue}
          {:error, reason} -> {:error, reason}
        end

      status when status in [:completed, :pending_reversal] ->
        handle_completed_run(run, canonical_version, posting_mode, tenant_id)
    end
  end

  defp handle_completed_run(run, canonical_version, posting_mode, tenant_id) do
    # Load the journal entry to check its status
    case load_journal_entry(run.journal_entry_id, tenant_id) do
      nil ->
        # No JE found - just supersede the run
        case supersede_run(run, tenant_id) do
          :ok -> {:ok, :continue}
          {:error, reason} -> {:error, reason}
        end

      journal_entry ->
        handle_journal_entry_status(
          journal_entry,
          run,
          canonical_version,
          posting_mode,
          tenant_id
        )
    end
  end

  defp handle_journal_entry_status(journal_entry, run, canonical_version, posting_mode, tenant_id) do
    case journal_entry.status do
      :draft ->
        # Never hit GL - can supersede
        with :ok <- supersede_journal_entry(journal_entry, canonical_version.id, tenant_id),
             :ok <- supersede_run(run, tenant_id) do
          {:ok, :continue}
        end

      :posted ->
        handle_posted_journal_entry(
          journal_entry,
          run,
          canonical_version,
          posting_mode,
          tenant_id
        )

      :pending_reversal ->
        handle_pending_reversal_entry(journal_entry, canonical_version, tenant_id)

      :reversed ->
        # Guard: JE already reversed; supersede run so it doesn't stay active
        case supersede_run(run, tenant_id) do
          :ok -> {:ok, :continue}
          {:error, reason} -> {:error, reason}
        end

      :superseded ->
        case supersede_run(run, tenant_id) do
          :ok -> {:ok, :continue}
          {:error, reason} -> {:error, reason}
        end

      _ ->
        {:ok, :continue}
    end
  end

  defp handle_posted_journal_entry(
         journal_entry,
         run,
         canonical_version,
         posting_mode,
         tenant_id
       ) do
    case posting_mode do
      :auto_post ->
        # Create and post reversal immediately
        with {:ok, reversal_je} <-
               create_reversal_entry(
                 journal_entry,
                 :posted,
                 nil,
                 tenant_id,
                 canonical_version
               ),
             :ok <- transition_checkpoint(:after_reversal),
             :ok <- mark_journal_entry_reversed(journal_entry, tenant_id),
             :ok <- transition_checkpoint(:after_original_transition),
             :ok <- reverse_run(run, reversal_je.id, tenant_id) do
          {:ok, :continue}
        end

      :require_approval ->
        # Create draft reversal linked via approval_set_id
        approval_set_id = Ecto.UUID.generate()

        with {:ok, _reversal_je} <-
               create_reversal_entry(
                 journal_entry,
                 :draft,
                 approval_set_id,
                 tenant_id,
                 canonical_version
               ),
             :ok <-
               mark_journal_entry_pending_reversal(journal_entry, approval_set_id, tenant_id),
             :ok <- await_reversal_run(run, tenant_id) do
          {:ok, {:create_draft_with_approval_set, approval_set_id}}
        end
    end
  end

  defp handle_pending_reversal_entry(journal_entry, canonical_version, tenant_id) do
    # Only the drafts are obsolete. The original run must stay pending until
    # approval links it to the reversal that actually posts.
    old_approval_set_id = journal_entry.approval_set_id

    # Find the original posted JE that this reversal targets
    original_posted_je = find_original_posted_je(journal_entry, tenant_id)

    with :ok <- supersede_approval_set_drafts(old_approval_set_id, tenant_id) do
      # Create new approval set with reversal for original
      new_approval_set_id = Ecto.UUID.generate()

      if original_posted_je do
        with {:ok, _reversal_je} <-
               create_reversal_entry(
                 original_posted_je,
                 :draft,
                 new_approval_set_id,
                 tenant_id,
                 canonical_version
               ),
             :ok <-
               update_journal_entry_approval_set(
                 original_posted_je,
                 new_approval_set_id,
                 tenant_id
               ) do
          {:ok, {:create_draft_with_approval_set, new_approval_set_id}}
        end
      else
        {:ok, {:create_draft_with_approval_set, new_approval_set_id}}
      end
    end
  end

  defp find_existing_run(policy_id, version_id, tenant_id) do
    require Ash.Query

    Backfill.Resources.PolicyRun
    |> Ash.Query.filter(policy_id == ^policy_id and canonical_document_version_id == ^version_id)
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.read_one()
    |> case do
      {:ok, run} -> run
      _ -> nil
    end
  end

  defp create_policy_run(
         tenant_id,
         policy_id,
         version_id,
         document_id,
         posting_mode,
         manifest_hash
       ) do
    Workflow.create_policy_run(
      %{
        tenant_id: tenant_id,
        policy_id: policy_id,
        canonical_document_version_id: version_id,
        canonical_document_id: document_id,
        posting_mode: posting_mode,
        manifest_hash: manifest_hash
      },
      tenant: tenant_id
    )
  end

  defp transition_status(run, action, args \\ %{}) do
    opts = [tenant: run.tenant_id]

    result =
      case action do
        :run -> Workflow.run_policy_run(run, opts)
        :complete -> Workflow.complete_policy_run(run, args, opts)
        :fail -> Workflow.fail_policy_run(run, args, opts)
      end

    case result do
      {:ok, updated} ->
        Logger.info("Transition #{action} success. New status: #{updated.status}")
        {:ok, updated}

      {:error, error} ->
        Logger.error("Transition #{action} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  defp mark_completed_no_lines(run, start_time, module, manifest) do
    Logger.info(
      "Policy pack #{inspect(module)} produced no lines for run #{run.id} — skipping JE"
    )

    case transition_status(run, :complete, %{}) do
      {:ok, _updated_run} ->
        emit_execution_complete_telemetry(run, start_time, module, 0)
        {:ok, :no_lines}

      {:error, error} ->
        mark_failed(run, error, start_time, module, manifest)
    end
  end

  defp mark_failed(run, reason, start_time, module, manifest) do
    {:error,
     {:transition_execution_failed,
      %{
        run: run,
        manifest: manifest,
        reason: reason,
        error: serialize_error(reason),
        start_time: start_time,
        module: module
      }}}
  end

  # This callback runs after the transaction has restored the prior ledger state.
  # Reuse the exact captured manifest; recapturing here would misattribute inputs.
  defp record_transition_failure(_version, _policy_meta, :payment_policy_busy),
    do: {:error, :payment_policy_busy}

  # Ash rolls back the outer transaction with its changeset and stringifies
  # PostgreSQL errors. A concurrent first manifest insert needs a new snapshot.
  defp record_transition_failure(_version, _policy_meta, %Ash.Changeset{
         resource: ExecutionManifest,
         action_type: :create,
         errors: [
           %Ash.Error.Unknown.UnknownError{
             error: "** (Postgrex.Error) ERROR 40001 (serialization_failure)" <> _
           }
         ]
       }) do
    {:error, :execution_manifest_busy}
  end

  defp record_transition_failure(version, policy_meta, {:transition_execution_failed, failure}) do
    existing = find_existing_run_for_version(policy_meta.id, version.id, version.tenant_id)

    result =
      case existing do
        nil -> persist_failed_attempt(failure)
        %{status: :failed} = run -> {:ok, run}
        _completed_or_reversed -> {:error, :policy_run_already_has_effect}
      end

    evidence_run =
      case result do
        {:ok, run} ->
          create_failure_inbox_task(run)
          run

        {:error, _reason} ->
          quarantine_transition_failure(version, policy_meta.id, failure.reason)
          failure.run
      end

    emit_execution_error_telemetry(
      evidence_run,
      failure.start_time,
      failure.module,
      failure.error
    )

    {:error, failure.reason}
  end

  defp record_transition_failure(version, policy_meta, reason) do
    quarantine_transition_failure(version, policy_meta && policy_meta.id, reason)
    {:error, reason}
  end

  defp persist_failed_attempt(failure) do
    run_attrs =
      failure.run
      |> Map.take([
        :tenant_id,
        :policy_id,
        :canonical_document_version_id,
        :canonical_document_id,
        :manifest_hash,
        :posting_mode
      ])
      |> Map.put(:error, failure.error)

    opts = [tenant: failure.run.tenant_id, authorize?: false]

    with {:ok, _manifest} <- ExecutionManifests.persist(failure.run.tenant_id, failure.manifest) do
      Workflow.record_policy_failure(run_attrs, opts)
    end
  end

  defp create_failure_inbox_task(run) do
    case TaskGenerator.create_from_policy_run(run, tenant_id: run.tenant_id) do
      {:ok, task} ->
        Logger.info("Created inbox task #{task.id} for failed policy run #{run.id}")

      {:already_exists, _task} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to create inbox task for policy run #{run.id}: #{inspect(reason)}")
    end
  end

  defp quarantine_transition_failure(canonical_version, policy_id, reason) do
    tenant_id = Map.get(canonical_version, :tenant_id)

    attrs = %{
      workflow: "policy_engine.#{Map.get(canonical_version, :document_type) || "unknown"}",
      reason: quarantine_reason(reason),
      payload: Map.get(canonical_version, :payload) || %{},
      details: %{
        canonical_document_id: Map.get(canonical_version, :document_id),
        canonical_document_version_id: Map.get(canonical_version, :id),
        policy_id: policy_id,
        error: serialize_error(reason)
      },
      tenant_id: tenant_id
    }

    case Quarantine.create(attrs) do
      {:ok, record} ->
        Logger.error("Quarantined policy state-transition failure",
          tenant_id: tenant_id,
          canonical_document_version_id: Map.get(canonical_version, :id),
          policy_id: policy_id,
          quarantine_id: record.id,
          reason: inspect(reason)
        )

      {:error, quarantine_error} ->
        Logger.error("Failed to quarantine policy state-transition failure",
          tenant_id: tenant_id,
          canonical_document_version_id: Map.get(canonical_version, :id),
          policy_id: policy_id,
          reason: inspect(reason),
          quarantine_error: inspect(quarantine_error)
        )
    end
  end

  defp quarantine_reason(%{type: :failed_policy_run_has_journal_entry}) do
    "policy_run_provenance_conflict"
  end

  defp quarantine_reason({:ambiguous_void_lineage, _void_id}), do: "ambiguous_void_lineage"

  defp quarantine_reason(_reason), do: "state_transition_failed"

  # Serialize errors to JSON-safe maps
  # Handles Ash errors, custom error structs, and plain values
  # IMPORTANT: All output must be JSON-encodable (no structs, PIDs, refs, etc.)

  # Handle Splode.Stacktrace explicitly - convert to string
  defp serialize_error(%Splode.Stacktrace{} = st) do
    %{type: "Splode.Stacktrace", stacktrace: inspect(st)}
  end

  defp serialize_error(%Ash.Error.Unknown{errors: errors}) do
    case Enum.find(errors, &period_closed_error?/1) do
      nil ->
        %{
          type: "Ash.Error.Unknown",
          message: "Unknown error",
          errors: Enum.map(errors, &serialize_error/1)
        }

      period_error ->
        serialize_period_closed_error(period_error)
    end
  end

  defp serialize_error(%Ash.Error.Changes.Required{field: field, resource: resource}) do
    %{
      type: "Ash.Error.Changes.Required",
      message: "#{field} is required",
      field: to_string(field),
      resource: inspect(resource)
    }
  end

  defp serialize_error(%Ash.Error.Invalid{errors: errors}) do
    case Enum.find(errors, &period_closed_error?/1) do
      nil ->
        %{
          type: "Ash.Error.Invalid",
          message: "Invalid changeset",
          errors: Enum.map(errors, &serialize_error/1)
        }

      period_error ->
        serialize_error(period_error)
    end
  end

  defp serialize_error(%Backfill.Ledger.PeriodLock.PeriodClosedError{} = error) do
    %{
      type: :period_closed,
      reason: error.reason,
      entry_date: format_error_date(error.entry_date),
      closed_through: format_error_date(error.closed_through)
    }
  end

  defp serialize_error(%Ash.Error.Unknown.UnknownError{} = error) do
    if period_closed_error?(error) do
      serialize_period_closed_error(error)
    else
      serialize_error(Map.from_struct(error))
    end
  end

  defp serialize_error(%{__struct__: struct_name} = error) do
    # Generic struct handling - extract message if available
    # Ensure message is always a string (not another struct)
    message =
      cond do
        Code.ensure_loaded?(struct_name) and function_exported?(struct_name, :message, 1) ->
          try do
            result = struct_name.message(error)
            to_safe_string(result)
          rescue
            _ -> inspect(error)
          end

        Map.has_key?(error, :message) ->
          to_safe_string(error.message)

        true ->
          inspect(error)
      end

    %{
      type: inspect(struct_name),
      message: message
    }
  end

  defp serialize_error(map) when is_map(map) do
    # Recursively serialize map values
    Map.new(map, fn {k, v} -> {to_safe_string(k), serialize_value(v)} end)
  end

  defp serialize_error(str) when is_binary(str), do: %{message: str}
  defp serialize_error(other), do: %{message: inspect(other)}

  # Convert any value to a JSON-safe string
  defp to_safe_string(value) when is_binary(value), do: value
  defp to_safe_string(value) when is_atom(value), do: to_string(value)
  defp to_safe_string(value) when is_number(value), do: value
  defp to_safe_string(value), do: inspect(value)

  # Serialize values within maps to ensure JSON compatibility
  defp serialize_value(%Splode.Stacktrace{} = st), do: inspect(st)
  defp serialize_value(%_{} = struct), do: serialize_error(struct)
  defp serialize_value(map) when is_map(map), do: serialize_error(map)
  defp serialize_value(list) when is_list(list), do: Enum.map(list, &serialize_value/1)
  defp serialize_value(value) when is_binary(value), do: value
  defp serialize_value(value) when is_atom(value), do: to_string(value)
  defp serialize_value(value) when is_number(value), do: value
  defp serialize_value(value) when is_boolean(value), do: value
  defp serialize_value(nil), do: nil
  # Catch-all for anything else (PIDs, refs, functions, etc.)
  defp serialize_value(value), do: inspect(value)

  defp period_closed_error?(error), do: PeriodLock.period_closed?(error)

  defp serialize_period_closed_error(%Backfill.Ledger.PeriodLock.PeriodClosedError{} = error) do
    serialize_error(error)
  end

  defp serialize_period_closed_error(error) do
    %{
      type: :period_closed,
      reason: PeriodLock.period_closed_reason(error) || "The accounting period is closed."
    }
  end

  defp format_error_date(%Date{} = date), do: Date.to_iso8601(date)
  defp format_error_date(value), do: value

  defp emit_execution_complete_telemetry(run, start_time, module, line_count) do
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:backfill, :policy, :execution, :complete],
      %{duration: duration, line_count: line_count},
      %{
        policy_run_id: run.id,
        policy_id: run.policy_id,
        policy_module: module,
        tenant_id: run.tenant_id,
        canonical_document_version_id: run.canonical_document_version_id
      }
    )
  end

  defp emit_execution_error_telemetry(run, start_time, module, error) do
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:backfill, :policy, :execution, :error],
      %{duration: duration, count: 1},
      %{
        policy_run_id: run.id,
        policy_id: run.policy_id,
        policy_module: module,
        tenant_id: run.tenant_id,
        canonical_document_version_id: run.canonical_document_version_id,
        error: error
      }
    )
  end

  defp emit_tombstone_telemetry(canonical_version) do
    :telemetry.execute(
      [:backfill, :policy, :tombstone],
      %{count: 1},
      %{
        version_id: canonical_version.id,
        document_id: canonical_version.document_id,
        tenant_id: canonical_version.tenant_id
      }
    )
  end

  # ==========================================================================
  # Version handling helper functions
  # ==========================================================================

  defp find_existing_run_for_version(policy_id, version_id, tenant_id) do
    PolicyRun
    |> Ash.Query.filter(policy_id == ^policy_id and canonical_document_version_id == ^version_id)
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.read_one()
    |> case do
      {:ok, run} -> run
      _ -> nil
    end
  end

  defp find_active_runs_for_document(policy_id, document_id, tenant_id) do
    # Active = not in terminal states and not pending_reversal
    # Note: We include pending_reversal in the query to handle it specially
    PolicyRun
    |> Ash.Query.filter(
      policy_id == ^policy_id and
        canonical_document_id == ^document_id and
        status not in [:reversed, :superseded, :failed]
    )
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.read!()
    |> Enum.sort_by(&PolicyExecution.active_run_sort_key/1)
  end

  # Pending and in-flight work is discarded first, then completed drafts. A
  # pending reversal is processed last because it carries the surviving posted
  # entry into the single approval set used by the replacement version.

  defp handle_failed_run_for_retry(
         failed_run,
         canonical_version,
         policy_meta,
         posting_mode,
         tenant_id
       ) do
    if journal_entry_references_run?(failed_run, tenant_id) do
      {:error,
       %{
         type: :failed_policy_run_has_journal_entry,
         policy_run_id: failed_run.id,
         canonical_document_version_id: canonical_version.id
       }}
    else
      Logger.info("Retrying failed PolicyRun #{failed_run.id} with a new run")
      destroy_failed_run_for_retry(failed_run, tenant_id)
      handle_document_level_runs(canonical_version, policy_meta, posting_mode, tenant_id)
    end
  end

  defp journal_entry_references_run?(run, tenant_id) do
    JournalEntry
    |> Ash.Query.filter(policy_id == ^run.id)
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.exists?()
  end

  defp destroy_failed_run_for_retry(run, tenant_id) do
    Ash.destroy!(run, tenant: tenant_id, authorize?: false)
    Logger.info("Destroyed failed PolicyRun #{run.id} to allow retry")
  end

  defp create_and_execute_run(
         canonical_version,
         policy_meta,
         posting_mode,
         approval_set_id,
         opts
       ) do
    tenant_id = canonical_version.tenant_id
    policy_id = policy_meta.id
    module = policy_meta.module
    document_id = canonical_version.document_id

    SnapshotTransaction.assert_active!()
    tenant = load_tenant(tenant_id)

    capture =
      case Keyword.get(opts, :execution_snapshot) do
        %{components: components, execution_config: execution_config} ->
          ExecutionManifests.capture_resolved(tenant, components, execution_config)

        nil ->
          ExecutionManifests.capture(canonical_version, policy_meta, tenant, posting_mode)
      end

    with {:ok, %{manifest: manifest, execution_config: execution_config}} <- capture,
         {:ok, run} <-
           create_policy_run(
             tenant_id,
             policy_id,
             canonical_version.id,
             document_id,
             posting_mode,
             manifest.composite_hash
           ) do
      execute_run_with_approval_set(
        run,
        module,
        canonical_version,
        posting_mode,
        approval_set_id,
        tenant,
        execution_config,
        manifest
      )
    end
  end

  defp execute_run_with_approval_set(
         run,
         module,
         canonical_version,
         posting_mode,
         approval_set_id,
         tenant,
         execution_config,
         manifest
       ) do
    # Transition to running
    {:ok, run} = transition_status(run, :run)
    Logger.info("PolicyRun #{run.id} transitioned to: #{run.status}")

    perform_execution_with_posting_mode(
      run,
      module,
      canonical_version,
      posting_mode,
      approval_set_id,
      tenant,
      execution_config,
      manifest
    )
  end

  defp perform_execution_with_posting_mode(
         run,
         module,
         canonical_version,
         posting_mode,
         approval_set_id,
         tenant,
         config,
         manifest
       ) do
    start_time = System.monotonic_time()

    try do
      case PolicyExecution.run(module, canonical_version, tenant, posting_mode, config) do
        {:ok, %{entry: valued_entry, lines: valued_lines}} ->
          persistence = %{
            module: module,
            posting_mode: posting_mode,
            approval_set_id: approval_set_id,
            canonical_version: canonical_version,
            manifest: manifest
          }

          persist_results_with_posting_mode(
            run,
            valued_entry,
            valued_lines,
            start_time,
            persistence
          )

        {:ok, :no_lines} ->
          mark_completed_no_lines(run, start_time, module, manifest)

        {:error, reason} ->
          mark_failed(run, reason, start_time, module, manifest)
      end
    rescue
      error ->
        mark_failed(
          run,
          %{
            message: Exception.message(error),
            stacktrace: Exception.format_stacktrace(__STACKTRACE__)
          },
          start_time,
          module,
          manifest
        )
    end
  end

  defp persist_results_with_posting_mode(
         run,
         entry_attrs,
         line_attrs,
         start_time,
         persistence
       ) do
    canonical_version = persistence.canonical_version
    posting_mode = persistence.posting_mode
    approval_set_id = persistence.approval_set_id
    module = persistence.module
    manifest = persistence.manifest

    # Determine initial status based on posting mode
    initial_status = if posting_mode == :auto_post, do: :posted, else: :draft
    posted_at = if posting_mode == :auto_post, do: DateTime.utc_now(), else: nil

    # Inject tenant_id into each line for ResolveAccountId change
    lines_with_tenant =
      Enum.map(line_attrs, fn line ->
        Map.put(line, :tenant_id, run.tenant_id)
      end)

    entry_attrs =
      entry_attrs
      |> PolicyExecution.journal_entry_attributes(run, canonical_version)
      |> Map.merge(%{
        status: initial_status,
        posted_at: posted_at,
        approval_set_id: approval_set_id,
        lines: lines_with_tenant
      })
      |> defer_unchanged_posting(run, canonical_version)

    # Return journal validation errors to the transition so it can roll back the
    # entire posting and record the failure against this run and manifest.
    case Ledger.create_journal_entry(entry_attrs,
           tenant: run.tenant_id,
           rollback_on_error?: false
         ) do
      {:ok, journal_entry} ->
        :ok = transition_checkpoint(:after_replacement)

        {:ok, final_run} =
          transition_status(run, :complete, %{journal_entry_id: journal_entry.id})

        :ok = transition_checkpoint(:after_run_completion)

        emit_execution_complete_telemetry(run, start_time, module, length(line_attrs))
        Logger.info("PolicyRun #{run.id} completed, status: #{final_run.status}")
        {:ok, final_run}

      {:error, reason} ->
        Logger.error("Failed to create journal entry: #{inspect(reason)}")
        mark_failed(run, reason, start_time, module, manifest)
    end
  end

  # A payment or credit can settle a document after its period closes. Its new
  # version repeats the posted journal, so date the replacement with the reversal.
  # Settlements never rewrite the payment itself, so its period stays closed.
  defp defer_unchanged_posting(entry_attrs, run, version) do
    with false <- PaymentLifecycle.payment?(version),
         true <- PeriodLock.locked?(run.tenant_id, entry_attrs.entry_date),
         {original, reversal_date} <- replaced_entry(run, version),
         original = Ash.load!(original, [:lines], tenant: run.tenant_id),
         true <- DeferredPosting.same_journal?(original, entry_attrs) do
      DeferredPosting.defer(entry_attrs, reversal_date)
    else
      _ -> entry_attrs
    end
  end

  defp replaced_entry(run, version) do
    query =
      from(reversal in JournalEntry,
        join: original in JournalEntry,
        on:
          original.id == reversal.reverses_entry_id and original.tenant_id == reversal.tenant_id,
        join: replaced in PolicyRun,
        on: replaced.id == original.policy_id and replaced.tenant_id == original.tenant_id,
        where:
          reversal.tenant_id == ^run.tenant_id and
            reversal.canonical_document_id == ^version.document_id and
            reversal.canonical_document_version_id == ^version.id,
        where: reversal.status in [:draft, :posted] and replaced.policy_id == ^run.policy_id,
        order_by: [desc: reversal.inserted_at],
        limit: 1,
        select: {original, reversal.entry_date}
      )

    Repo.with_tenant(run.tenant_id, fn -> Repo.one(query) end)
  end

  defp load_journal_entry(nil, _tenant_id), do: nil

  defp load_journal_entry(journal_entry_id, tenant_id) do
    JournalEntry
    |> Ash.Query.filter(id == ^journal_entry_id)
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.read_one!()
  end

  defp supersede_run(run, tenant_id) do
    case Workflow.supersede_policy_run(run, tenant: tenant_id) do
      {:ok, _updated_run} ->
        Logger.info("Superseded PolicyRun #{run.id}")
        :ok

      {:error, reason} ->
        Logger.error("Failed to supersede PolicyRun #{run.id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp reverse_run(run, reversal_entry_id, tenant_id) do
    case Workflow.reverse_policy_run(run, %{reversal_entry_id: reversal_entry_id},
           tenant: tenant_id
         ) do
      {:ok, _updated_run} ->
        Logger.info("Reversed PolicyRun #{run.id} with reversal entry #{reversal_entry_id}")
        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to reverse PolicyRun #{run.id} with reversal entry #{reversal_entry_id}: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  end

  defp await_reversal_run(run, tenant_id) do
    case Workflow.await_reversal_policy_run(run, tenant: tenant_id) do
      {:ok, _updated_run} ->
        Logger.info("PolicyRun #{run.id} now awaiting reversal approval")
        :ok

      {:error, reason} ->
        Logger.error("Failed to mark PolicyRun #{run.id} awaiting reversal: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp supersede_journal_entry(journal_entry, superseded_by_version_id, tenant_id) do
    case Ledger.mark_superseded_journal_entry(
           journal_entry,
           %{superseded_by_version_id: superseded_by_version_id},
           tenant: tenant_id
         ) do
      {:ok, _updated_journal_entry} ->
        Logger.info("Superseded JournalEntry #{journal_entry.id}")
        :ok

      {:error, reason} ->
        Logger.error("Failed to supersede JournalEntry #{journal_entry.id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp mark_journal_entry_reversed(journal_entry, tenant_id) do
    case Ledger.mark_reversed_journal_entry(journal_entry, tenant: tenant_id) do
      {:ok, _updated_journal_entry} ->
        Logger.info("Marked JournalEntry #{journal_entry.id} as reversed")
        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to mark JournalEntry #{journal_entry.id} as reversed: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp mark_journal_entry_pending_reversal(journal_entry, approval_set_id, tenant_id) do
    case Ledger.mark_pending_reversal_journal_entry(
           journal_entry,
           %{approval_set_id: approval_set_id},
           tenant: tenant_id
         ) do
      {:ok, _updated_journal_entry} ->
        Logger.info(
          "Marked JournalEntry #{journal_entry.id} as pending_reversal " <>
            "with approval_set #{approval_set_id}"
        )

        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to mark JournalEntry #{journal_entry.id} as pending_reversal " <>
            "with approval_set #{approval_set_id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp update_journal_entry_approval_set(journal_entry, approval_set_id, tenant_id) do
    case Ledger.update_approval_set_journal_entry(
           journal_entry,
           %{approval_set_id: approval_set_id},
           tenant: tenant_id
         ) do
      {:ok, _updated_journal_entry} ->
        Logger.info("Updated JournalEntry #{journal_entry.id} approval_set to #{approval_set_id}")

        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to update JournalEntry #{journal_entry.id} approval_set " <>
            "to #{approval_set_id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp create_reversal_entry(
         original_je,
         status,
         approval_set_id,
         tenant_id,
         canonical_version
       ) do
    original_je = Ash.load!(original_je, [:lines], tenant: tenant_id)
    occurrence_version_id = canonical_version && canonical_version.id

    reversal_attrs =
      JournalEntryReversal.build_reversal_attrs(original_je, tenant_id,
        status: status,
        approval_set_id: approval_set_id,
        canonical_document_version_id:
          occurrence_version_id || original_je.canonical_document_version_id
      )

    if is_binary(occurrence_version_id) do
      active_reversal =
        JournalEntry
        |> Ash.Query.filter(
          reverses_entry_id == ^original_je.id and
            status in [:draft, :posted, :pending_reversal]
        )
        |> Ash.Query.set_tenant(tenant_id)
        |> Ash.read_one!()

      case active_reversal do
        %{canonical_document_version_id: ^occurrence_version_id} = existing ->
          {:ok, existing}

        %{id: existing_id} ->
          {:error, {:active_reversal_exists, existing_id}}

        nil ->
          Ledger.create_journal_entry(reversal_attrs, tenant: tenant_id)
      end
    else
      Ledger.create_journal_entry(reversal_attrs, tenant: tenant_id)
    end
  end

  defp superseded_posting?(canonical_version, states \\ [:posted, :pending_reversal, :reversed]) do
    query =
      from(version in later_versions(canonical_version),
        left_join: entry in JournalEntry,
        on:
          entry.canonical_document_version_id == version.id and
            entry.tenant_id == version.tenant_id,
        left_join: applied in AppliedVoid,
        on: applied.version_id == version.id and applied.tenant_id == version.tenant_id,
        where: not is_nil(applied.version_id) or entry.status in ^states
      )

    Repo.with_tenant(canonical_version.tenant_id, fn -> Repo.exists?(query) end)
  end

  defp later_versions(version) do
    at = Map.get(version, :recorded_at)
    sequence = Map.get(version, :version_sequence)

    if is_nil(version.document_id) or is_nil(at) do
      from(v in CanonicalVersion, where: false)
    else
      query =
        from(v in CanonicalVersion,
          where:
            v.tenant_id == ^version.tenant_id and v.document_id == ^version.document_id and
              v.id != ^version.id
        )

      if is_integer(sequence) do
        from(v in query,
          where:
            v.version_sequence > ^sequence or (is_nil(v.version_sequence) and v.recorded_at > ^at)
        )
      else
        from(v in query, where: v.recorded_at > ^at)
      end
    end
  end

  defp load_latest_version_for_document(document_id, tenant_id) do
    Backfill.Resources.CanonicalVersion
    |> Ash.Query.for_read(:get_latest_for_document, %{document_id: document_id})
    |> Ash.Query.set_tenant(tenant_id)
    |> Ash.read_one()
  end

  defp late_version_result(version) do
    policies =
      version
      |> Registry.list_applicable_to_document()
      |> Registry.resolve_conflicts(version)

    late_version_result(version, policies)
  end

  defp late_version_result(version, policies) do
    policy_ids = Enum.map(policies, & &1.id)

    processed_runs =
      from(r in PolicyRun,
        where:
          r.tenant_id == ^version.tenant_id and r.canonical_document_version_id == ^version.id,
        where:
          r.policy_id in ^policy_ids and
            r.status in [:completed, :pending_reversal, :reversed, :superseded],
        select: r.policy_id,
        distinct: true
      )

    processed_ids = Repo.with_tenant(version.tenant_id, fn -> Repo.all(processed_runs) end)

    unprocessed = Enum.reject(policies, &(&1.id in processed_ids))

    cond do
      policies != [] and unprocessed == [] ->
        {:ok, :already_processed}

      unapproved_submission?(version) ->
        {:ok, :skipped_unapproved}

      policies != [] and Enum.all?(unprocessed, &journal_already_posted?(version, &1)) ->
        Logger.info("Skipped a late version whose journal is already recorded",
          tenant_id: version.tenant_id,
          version_id: version.id
        )

        {:ok, :skipped_superseded_version}

      true ->
        quarantine_late_version!(version)
        {:ok, :late_data_quarantined}
    end
  end

  defp unapproved_submission?(version) do
    not tombstone?(version) and not PaymentLifecycle.payment?(version) and
      Repo.with_tenant(version.tenant_id, fn ->
        approval_required_but_not_approved?(load_tenant(version.tenant_id), version)
      end)
  end

  # Concurrent settlements can deliver invoice versions out of order. A version
  # that repeats the journal on either side of it has nothing left to post.
  # Voids and payments change the ledger by other means and always need review.
  defp journal_already_posted?(version, policy) do
    if tombstone?(version) or PaymentLifecycle.payment?(version) do
      false
    else
      {:ok, posted?} =
        SnapshotTransaction.run(version.tenant_id, fn ->
          version
          |> execute_without_posting(policy)
          |> recorded_journal?(version, adjacent_entries(version, policy))
        end)

      posted?
    end
  end

  defp recorded_journal?({:ok, %{entry: entry, lines: lines}}, version, entries) do
    journal =
      Map.merge(entry, %{lines: lines, effective_date: PolicyExecution.effective_date(version)})

    Enum.any?(entries, &DeferredPosting.same_journal?(&1, journal))
  end

  defp recorded_journal?(_no_journal, _version, _entries), do: false

  defp execute_without_posting(version, policy) do
    tenant = load_tenant(version.tenant_id)
    mode = Config.get_posting_mode(policy, tenant, version.document_type)
    %{execution_config: config} = ExecutionManifests.resolve(version, policy, tenant, mode)
    PolicyExecution.run(policy.module, version, tenant, mode, config)
  end

  # Compare only the nearest recorded version on each side. An older journal that
  # an edit has since replaced says nothing about a later version that restores it.
  defp adjacent_entries(version, policy) do
    by =
      if version.version_sequence,
        do: [:version_sequence, :recorded_at, :id],
        else: [:recorded_at, :id]

    ids =
      [
        nearest_entry(preceding_versions(CanonicalVersion, version), policy, desc_nulls_last: by),
        nearest_entry(later_versions(version), policy, asc_nulls_last: by)
      ]
      |> Enum.reject(&is_nil/1)

    from(entry in JournalEntry, where: entry.tenant_id == ^version.tenant_id and entry.id in ^ids)
    |> Repo.all()
    |> Ash.load!([:lines], tenant: version.tenant_id)
  end

  # A void or a run without journal lines left nothing recorded, so it returns nil
  # and hides any journal beyond it. Failed runs and discarded drafts do not count.
  defp nearest_entry(versions, policy, [{direction, fields}]) do
    from(v in versions,
      left_join: run in PolicyRun,
      on:
        run.canonical_document_version_id == v.id and run.tenant_id == v.tenant_id and
          run.policy_id == ^policy.id and
          run.status in [:completed, :pending_reversal, :reversed, :superseded],
      left_join: entry in JournalEntry,
      on:
        entry.id == run.journal_entry_id and entry.tenant_id == run.tenant_id and
          entry.status in ^@successor_states_including_drafts,
      where:
        v.version_type == :tombstone or not is_nil(entry.id) or
          (not is_nil(run.id) and is_nil(run.journal_entry_id)),
      order_by: ^Enum.map(fields, &{direction, &1}),
      limit: 1,
      select: entry.id
    )
    |> Repo.one()
  end

  defp quarantine_late_version!(canonical_version) do
    tenant_id = canonical_version.tenant_id

    latest =
      case load_latest_version_for_document(canonical_version.document_id, tenant_id) do
        {:ok, latest_version} -> latest_version
        _ -> nil
      end

    attrs = %{
      workflow: "policy_engine.#{canonical_version.document_type}",
      reason: "late_data",
      payload: canonical_version.payload,
      details: %{
        incoming_version_id: canonical_version.id,
        incoming_recorded_at: canonical_version.recorded_at,
        latest_version_id: latest && latest.id,
        latest_recorded_at: latest && latest.recorded_at
      },
      tenant_id: tenant_id
    }

    case Quarantine.create(attrs) do
      {:ok, record} ->
        Logger.warning("Late canonical version quarantined",
          tenant_id: tenant_id,
          incoming_version_id: canonical_version.id,
          quarantine_id: record.id
        )

      {:error, reason} ->
        Logger.error("Failed to quarantine late canonical version",
          tenant_id: tenant_id,
          incoming_version_id: canonical_version.id,
          reason: inspect(reason)
        )
    end
  end

  defp find_original_posted_je(pending_reversal_je, tenant_id) do
    # A pending-reversal primary entry is the original even though its status is
    # no longer `:posted`. A pending draft reversal instead points back to the
    # original explicitly.
    if pending_reversal_je.reverses_entry_id do
      load_journal_entry(pending_reversal_je.reverses_entry_id, tenant_id)
    else
      pending_reversal_je
    end
  end

  defp supersede_approval_set_drafts(nil, _tenant_id), do: :ok

  defp supersede_approval_set_drafts(approval_set_id, tenant_id) do
    # Find all draft JEs in this approval set and supersede them
    draft_entries =
      JournalEntry
      |> Ash.Query.filter(
        approval_set_id == ^approval_set_id and
          status == :draft
      )
      |> Ash.Query.set_tenant(tenant_id)
      |> Ash.read!()

    case Enum.reduce_while(draft_entries, :ok, fn je, :ok ->
           case supersede_journal_entry(je, nil, tenant_id) do
             :ok -> {:cont, :ok}
             {:error, reason} -> {:halt, {:error, reason}}
           end
         end) do
      :ok ->
        Logger.info(
          "Superseded #{length(draft_entries)} draft entries in approval_set #{approval_set_id}"
        )

        :ok

      {:error, reason} ->
        Logger.error(
          "Failed to supersede draft entries in approval_set #{approval_set_id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end
end

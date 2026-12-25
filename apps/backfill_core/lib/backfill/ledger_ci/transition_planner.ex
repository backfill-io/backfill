# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.LedgerCI.TransitionPlanner do
  @moduledoc """
  Purely plans the ledger effects of hypothetical canonical-version changes.

  The caller owns every impure concern: loading the current state, resolving an
  execution manifest, and eventually persisting effects. A prepared policy
  bundle contains `:policy_meta`, `:execution_config`, and `:manifest`. It may
  also contain a precomputed `:execution_result`; otherwise the policy module is
  invoked with the prepared config.

  `plan_transition/5` never loads application state. Logical references replace
  generated row and approval-set identifiers, making the returned plan stable
  across runs and suitable for semantic hashing.

  Multiple hypothetical versions are accepted when they affect independent
  documents. Payment/application chains are explicitly escalated to expanded
  review instead of being guessed. Conflict-filtered policy bundles
  for one version execute in registry priority order, matching the real engine.
  """

  alias Backfill.ApprovalSettings
  alias Backfill.Ledger.DeferredPosting
  alias Backfill.Ledger.JournalEntryReversal
  alias Backfill.Ledger.PostingPeriod
  alias Backfill.LedgerCI.{CanonicalJSON, SemanticHash}
  alias Backfill.LedgerCI.TransitionPlanner.{InvariantAdapter, Plan, ReadSet}
  alias Backfill.Policies.{Execution, PaymentLifecycle}

  @active_run_statuses [:pending, :running, :completed, :pending_reversal]
  @idempotent_run_statuses @active_run_statuses ++ [:reversed, :superseded]
  @payment_document_types ["payment", "finance.payment", "bill_payment", "finance.bill_payment"]
  @cross_document_keys ["allocations", "applications", "applied_documents", "applied_to"]
  @statuses_by_string %{
    "pending" => :pending,
    "running" => :running,
    "completed" => :completed,
    "failed" => :failed,
    "reversed" => :reversed,
    "superseded" => :superseded,
    "pending_reversal" => :pending_reversal,
    "draft" => :draft,
    "posted" => :posted
  }

  @type policy_bundle :: %{
          required(:policy_meta) => map(),
          required(:execution_config) => map(),
          required(:manifest) => map(),
          optional(:execution_result) => term(),
          optional(:approval_required?) => boolean(),
          optional(:tenant) => map(),
          optional(:version_id) => Ecto.UUID.t()
        }

  @doc """
  Plans one version or an independent set of versions against prepared state.

  The fifth argument is reserved for planner options. No option may introduce a
  state loader; callers must pass all dependencies explicitly.
  """
  @spec plan_transition(
          map() | [map()],
          policy_bundle() | [policy_bundle()] | map(),
          [map()],
          [map()],
          keyword()
        ) :: {:ok, Plan.t()} | {:error, term()}
  def plan_transition(hypothetical_versions, policy_bundles, current_runs, current_entries, opts)
      when is_list(opts) do
    versions = hypothetical_versions |> List.wrap() |> Enum.sort_by(&version_sort_key/1)

    with :ok <- validate_versions(versions),
         {:ok, bundles_by_version} <- bundle_index(versions, policy_bundles),
         {:ok, context} <- normalize_context(current_runs, current_entries) do
      build_plan(context, versions, bundles_by_version, opts)
    end
  end

  defp build_plan(context, versions, bundles_by_version, opts) do
    bundles = flatten_bundles(versions, bundles_by_version)

    case escalation_reasons(versions, bundles_by_version) do
      [] ->
        plan_versions(context, versions, bundles_by_version, bundles, opts)

      reasons ->
        finalize(
          context,
          versions,
          bundles,
          :requires_expanded_review,
          reasons,
          opts
        )
    end
  end

  defp plan_versions(context, versions, bundles_by_version, bundles, opts) do
    versions
    |> Enum.reduce_while({:ok, context}, fn version, {:ok, current} ->
      bundles =
        bundles_by_version
        |> Map.fetch!(get(version, :id))
        |> Enum.sort_by(&bundle_sort_key/1)

      case plan_policy_bundles(current, version, bundles) do
        {:ok, planned} -> {:cont, {:ok, planned}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> finish_planned_versions(versions, bundles, opts)
  end

  defp plan_policy_bundles(context, version, bundles) do
    Enum.reduce_while(bundles, {:ok, context}, fn bundle, {:ok, current} ->
      case plan_version(current, version, bundle) do
        {:ok, planned} -> {:cont, {:ok, planned}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp bundle_sort_key(bundle) do
    policy = get(bundle, :policy_meta) || %{}
    {get(policy, :priority) || 100, get(policy, :id) || ""}
  end

  defp finish_planned_versions({:ok, planned}, versions, bundles, opts) do
    finalize(planned, versions, bundles, :planned, [], opts)
  end

  defp finish_planned_versions({:error, reason}, _versions, _bundles, _opts),
    do: {:error, reason}

  @doc false
  def get(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  def get(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> get_existing_atom_key(map, key)
    end
  end

  def get(_value, _key), do: nil

  defp get_existing_atom_key(map, key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end

  defp validate_versions([]), do: {:error, :no_hypothetical_versions}

  defp validate_versions(versions) do
    case Enum.find(versions, &(is_nil(get(&1, :id)) or is_nil(get(&1, :document_id)))) do
      nil -> :ok
      invalid -> {:error, {:invalid_hypothetical_version, invalid}}
    end
  end

  defp bundle_index([version], bundle) when is_map(bundle) do
    if get(bundle, :policy_meta) do
      {:ok, %{get(version, :id) => [bundle]}}
    else
      {:ok, %{get(version, :id) => List.wrap(bundle_for_id(bundle, get(version, :id)))}}
    end
  end

  defp bundle_index(versions, bundles) when is_list(bundles) do
    cond do
      length(versions) == 1 ->
        {:ok, %{(versions |> hd() |> get(:id)) => bundles}}

      Enum.all?(bundles, &(not is_nil(bundle_version_id(&1)))) ->
        indexed = Enum.group_by(bundles, &bundle_version_id/1)
        {:ok, Map.new(versions, &{get(&1, :id), Map.get(indexed, get(&1, :id), [])})}

      true ->
        {:error, :multi_version_bundles_require_version_id}
    end
  end

  defp bundle_index(versions, bundles) when is_map(bundles) do
    {:ok,
     Map.new(versions, fn version ->
       version_id = get(version, :id)
       {version_id, List.wrap(bundle_for_id(bundles, version_id))}
     end)}
  end

  defp bundle_index(_versions, _bundles), do: {:error, :invalid_policy_bundles}

  defp bundle_for_id(bundles, version_id) do
    Map.get(bundles, version_id) || Map.get(bundles, to_string(version_id))
  end

  defp bundle_version_id(bundle) do
    get(bundle, :version_id) || get(bundle, :canonical_document_version_id)
  end

  defp flatten_bundles(versions, bundles_by_version) do
    Enum.flat_map(versions, &Map.fetch!(bundles_by_version, get(&1, :id)))
  end

  defp escalation_reasons(versions, bundles_by_version) do
    version_reasons =
      versions
      |> Enum.flat_map(fn version ->
        cond do
          tombstone?(version) -> [escalation(:tombstone_lifecycle, version)]
          payment_or_cross_document?(version) -> [escalation(:cross_document_dependency, version)]
          true -> []
        end
      end)

    dependent_chain_reasons =
      versions
      |> Enum.group_by(&get(&1, :document_id))
      |> Enum.flat_map(fn {_document_id, document_versions} ->
        if length(document_versions) > 1 do
          [escalation(:dependent_version_chain, hd(document_versions))]
        else
          []
        end
      end)

    bundle_reasons =
      Enum.flat_map(versions, fn version ->
        case Map.fetch!(bundles_by_version, get(version, :id)) do
          [] -> [escalation(:missing_policy_bundle, version)]
          _bundles -> []
        end
      end)

    (version_reasons ++ dependent_chain_reasons ++ bundle_reasons)
    |> Enum.uniq()
    |> Enum.sort_by(&CanonicalJSON.encode!/1)
  end

  defp escalation(code, version) do
    %{
      code: code,
      document_id: get(version, :document_id),
      version_id: get(version, :id),
      document_type: get(version, :document_type)
    }
  end

  defp payment_or_cross_document?(version) do
    document_type = get(version, :document_type)
    payload = get(version, :payload) || %{}

    document_type in @payment_document_types or
      Enum.any?(@cross_document_keys, fn key ->
        case get(payload, key) do
          nil -> false
          [] -> false
          value when is_map(value) -> map_size(value) > 0
          _value -> true
        end
      end)
  end

  defp tombstone?(version), do: get(version, :version_type) in [:tombstone, "tombstone"]

  defp normalize_context(current_runs, current_entries) do
    runs = current_runs |> Enum.map(&normalize_run/1) |> Enum.sort_by(&run_sort_key/1)
    runs_by_id = Map.new(runs, &{&1.id, &1})

    with {:ok, entries} <- normalize_entries(current_entries, runs_by_id) do
      {:ok,
       %{
         runs: runs,
         entries: entries,
         entries_created: [],
         entries_reversed: [],
         entries_superseded: [],
         policy_outcomes: [],
         approval_outcomes: [],
         quarantine_outcomes: [],
         run_transitions: []
       }}
    end
  end

  defp normalize_run(run) do
    id = get(run, :id)

    %{
      id: id,
      ref: existing_run_ref(id),
      policy_id: get(run, :policy_id),
      canonical_document_id: get(run, :canonical_document_id),
      canonical_document_version_id: get(run, :canonical_document_version_id),
      canonical_document_version_hash:
        get(run, :canonical_document_version_hash) || get(run, :payload_hash),
      status: normalize_status(get(run, :status)),
      journal_entry_id: get(run, :journal_entry_id),
      reversal_entry_id: get(run, :reversal_entry_id),
      journal_entry_ref: nil,
      reversal_entry_ref: nil,
      posting_mode: normalize_posting_mode(get(run, :posting_mode)),
      manifest_hash: get(run, :manifest_hash)
    }
  end

  defp normalize_entries(entries, runs_by_id) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, normalized} ->
      case normalize_current_entry(entry, runs_by_id) do
        {:ok, value} -> {:cont, {:ok, [value | normalized]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> add_reversal_lineage(Enum.reverse(normalized))
      error -> error
    end
  end

  defp normalize_current_entry(entry, runs_by_id) do
    run_id = get(entry, :policy_id) || get(entry, :policy_run_id)

    case Map.get(runs_by_id, run_id) do
      nil -> {:error, {:missing_policy_run_for_entry, get(entry, :id)}}
      run -> normalize_entry(entry, run)
    end
  end

  defp normalize_entry(entry, run) do
    lines = get(entry, :lines)

    if is_list(lines) do
      entry_id = get(entry, :id)
      effective_date = get(entry, :effective_date) || get(entry, :entry_date)

      {:ok,
       %{
         id: entry_id,
         ref: existing_entry_ref(entry_id),
         origin: :existing,
         role: :primary,
         status: normalize_status(get(entry, :status)),
         run_ref: run.ref,
         lineage: lineage(run),
         effective_date: effective_date,
         entry_date: get(entry, :entry_date) || effective_date,
         accounting_dates: accounting_dates(entry, effective_date),
         posting_period: get(entry, :posting_period) || posting_period(effective_date),
         functional_currency: get(entry, :functional_currency),
         primary_transaction_currency:
           get(entry, :primary_transaction_currency) || get(entry, :currency),
         rate_date: get(entry, :rate_date),
         rate_provenance: get(entry, :rate_provenance) || %{},
         currency_conversion_status: get(entry, :currency_conversion_status),
         dimensions: get(entry, :dimensions) || %{},
         entity_id: get(entry, :entity_id) || get(entry, :subsidiary_id),
         reversal_of: get(entry, :reversal_of),
         reverses_entry_id: get(entry, :reverses_entry_id),
         reverses_ref: nil,
         replaced_by: existing_replacement_lineage(entry, run),
         approval_group_ref: get(entry, :approval_set_id),
         lines: Enum.map(lines, &normalize_line/1)
       }}
    else
      {:error, {:journal_entry_lines_not_loaded, get(entry, :id)}}
    end
  end

  defp add_reversal_lineage(entries) do
    by_id = Map.new(entries, &{&1.id, &1})

    {:ok,
     Enum.map(entries, fn entry ->
       case {entry.reverses_entry_id, entry.reversal_of} do
         {nil, _lineage} ->
           entry

         {_id, lineage} when not is_nil(lineage) ->
           entry

         {original_id, nil} ->
           case Map.get(by_id, original_id) do
             nil -> entry
             original -> %{entry | reversal_of: original.lineage, reverses_ref: original.ref}
           end
       end
     end)}
  end

  defp existing_replacement_lineage(entry, run) do
    case get(entry, :superseded_by_version_id) do
      nil -> nil
      version_id -> Map.put(lineage(run), :document_version_id, version_id)
    end
  end

  defp normalize_line(line) do
    Map.new(
      [
        :account_id,
        :account_code,
        :debit_amount,
        :credit_amount,
        :transaction_currency,
        :transaction_debit_amount,
        :transaction_credit_amount,
        :functional_currency,
        :functional_debit_amount,
        :functional_credit_amount,
        :exchange_rate,
        :exchange_rate_date,
        :exchange_rate_source,
        :exchange_rate_metadata,
        :valuation_basis,
        :source_version_id,
        :source_line_id,
        :class_id,
        :location_id,
        :entity_id,
        :subsidiary_id,
        :dimensions,
        :metadata,
        :memo,
        :line_number
      ],
      &{&1, get(line, &1)}
    )
    |> Map.update!(:dimensions, &(&1 || %{}))
    |> Map.update!(:metadata, &(&1 || %{}))
  end

  defp plan_version(context, version, bundle) do
    policy = get(bundle, :policy_meta) || %{}
    policy_id = get(policy, :id)

    cond do
      is_nil(policy_id) ->
        {:error, {:invalid_policy_bundle, :missing_policy_id}}

      approval_required_but_not_approved?(version, bundle) ->
        {:ok, add_policy_outcome(context, version, policy_id, :skipped_unapproved)}

      true ->
        plan_policy_transition(context, version, bundle, policy_id)
    end
  end

  defp plan_policy_transition(context, version, bundle, policy_id) do
    case exact_version_run(context, version, policy_id) do
      %{status: status} when status in @idempotent_run_statuses ->
        {:ok, add_policy_outcome(context, version, policy_id, :already_processed)}

      %{status: :failed} = failed_run ->
        handle_failed_exact_run(context, failed_run, version, bundle, policy_id)

      nil ->
        prepare_and_execute(context, version, bundle, policy_id)
    end
  end

  defp handle_failed_exact_run(context, failed_run, version, bundle, policy_id) do
    if Enum.any?(context.entries, &(&1.run_ref == failed_run.ref)) do
      quarantine = %{
        code: :failed_policy_run_has_journal_entry,
        policy_id: policy_id,
        document_id: get(version, :document_id),
        version_id: get(version, :id),
        run_ref: failed_run.ref
      }

      {:ok,
       context
       |> add_policy_outcome(version, policy_id, :failed_provenance_conflict)
       |> Map.update!(:quarantine_outcomes, &[quarantine | &1])}
    else
      context = drop_failed_run_for_retry(context, failed_run)
      prepare_and_execute(context, version, bundle, policy_id)
    end
  end

  defp prepare_and_execute(context, version, bundle, policy_id) do
    posting_mode = posting_mode(bundle)
    active_runs = active_document_runs(context, version, policy_id)

    {prepared, approval_group_ref} =
      Enum.reduce_while(active_runs, {context, nil}, fn run, {current, _approval} ->
        case prepare_existing_run(current, run, version, bundle, posting_mode) do
          {:continue, updated} -> {:cont, {updated, nil}}
          {:approval, updated, approval_ref} -> {:halt, {updated, approval_ref}}
        end
      end)

    # An outstanding reversal and its replacement still require joint approval
    # if the company has since switched to auto-posting.
    mode = if approval_group_ref, do: :require_approval, else: posting_mode
    execute_replacement(prepared, version, bundle, policy_id, mode, approval_group_ref)
  end

  defp exact_version_run(context, version, policy_id) do
    Enum.find(context.runs, fn run ->
      run.policy_id == policy_id and
        run.canonical_document_version_id == get(version, :id)
    end)
  end

  defp active_document_runs(context, version, policy_id) do
    context.runs
    |> Enum.filter(fn run ->
      run.policy_id == policy_id and
        run.canonical_document_id == get(version, :document_id) and
        run.status in @active_run_statuses
    end)
    |> Enum.sort_by(&Execution.active_run_sort_key/1)
  end

  defp prepare_existing_run(context, run, version, bundle, posting_mode) do
    case run.status do
      status when status in [:pending, :running] ->
        {:continue, transition_run(context, run, :superseded)}

      status when status in [:completed, :pending_reversal] ->
        prepare_completed_run(context, run, version, bundle, posting_mode)
    end
  end

  defp prepare_completed_run(context, run, version, bundle, posting_mode) do
    case entry_for_run(context, run) do
      nil ->
        {:continue, transition_run(context, run, :superseded)}

      %{status: :draft} = entry ->
        replacement_lineage = hypothetical_lineage(version, run.policy_id)

        context =
          context
          |> supersede_entry(entry, replacement_lineage)
          |> transition_run(run, :superseded)

        {:continue, context}

      %{status: :posted} = entry ->
        prepare_posted_entry(context, entry, run, version, bundle, posting_mode)

      %{status: :pending_reversal} = entry ->
        carry_pending_reversal(context, entry, run, version, bundle)

      %{status: status} when status in [:reversed, :superseded] ->
        {:continue, transition_run(context, run, :superseded)}

      _entry ->
        {:continue, context}
    end
  end

  defp prepare_posted_entry(context, entry, run, version, bundle, :auto_post) do
    reversal = build_reversal(entry, version, bundle, :posted, nil)

    context =
      context
      |> add_created_entry(reversal)
      |> update_entry(entry.ref, %{status: :reversed})
      |> Map.update!(:entries_reversed, &[entry.ref | &1])
      |> transition_run(run, :reversed, %{reversal_entry_ref: reversal.ref})

    {:continue, context}
  end

  defp prepare_posted_entry(context, entry, run, version, bundle, :require_approval) do
    approval_ref = approval_group_ref(version, run.policy_id)
    reversal = build_reversal(entry, version, bundle, :draft, approval_ref)

    context =
      context
      |> add_created_entry(reversal)
      |> update_entry(entry.ref, %{status: :pending_reversal, approval_group_ref: approval_ref})
      |> transition_run(run, :pending_reversal)
      |> add_approval_outcome(
        version,
        run.policy_id,
        :replacement_requires_approval,
        approval_ref
      )

    {:approval, context, approval_ref}
  end

  defp carry_pending_reversal(context, entry, run, version, bundle) do
    approval_ref = approval_group_ref(version, run.policy_id)

    context = supersede_approval_drafts(context, entry.approval_group_ref)
    original = original_entry(context, entry) || entry
    reversal = build_reversal(original, version, bundle, :draft, approval_ref)

    context =
      context
      |> add_created_entry(reversal)
      |> update_entry(original.ref, %{
        status: :pending_reversal,
        approval_group_ref: approval_ref
      })
      |> add_approval_outcome(
        version,
        run.policy_id,
        :pending_reversal_carried_forward,
        approval_ref
      )

    {:approval, context, approval_ref}
  end

  defp supersede_approval_drafts(context, nil), do: context

  defp supersede_approval_drafts(context, approval_group_ref) do
    drafts =
      Enum.filter(context.entries, fn entry ->
        entry.status == :draft and entry.approval_group_ref == approval_group_ref
      end)

    Enum.reduce(drafts, context, fn entry, current ->
      current = supersede_entry(current, entry, nil)

      case Enum.find(current.runs, fn run ->
             run.ref == entry.run_ref and run.journal_entry_id == entry.id
           end) do
        nil -> current
        run -> transition_run(current, run, :superseded)
      end
    end)
  end

  defp original_entry(_context, %{reverses_ref: nil}), do: nil
  defp original_entry(context, entry), do: entry_by_ref(context, entry.reverses_ref)

  defp execute_replacement(context, version, bundle, policy_id, posting_mode, approval_ref) do
    run = planned_run(version, bundle, policy_id, posting_mode)

    case execute_bundle(version, bundle) do
      {:ok, %{entry: entry_attrs, lines: lines}} when is_list(lines) ->
        entry =
          build_replacement(
            version,
            bundle,
            policy_id,
            run.ref,
            entry_attrs,
            lines,
            posting_mode,
            approval_ref
          )

        deferred = defer_unchanged(context, version, entry, bundle)

        case is_nil(deferred) && closed_period_reason(version, bundle) do
          reason when reason in [nil, false] ->
            entry = deferred || entry

            completed_run = %{run | status: :completed, journal_entry_ref: entry.ref}

            {:ok,
             context
             |> add_run(completed_run)
             |> add_created_entry(entry)
             |> add_policy_outcome(version, policy_id, :completed, %{entry_ref: entry.ref})}

          reason ->
            {:ok, record_failed_execution(context, run, version, policy_id, reason)}
        end

      {:ok, :no_lines} ->
        {:ok,
         context
         |> add_run(%{run | status: :completed})
         |> add_policy_outcome(version, policy_id, :no_lines)}

      {:error, reason} ->
        {:ok, record_failed_execution(context, run, version, policy_id, reason)}

      other ->
        {:error, {:invalid_policy_execution_result, other}}
    end
  end

  defp accounting_dates(entry, effective_date) do
    dates =
      DeferredPosting.accounting_dates(%{
        lineage_kind: get(entry, :lineage_kind),
        metadata: get(entry, :metadata),
        entry_date: get(entry, :entry_date) || effective_date,
        effective_date: effective_date
      })

    Map.new(dates, fn {field, date} -> {field, cast_date(date)} end)
  end

  # Match the engine: an identical journal follows its reversal out of a closed period.
  # Plans with several versions of a document escalate, so the reversal is this version's.
  defp defer_unchanged(context, version, entry, bundle) do
    reversal =
      Enum.find(context.entries_created, fn created ->
        created.role == :reversal and
          Map.take(created.lineage, [:document_id, :policy_id]) ==
            Map.take(entry.lineage, [:document_id, :policy_id])
      end)

    original = reversal && entry_by_ref(context, reversal.reverses_ref)

    if original && not PaymentLifecycle.payment?(%{document_type: get(version, :document_type)}) &&
         closed?(entry.entry_date, bundle) &&
         original.accounting_dates == entry.accounting_dates &&
         DeferredPosting.same_posting?(original, entry),
       do:
         entry |> Map.merge(entry.accounting_dates) |> DeferredPosting.defer(reversal.entry_date)
  end

  defp closed?(date, bundle), do: reversal_date(date, bundle) != cast_date(date)

  defp execute_bundle(version, bundle) do
    case fetch(bundle, :execution_result) do
      {:ok, result} -> result
      :error -> invoke_policy(version, bundle)
    end
  end

  defp invoke_policy(version, bundle) do
    policy = get(bundle, :policy_meta) || %{}
    module = get(policy, :module)
    config = get(bundle, :execution_config) || %{}

    tenant =
      get(bundle, :tenant) ||
        %{
          id: get(config, :tenant_id) || get(version, :tenant_id),
          functional_currency: get(config, :functional_currency),
          currency_capability: get(config, :currency_capability)
        }

    if is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, :execute, 2) do
      Execution.run(module, version, tenant, posting_mode(bundle), config)
    else
      {:error, %{type: :invalid_policy_module, module: inspect(module)}}
    end
  end

  defp record_failed_execution(context, run, version, policy_id, reason) do
    context
    |> add_run(%{run | status: :failed})
    |> add_policy_outcome(version, policy_id, :failed, %{reason: normalize_reason(reason)})
  end

  defp build_replacement(
         version,
         bundle,
         policy_id,
         run_ref,
         entry_attrs,
         lines,
         posting_mode,
         approval_ref
       ) do
    lineage = hypothetical_lineage(version, policy_id)

    effective_date =
      first_present([
        get(version, :effective_date),
        get(version, :document_date),
        get(entry_attrs, :entry_date)
      ])

    config = get(bundle, :execution_config) || %{}

    %{
      id: nil,
      ref: planned_entry_ref(:replacement, lineage, nil),
      origin: :planned,
      role: :replacement,
      status: if(posting_mode == :auto_post, do: :posted, else: :draft),
      run_ref: run_ref,
      lineage: lineage,
      effective_date: effective_date,
      entry_date: first_present([get(entry_attrs, :entry_date), effective_date]),
      accounting_dates: accounting_dates(entry_attrs, effective_date),
      posting_period:
        first_present([get(entry_attrs, :posting_period), posting_period(effective_date)]),
      functional_currency:
        first_present([get(entry_attrs, :functional_currency), get(config, :functional_currency)]),
      primary_transaction_currency:
        first_present([
          get(entry_attrs, :primary_transaction_currency),
          get(entry_attrs, :currency),
          get(version, :currency),
          get(config, :transaction_currency)
        ]),
      rate_date: get(entry_attrs, :rate_date),
      rate_provenance: first_present([get(entry_attrs, :rate_provenance), %{}]),
      currency_conversion_status: get(entry_attrs, :currency_conversion_status),
      dimensions: first_present([get(entry_attrs, :dimensions), %{}]),
      entity_id: first_present([get(entry_attrs, :entity_id), get(entry_attrs, :subsidiary_id)]),
      reversal_of: nil,
      reverses_entry_id: nil,
      reverses_ref: nil,
      replaced_by: nil,
      approval_group_ref: approval_ref,
      lines: Enum.map(lines, &normalize_line/1)
    }
  end

  defp build_reversal(original, version, bundle, status, approval_ref) do
    entry_date = reversal_date(original.accounting_dates.entry_date, bundle)
    lineage = original.lineage

    %{
      id: nil,
      ref:
        planned_entry_ref(:reversal, lineage, %{
          target: original.ref,
          version_id: get(version, :id),
          approval_group_ref: approval_ref
        }),
      origin: :planned,
      role: :reversal,
      status: status,
      run_ref: original.run_ref,
      lineage: lineage,
      effective_date: entry_date,
      entry_date: entry_date,
      accounting_dates: %{entry_date: entry_date, effective_date: entry_date},
      posting_period: posting_period(entry_date),
      functional_currency: original.functional_currency,
      primary_transaction_currency: original.primary_transaction_currency,
      rate_date: original.rate_date,
      rate_provenance: original.rate_provenance,
      currency_conversion_status: original.currency_conversion_status,
      dimensions: %{},
      entity_id: nil,
      reversal_of: original.lineage,
      reverses_entry_id: original.id,
      reverses_ref: original.ref,
      replaced_by: nil,
      approval_group_ref: approval_ref,
      lines: Enum.map(original.lines, &swap_line(&1, get(version, :id)))
    }
  end

  defp swap_line(line, source_version_id) do
    line
    |> Map.merge(JournalEntryReversal.reversed_amounts(line))
    |> Map.put(:source_version_id, source_version_id)
    |> Map.drop([:class_id, :location_id, :entity_id, :subsidiary_id])
  end

  defp closed_period_reason(version, bundle) do
    closed_through = bundle |> period_lock() |> get(:books_closed_through) |> cast_date()
    entry_date = cast_date(get(version, :effective_date) || get(version, :document_date))

    if match?(%Date{}, entry_date) and match?(%Date{}, closed_through) and
         Date.compare(entry_date, closed_through) != :gt do
      %{
        type: :period_closed,
        entry_date: entry_date,
        closed_through: closed_through,
        reason:
          "The accounting period for #{Date.to_iso8601(entry_date)} is closed through #{Date.to_iso8601(closed_through)}."
      }
    end
  end

  defp reversal_date(date, bundle) do
    closed_through =
      bundle
      |> period_lock()
      |> get(:books_closed_through)
      |> cast_date()

    case {cast_date(date), closed_through} do
      {%Date{} = requested, %Date{} = closed} -> max_date(requested, Date.add(closed, 1))
      {%Date{} = requested, nil} -> requested
      {requested, _closed} -> requested
    end
  end

  defp period_lock(bundle) do
    config = get(bundle, :execution_config) || %{}
    manifest = get(bundle, :manifest) || %{}
    component = get(manifest, :config_component) || %{}
    get(config, :period_lock) || get(component, :period_lock) || %{}
  end

  defp max_date(left, right) do
    if Date.compare(left, right) == :lt, do: right, else: left
  end

  defp planned_run(version, bundle, policy_id, posting_mode) do
    ref = planned_run_ref(version, policy_id)
    manifest = get(bundle, :manifest) || %{}

    %{
      id: nil,
      ref: ref,
      policy_id: policy_id,
      canonical_document_id: get(version, :document_id),
      canonical_document_version_id: get(version, :id),
      canonical_document_version_hash: get(version, :payload_hash),
      status: :pending,
      journal_entry_id: nil,
      journal_entry_ref: nil,
      reversal_entry_ref: nil,
      posting_mode: posting_mode,
      manifest_hash: get(manifest, :composite_hash)
    }
  end

  defp add_run(context, run), do: Map.update!(context, :runs, &[run | &1])

  defp drop_failed_run_for_retry(context, run) do
    context
    |> Map.update!(:runs, &Enum.reject(&1, fn current -> current.ref == run.ref end))
    |> Map.update!(
      :run_transitions,
      &[
        %{run_ref: run.ref, from: :failed, to: :destroyed_for_retry} | &1
      ]
    )
  end

  defp transition_run(context, run, status, attrs \\ %{}) do
    current_run = Enum.find(context.runs, &(&1.ref == run.ref)) || run

    if current_run.status == status do
      context
    else
      updated = current_run |> Map.put(:status, status) |> Map.merge(attrs)

      context
      |> Map.update!(:runs, fn runs ->
        Enum.map(runs, &replace_run(&1, run.ref, updated))
      end)
      |> Map.update!(
        :run_transitions,
        &[
          %{run_ref: run.ref, from: current_run.status, to: status} | &1
        ]
      )
    end
  end

  defp add_created_entry(context, entry) do
    context
    |> Map.update!(:entries, &[entry | &1])
    |> Map.update!(:entries_created, &[entry | &1])
  end

  defp supersede_entry(context, entry, replaced_by) do
    context
    |> update_entry(entry.ref, %{status: :superseded, replaced_by: replaced_by})
    |> Map.update!(:entries_superseded, &[entry.ref | &1])
  end

  defp update_entry(context, ref, attrs) do
    Map.update!(context, :entries, fn entries ->
      Enum.map(entries, &merge_entry(&1, ref, attrs))
    end)
  end

  defp replace_run(candidate, ref, updated) do
    if candidate.ref == ref, do: updated, else: candidate
  end

  defp merge_entry(entry, ref, attrs) do
    if entry.ref == ref, do: Map.merge(entry, attrs), else: entry
  end

  defp entry_for_run(context, run) do
    Enum.find(context.entries, &(&1.id == run.journal_entry_id)) ||
      Enum.find(context.entries, &(&1.ref == run.journal_entry_ref))
  end

  defp entry_by_ref(context, ref), do: Enum.find(context.entries, &(&1.ref == ref))

  defp add_policy_outcome(context, version, policy_id, outcome, extra \\ %{}) do
    outcome =
      Map.merge(
        %{
          policy_id: policy_id,
          document_id: get(version, :document_id),
          document_version_id: get(version, :id),
          outcome: outcome
        },
        extra
      )

    Map.update!(context, :policy_outcomes, &[outcome | &1])
  end

  defp add_approval_outcome(context, version, policy_id, outcome, approval_ref) do
    outcome = %{
      policy_id: policy_id,
      document_id: get(version, :document_id),
      document_version_id: get(version, :id),
      outcome: outcome,
      approval_group_ref: approval_ref
    }

    Map.update!(context, :approval_outcomes, &[outcome | &1])
  end

  defp approval_required_but_not_approved?(version, bundle) do
    approval_required? =
      case fetch(bundle, :approval_required?) do
        {:ok, value} -> value
        :error -> posting_mode(bundle) == :require_approval
      end

    ApprovalSettings.unapproved_document?(
      get(version, :document_type),
      get(version, :payload),
      approval_required?
    )
  end

  defp posting_mode(bundle) do
    policy = get(bundle, :policy_meta) || %{}
    policy_config = get(policy, :policy_config) || %{}
    config = get(bundle, :execution_config) || %{}
    manifest = get(bundle, :manifest) || %{}
    component = get(manifest, :config_component) || %{}
    manifest_policy = get(component, :policy) || %{}

    posting_mode =
      first_present([
        get(bundle, :posting_mode),
        get(config, :posting_mode),
        get(policy_config, :posting_mode),
        get(manifest_policy, :posting_mode)
      ])

    normalize_posting_mode(posting_mode)
  end

  defp normalize_posting_mode(value) when value in [:require_approval, "require_approval"],
    do: :require_approval

  defp normalize_posting_mode(_value), do: :auto_post

  defp normalize_status(value) when is_atom(value), do: value

  defp normalize_status(value) when is_binary(value),
    do: Map.get(@statuses_by_string, value, value)

  defp normalize_status(value), do: value

  defp normalize_reason(reason) when is_binary(reason) or is_atom(reason), do: reason
  defp normalize_reason(reason) when is_map(reason), do: json_safe(reason)
  defp normalize_reason(reason), do: inspect(reason)

  defp json_safe(value) when is_map(value) and not is_struct(value) do
    Map.new(value, fn {key, item} -> {to_string(key), json_safe(item)} end)
  end

  defp json_safe(%Date{} = value), do: Date.to_iso8601(value)
  defp json_safe(%_{} = value), do: inspect(value)
  defp json_safe(value) when is_list(value), do: Enum.map(value, &json_safe/1)
  defp json_safe(value) when is_atom(value), do: to_string(value)
  defp json_safe(value), do: value

  defp finalize(context, versions, bundles, status, escalations, opts) do
    entries = stable_sort(context.entries)
    active_entries = entries |> Enum.reject(&(&1.status == :superseded)) |> stable_sort()
    semantic_state = active_entries |> Enum.map(&semantic_entry/1) |> SemanticHash.canonicalize()
    semantic_hash = SemanticHash.hash(active_entries)
    read_set = ReadSet.build(versions, bundles, context.runs, active_entries)

    plan =
      %Plan{
        status: status,
        entries_created: stable_sort(context.entries_created),
        entries_reversed: stable_sort(context.entries_reversed),
        entries_superseded: stable_sort(context.entries_superseded),
        policy_outcomes: stable_sort(context.policy_outcomes),
        approval_outcomes: stable_sort(context.approval_outcomes),
        quarantine_outcomes: stable_sort(context.quarantine_outcomes),
        run_transitions: stable_sort(context.run_transitions),
        resulting_runs: stable_sort(context.runs),
        resulting_entries: entries,
        resulting_active_ledger_state: active_entries,
        semantic_state: semantic_state,
        semantic_hash: semantic_hash,
        semantic_read_set: read_set,
        read_set_fingerprint: ReadSet.fingerprint(read_set),
        escalations: stable_sort(escalations)
      }

    invariant_context = Keyword.get(opts, :invariant_context, %{})

    {:ok,
     %{
       plan
       | invariant_results: InvariantAdapter.evaluate(plan, versions, bundles, invariant_context)
     }}
  rescue
    error in [ArgumentError] -> {:error, {:invalid_semantic_state, Exception.message(error)}}
  end

  defp semantic_entry(entry) do
    Map.take(entry, [
      :lineage,
      :effective_date,
      :posting_period,
      :functional_currency,
      :primary_transaction_currency,
      :rate_date,
      :rate_provenance,
      :currency_conversion_status,
      :dimensions,
      :entity_id,
      :reversal_of,
      :replaced_by,
      :lines
    ])
  end

  defp stable_sort(values), do: Enum.sort_by(values, &CanonicalJSON.encode!/1)

  defp lineage(run) do
    %{
      document_id: run.canonical_document_id,
      document_version_id: run.canonical_document_version_id,
      policy_id: run.policy_id
    }
  end

  defp hypothetical_lineage(version, policy_id) do
    %{
      document_id: get(version, :document_id),
      document_version_id: get(version, :id),
      policy_id: policy_id
    }
  end

  defp existing_entry_ref(id), do: %{"kind" => "existing_entry", "id" => id}
  defp existing_run_ref(id), do: %{"kind" => "existing_run", "id" => id}

  defp planned_entry_ref(role, lineage, discriminator) do
    %{
      "kind" => "planned_entry",
      "role" => to_string(role),
      "key" =>
        CanonicalJSON.sha256(%{
          "lineage" => lineage,
          "role" => role,
          "discriminator" => discriminator
        })
    }
  end

  defp planned_run_ref(version, policy_id) do
    %{
      "kind" => "planned_run",
      "key" =>
        CanonicalJSON.sha256(%{
          "document_id" => get(version, :document_id),
          "version_id" => get(version, :id),
          "policy_id" => policy_id
        })
    }
  end

  defp approval_group_ref(version, policy_id) do
    "approval:" <>
      CanonicalJSON.sha256(%{
        "document_id" => get(version, :document_id),
        "version_id" => get(version, :id),
        "policy_id" => policy_id
      })
  end

  defp version_sort_key(version), do: {get(version, :document_id) || "", get(version, :id) || ""}

  defp run_sort_key(run) do
    {run.canonical_document_id || "", run.policy_id || "",
     run.canonical_document_version_id || "", run.id || ""}
  end

  defp posting_period(%Date{} = date), do: PostingPeriod.for_date(date)
  defp posting_period(value) when is_binary(value), do: String.slice(value, 0, 7)
  defp posting_period(_value), do: nil

  defp cast_date(%Date{} = date), do: date

  defp cast_date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      {:error, _reason} -> nil
    end
  end

  defp cast_date(_value), do: nil

  defp first_present(values), do: Enum.find(values, &(not is_nil(&1)))

  defp fetch(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(map, Atom.to_string(key))
    end
  end
end

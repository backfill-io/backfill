# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Workers.FxRevaluationReversalWorker do
  @moduledoc """
  Causally reverses one authenticated FX occurrence on its exact scheduled date.

  Job arguments bind the operator request, exposure occurrence, original journal,
  and evidence digests. The worker never infers causation from chronology.
  """

  use Oban.Worker, queue: :policy_dispatch, tags: ["fx_revaluation"], unique: [fields: [:args]]

  import Ecto.Query

  alias Backfill.Domains.Ledger
  alias Backfill.Finance.FxRevaluationTransaction
  alias Backfill.Ledger.{JournalEntryReversal, PeriodLock}
  alias Backfill.LedgerCI.CanonicalJSON
  alias Backfill.Provenance.{Digest, FxRevaluationOccurrence}
  alias Backfill.Repo

  alias Backfill.Resources.Finance.{
    FxRevaluationRequest,
    FxRevaluationRun,
    JournalEntry,
    JournalEntryLine
  }

  alias Backfill.Resources.Tenant

  @spec enqueue(map(), map(), map(), map(), keyword()) ::
          {:ok, Oban.Job.t() | map()} | {:error, term()}
  def enqueue(request, run, entry, reversal_evidence, opts \\ []) do
    reversal_date = request.reversal_date
    scheduled_at = DateTime.new!(reversal_date, ~T[00:05:00], "Etc/UTC")

    args = %{
      "tenant_id" => request.tenant_id,
      "request_id" => request.id,
      "request_authority_digest" => request.authority_digest,
      "run_id" => run.id,
      "occurrence_key" => run.occurrence_key,
      "run_authority_digest" => run.authority_digest,
      "journal_entry_id" => entry.id,
      "generated_entry_digest" => run.generated_entry_digest,
      "reversal_date" => Date.to_iso8601(reversal_date),
      "reversal_evidence_digest" => reversal_evidence["digest"]
    }

    case Keyword.get(opts, :reversal_enqueue_fun) do
      fun when is_function(fun, 2) ->
        fun.(args, scheduled_at)

      _fun ->
        args
        |> new(scheduled_at: scheduled_at, meta: %{tenant_id: request.tenant_id})
        |> Oban.insert()
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{
          "tenant_id" => tenant_id,
          "request_id" => request_id,
          "request_authority_digest" => request_authority_digest,
          "run_id" => run_id,
          "occurrence_key" => occurrence_key,
          "run_authority_digest" => run_authority_digest,
          "journal_entry_id" => journal_entry_id,
          "generated_entry_digest" => generated_entry_digest,
          "reversal_date" => reversal_date,
          "reversal_evidence_digest" => reversal_evidence_digest
        }
      }) do
    Backfill.TenantContext.with(tenant_id, fn ->
      with {:ok, date} <- Date.from_iso8601(reversal_date) do
        run_reversal(%{
          tenant_id: tenant_id,
          request_id: request_id,
          run_id: run_id,
          journal_entry_id: journal_entry_id,
          date: date,
          supplied: %{
            request_authority_digest: request_authority_digest,
            occurrence_key: occurrence_key,
            run_authority_digest: run_authority_digest,
            generated_entry_digest: generated_entry_digest,
            reversal_evidence_digest: reversal_evidence_digest
          }
        })
      end
    end)
  rescue
    error in [Ecto.ConstraintError, Postgrex.Error] ->
      {:error, %{type: :fx_revaluation_reversal_failed, reason: Exception.message(error)}}
  end

  defp run_reversal(context) do
    FxRevaluationTransaction.run(fn -> perform_locked_reversal(context) end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, normalize_error(reason)}
    end
  end

  defp perform_locked_reversal(context) do
    Repo.put_tenant(context.tenant_id)

    with {:ok, tenant} <- lock_tenant(context.tenant_id),
         :ok <- ensure_period_open(tenant, context.date),
         {:ok, request} <- lock_request(context.request_id, context.tenant_id),
         {:ok, run} <- lock_run(context.run_id, context.tenant_id),
         {:ok, entry} <- lock_entry(context.journal_entry_id, context.tenant_id),
         :ok <- lock_lines(entry.id),
         {:ok, entry} <- read_entry_with_lines(entry.id, context.tenant_id),
         entry_state <-
           FxRevaluationOccurrence.generated_entry_state(
             evidence_entry(entry, run),
             entry.lines,
             run.canonical_document_version_id
           ),
         expected_reversal <-
           FxRevaluationOccurrence.reversal_evidence(
             request,
             run,
             entry_state,
             context.date
           ),
         :ok <- validate_causation(request, run, entry, expected_reversal, context.supplied),
         :ok <- reverse_or_replay(request, run, entry, expected_reversal, context.date) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp read_entry_with_lines(entry_id, tenant_id) do
    Ledger.read_one_journal_entry(entry_id,
      authorize?: false,
      tenant: tenant_id,
      load: [:lines]
    )
  end

  defp reverse_or_replay(request, %{status: :reversed} = run, entry, evidence, _date) do
    with true <- run.reversal_evidence_digest == evidence["digest"],
         true <- is_binary(run.reversal_journal_entry_id),
         true <- is_binary(run.reversal_result_digest),
         {:ok, reversal} <- lock_entry(run.reversal_journal_entry_id, request.tenant_id),
         :ok <- lock_lines(reversal.id),
         {:ok, reversal} <-
           Ledger.read_one_journal_entry(reversal.id,
             authorize?: false,
             tenant: request.tenant_id,
             load: [:lines]
           ),
         true <- reversal.reverses_entry_id == entry.id,
         true <- reversal_causation_matches?(reversal, request, run, evidence),
         reversal_result <- reversal_result(request, run, entry, reversal, evidence),
         true <-
           Digest.component("fx-revaluation-reversal-result", reversal_result) ==
             run.reversal_result_digest do
      :ok
    else
      false -> {:error, %{type: :fx_revaluation_reversal_state_mismatch}}
    end
  end

  defp reverse_or_replay(request, %{status: :posted} = run, entry, evidence, date) do
    with {:ok, reversal} <- find_or_create_reversal(request, run, entry, evidence, date),
         :ok <- lock_lines(reversal.id),
         {:ok, reversal} <-
           Ledger.read_one_journal_entry(reversal.id,
             authorize?: false,
             tenant: request.tenant_id,
             load: [:lines]
           ),
         reversal_result <- reversal_result(request, run, entry, reversal, evidence),
         reversal_result_digest <-
           Digest.component("fx-revaluation-reversal-result", reversal_result),
         {:ok, _entry} <-
           Ledger.mark_reversed_journal_entry(entry,
             authorize?: false,
             tenant: request.tenant_id
           ),
         {:ok, _run} <-
           Ledger.mark_fx_revaluation_reversed(
             run,
             %{
               reversal_journal_entry_id: reversal.id,
               reversal_result_digest: reversal_result_digest
             },
             authorize?: false,
             tenant: request.tenant_id
           ) do
      :ok
    end
  end

  defp reverse_or_replay(_request, run, _entry, _evidence, _date) do
    {:error, %{type: :fx_revaluation_not_posted, run_id: run.id, status: run.status}}
  end

  defp find_or_create_reversal(request, run, entry, evidence, date) do
    reversals =
      JournalEntry
      |> where(
        [reversal],
        reversal.tenant_id == ^request.tenant_id and reversal.reverses_entry_id == ^entry.id
      )
      |> order_by([reversal], asc: reversal.id)
      |> lock("FOR UPDATE")
      |> Repo.all()

    case reversals do
      [] ->
        attrs =
          entry
          |> JournalEntryReversal.build_reversal_attrs(request.tenant_id,
            entry_date: date,
            status: :posted,
            steer_to_open_period?: false
          )
          |> Map.merge(%{
            source_system: "fx_revaluation",
            source_id: "fx-revaluation-reversal:#{run.id}",
            lineage_kind: :system_adjustment,
            lineage_key: "fx-revaluation:#{request.id}:#{run.id}:reversal",
            metadata: %{
              "fx_revaluation_request_id" => request.id,
              "fx_revaluation_run_id" => run.id,
              "fx_revaluation_reversal_evidence_digest" => evidence["digest"]
            }
          })

        Ledger.create_journal_entry(attrs, authorize?: false, tenant: request.tenant_id)

      [reversal] ->
        metadata = reversal.metadata || %{}

        if metadata["fx_revaluation_request_id"] == request.id and
             metadata["fx_revaluation_run_id"] == run.id and
             metadata["fx_revaluation_reversal_evidence_digest"] == evidence["digest"] do
          {:ok, reversal}
        else
          {:error, %{type: :fx_revaluation_reversal_causation_mismatch}}
        end

      _multiple ->
        {:error, %{type: :fx_revaluation_duplicate_reversal}}
    end
  end

  defp validate_causation(request, run, entry, evidence, supplied) do
    with :ok <- validate_request_evidence(request),
         :ok <- validate_run_evidence(request, run),
         :ok <- validate_output_link(request, run) do
      validate_causal_fields(request, run, entry, evidence, supplied)
    end
  end

  defp validate_causal_fields(request, run, entry, evidence, supplied) do
    expected = %{
      entry_id: run.journal_entry_id,
      entry_status: expected_entry_status(run.status),
      generated_entry_digest: run.generated_entry_digest,
      occurrence_key: run.occurrence_key,
      request_authority_digest: request.authority_digest,
      request_id: request.id,
      request_status: :completed,
      reversal_date: request.reversal_date,
      reversal_evidence_digest: run.reversal_evidence_digest,
      run_authority_digest: run.authority_digest,
      tenant_id: request.tenant_id
    }

    actual = %{
      entry_id: entry.id,
      entry_status: entry.status,
      generated_entry_digest: supplied.generated_entry_digest,
      occurrence_key: supplied.occurrence_key,
      request_authority_digest: supplied.request_authority_digest,
      request_id: run.request_id,
      request_status: request.status,
      reversal_date: Date.from_iso8601!(evidence["reversal_date"]),
      reversal_evidence_digest: supplied.reversal_evidence_digest,
      run_authority_digest: supplied.run_authority_digest,
      tenant_id: run.tenant_id
    }

    if actual == expected and evidence["digest"] == run.reversal_evidence_digest,
      do: :ok,
      else: {:error, %{type: :fx_revaluation_reversal_causation_mismatch}}
  end

  defp expected_entry_status(:posted), do: :posted
  defp expected_entry_status(:reversed), do: :reversed
  defp expected_entry_status(_status), do: :invalid

  defp validate_request_evidence(request) do
    source = request.source_evidence || %{}

    expected = %{
      authority_digest: request.authority_digest,
      command_digest: request.command_digest,
      config_digest: request.config_digest,
      generated_entries_digest: request.generated_entries_digest,
      output_digest: request.output_digest,
      period_end: Date.to_iso8601(request.period_end),
      release_digest: request.release_digest,
      reversal_schedule_digest: request.reversal_schedule_digest,
      tenant_id: request.tenant_id
    }

    actual = %{
      authority_digest: Digest.component("fx-revaluation-authority", source),
      command_digest: source["command_digest"],
      config_digest: source["config_digest"],
      generated_entries_digest: source["generated_entries_digest"],
      output_digest: Digest.component("fx-revaluation-output", request.output_evidence),
      period_end: source["period_end"],
      release_digest: source["release_digest"],
      reversal_schedule_digest: get_in(source, ["reversal_schedule", "digest"]),
      tenant_id: source["tenant_id"]
    }

    if actual == expected,
      do: :ok,
      else: {:error, %{type: :fx_revaluation_request_evidence_mismatch}}
  end

  defp validate_run_evidence(request, run) do
    exposure = %{
      period_end: run.period_end,
      account_id: run.account_id,
      exposure_reference: run.exposure_reference,
      transaction_currency: run.transaction_currency
    }

    valid? =
      Digest.component("fx-revaluation-exposure-authority", run.source_evidence) ==
        run.authority_digest and
        run.policy_version == 1 and
        FxRevaluationOccurrence.occurrence_key(request.tenant_id, exposure) == run.occurrence_key

    if valid?,
      do: :ok,
      else: {:error, %{type: :fx_revaluation_run_evidence_mismatch}}
  end

  defp validate_output_link(request, run) do
    effects = (request.output_evidence || %{})["effects"] || []

    case Enum.filter(effects, &(&1["run_id"] == run.id)) do
      [effect] ->
        expected = %{
          canonical_document_version_id: run.canonical_document_version_id,
          generated_entry_digest: run.generated_entry_digest,
          journal_entry_id: run.journal_entry_id,
          occurrence_key: run.occurrence_key,
          reversal_evidence_digest: run.reversal_evidence_digest
        }

        actual = %{
          canonical_document_version_id: effect["canonical_document_version_id"],
          generated_entry_digest: effect["generated_entry_digest"],
          journal_entry_id: effect["journal_entry_id"],
          occurrence_key: effect["occurrence_key"],
          reversal_evidence_digest: get_in(effect, ["reversal_evidence", "digest"])
        }

        if actual == expected,
          do: :ok,
          else: {:error, %{type: :fx_revaluation_output_evidence_mismatch}}

      _missing_or_duplicate ->
        {:error, %{type: :fx_revaluation_output_evidence_mismatch}}
    end
  end

  defp evidence_entry(%{status: :reversed} = entry, %{status: :reversed}),
    do: %{entry | status: :posted}

  defp evidence_entry(entry, _run), do: entry

  defp reversal_result(request, run, entry, reversal, evidence) do
    reversal_state =
      FxRevaluationOccurrence.generated_entry_state(
        reversal,
        reversal.lines,
        run.canonical_document_version_id
      )

    json_safe(%{
      request_id: request.id,
      run_id: run.id,
      original_journal_entry_id: entry.id,
      reversal_journal_entry_id: reversal.id,
      reversal_evidence_digest: evidence["digest"],
      reversal_entry: reversal_state
    })
  end

  defp reversal_causation_matches?(reversal, request, run, evidence) do
    metadata = reversal.metadata || %{}

    metadata["fx_revaluation_request_id"] == request.id and
      metadata["fx_revaluation_run_id"] == run.id and
      metadata["fx_revaluation_reversal_evidence_digest"] == evidence["digest"]
  end

  defp lock_tenant(tenant_id) do
    Tenant
    |> where([tenant], tenant.id == ^tenant_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
    |> case do
      %Tenant{} = tenant -> {:ok, tenant}
      nil -> {:error, %{type: :tenant_not_found, tenant_id: tenant_id}}
    end
  end

  defp lock_request(request_id, tenant_id) do
    FxRevaluationRequest
    |> where([request], request.id == ^request_id and request.tenant_id == ^tenant_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
    |> case do
      %FxRevaluationRequest{} = request -> {:ok, request}
      nil -> {:error, %{type: :fx_revaluation_request_missing}}
    end
  end

  defp lock_run(run_id, tenant_id) do
    FxRevaluationRun
    |> where([run], run.id == ^run_id and run.tenant_id == ^tenant_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
    |> case do
      %FxRevaluationRun{} = run -> {:ok, run}
      nil -> {:error, %{type: :fx_revaluation_run_missing}}
    end
  end

  defp lock_entry(entry_id, tenant_id) do
    JournalEntry
    |> where([entry], entry.id == ^entry_id and entry.tenant_id == ^tenant_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
    |> case do
      %JournalEntry{} = entry -> {:ok, entry}
      nil -> {:error, %{type: :fx_revaluation_journal_missing}}
    end
  end

  defp lock_lines(entry_id) do
    JournalEntryLine
    |> where([line], line.journal_entry_id == ^entry_id)
    |> order_by([line], asc: line.id)
    |> lock("FOR UPDATE")
    |> select([line], line.id)
    |> Repo.all()

    :ok
  end

  defp ensure_period_open(tenant, date) do
    case PeriodLock.status(tenant, date) do
      :open ->
        :ok

      {:error, _reason} = error ->
        error

      {:locked, closed_through} ->
        {:error,
         %{type: :period_closed, reversal_date: date, books_closed_through: closed_through}}
    end
  end

  defp normalize_error(%{} = error), do: error

  defp normalize_error(error),
    do: %{type: :fx_revaluation_reversal_failed, reason: inspect(error)}

  defp json_safe(value) do
    value
    |> CanonicalJSON.encode!()
    |> Jason.decode!()
  end
end

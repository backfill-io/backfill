# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Finance.FxRevaluationWriter do
  @moduledoc """
  Atomic writer for authenticated manual FX revaluation occurrences.

  This is deliberately host-specific. It reuses the existing canonical
  version, policy, and journal infrastructure without creating another generic
  mutation writer.
  """

  import Ecto.Query

  alias Backfill.ApiClients.ApiClient
  alias Backfill.Documents.Versioning
  alias Backfill.Domains.{Ledger, Workflow}
  alias Backfill.Finance.{FxRevaluation, FxRevaluationOperator, FxRevaluationTransaction}
  alias Backfill.Ledger.PeriodLock
  alias Backfill.LedgerCI.CanonicalJSON
  alias Backfill.Policies.Engine
  alias Backfill.Provenance.{Digest, FxRevaluationOccurrence}
  alias Backfill.Repo

  alias Backfill.Resources.Finance.{
    Account,
    ExchangeRate,
    FxRevaluationRequest,
    FxRevaluationRun,
    JournalEntry,
    JournalEntryLine
  }

  alias Backfill.Resources.Tenant
  alias Backfill.TenantContext

  @doc "Persists an approved operator request before any canonical or GL mutation."
  @spec approve_request(map(), FxRevaluationOperator.t()) ::
          {:ok, FxRevaluationRequest.t()} | {:error, map()}
  def approve_request(attrs, %FxRevaluationOperator{} = operator) when is_map(attrs) do
    TenantContext.with(operator.tenant_id, fn -> approve_in_tenant(attrs, operator) end)
  rescue
    error in [Ecto.ConstraintError, Postgrex.Error] ->
      {:error, %{type: :fx_revaluation_request_conflict, reason: Exception.message(error)}}
  end

  @doc "Revalidates and atomically writes the complete approved occurrence."
  @spec post(
          FxRevaluationRequest.t(),
          map(),
          FxRevaluationOperator.t(),
          String.t(),
          keyword()
        ) :: {:ok, map()} | {:error, map() | term()}
  def post(request, _plan, %FxRevaluationOperator{} = operator, command_key, opts)
      when is_binary(command_key) and is_list(opts) do
    with :ok <- run_before_persist_hook(request, opts) do
      request
      |> then(
        &FxRevaluationTransaction.run(fn ->
          write_locked_occurrence(&1, operator, command_key, opts)
        end)
      )
      |> normalize_transaction_result()
    end
  rescue
    error in [Ecto.ConstraintError, Postgrex.Error] ->
      {:error, %{type: :fx_revaluation_write_failed, reason: Exception.message(error)}}
  end

  defp approve_in_tenant(attrs, operator) do
    request =
      Repo.with_tenant(operator.tenant_id, fn ->
        Repo.get(FxRevaluationRequest, attrs.id)
      end)

    persist_approved_request(request, attrs, operator)
  end

  defp persist_approved_request(nil, attrs, operator) do
    Ledger.approve_fx_revaluation_request(attrs,
      actor: operator.actor,
      tenant: operator.tenant_id
    )
  end

  defp persist_approved_request(%FxRevaluationRequest{} = request, attrs, _operator) do
    with :ok <- validate_request(request, attrs), do: {:ok, request}
  end

  defp write_locked_occurrence(request, operator, command_key, opts) do
    Repo.put_tenant(request.tenant_id)

    with {:ok, locked_tenant} <- lock_tenant(request.tenant_id),
         {:ok, locked_request} <- lock_request(request.id, request.tenant_id),
         :ok <- lock_operator(operator, locked_request),
         :ok <- lock_authority_rows(locked_request.source_evidence),
         :ok <- ensure_period_open(locked_tenant, locked_request.period_end),
         {:ok, current_preview} <-
           FxRevaluation.preview(locked_request.tenant_id, locked_request.period_end),
         {:ok, current_plan} <-
           current_plan(
             locked_tenant,
             locked_request,
             current_preview,
             operator,
             command_key,
             opts
           ),
         :ok <- validate_request(locked_request, current_plan.request_attrs),
         {:ok, result} <-
           persist_or_replay(locked_request, current_plan, current_preview, operator, opts) do
      {:ok, result}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp current_plan(tenant, request, preview, operator, command_key, opts) do
    FxRevaluationOccurrence.prepare(
      tenant,
      preview,
      operator,
      command_key,
      accepted_at: request.requested_at,
      release_digest:
        Keyword.get(opts, :release_digest, FxRevaluationOccurrence.release_digest()),
      command: request.source_evidence["command"]
    )
  end

  defp normalize_transaction_result({:ok, {:ok, result}}), do: {:ok, result}

  defp normalize_transaction_result({:error, reason}),
    do: {:error, normalize_error(reason)}

  defp persist_or_replay(%{status: :completed} = request, plan, preview, _operator, _opts) do
    runs = runs_for_request(request)

    {:ok,
     preview
     |> Map.merge(%{
       request: request,
       posted: [],
       pending_approval: [],
       failed: [],
       unchanged: runs,
       authority_digest: plan.request_attrs.authority_digest
     })}
  end

  defp persist_or_replay(request, plan, preview, operator, opts) do
    with {:ok, processing_request} <-
           Ledger.mark_fx_revaluation_request_processing(request,
             authorize?: false,
             tenant: request.tenant_id
           ),
         {:ok, effects} <- persist_items(processing_request, plan.items, operator, opts),
         output_evidence <- output_evidence(processing_request, effects),
         output_digest <- Digest.component("fx-revaluation-output", output_evidence),
         {:ok, completed_request} <-
           Ledger.mark_fx_revaluation_request_completed(
             processing_request,
             %{
               completed_at: DateTime.utc_now(),
               output_digest: output_digest,
               output_evidence: output_evidence
             },
             authorize?: false,
             tenant: request.tenant_id
           ) do
      posted = effects |> Enum.filter(&(&1.run.status == :posted)) |> Enum.map(& &1.run)

      pending =
        effects
        |> Enum.filter(&(&1.run.status == :pending_approval))
        |> Enum.map(& &1.run)

      {:ok,
       preview
       |> Map.merge(%{
         request: completed_request,
         posted: posted,
         pending_approval: pending,
         failed: [],
         unchanged: [],
         authority_digest: request.authority_digest
       })}
    end
  end

  defp persist_items(request, items, operator, opts) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, effects} ->
      case persist_item(request, item, operator, opts) do
        {:ok, effect} -> {:cont, {:ok, [effect | effects]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, effects} -> {:ok, Enum.reverse(effects)}
      {:error, _reason} = error -> error
    end
  end

  defp persist_item(request, item, operator, opts) do
    exposure = item.exposure

    attrs = %{
      id: item.run_id,
      tenant_id: request.tenant_id,
      request_id: request.id,
      occurrence_key: item.occurrence_key,
      authority_digest: item.authority_digest,
      source_evidence: item.source_evidence,
      generated_entry_digest: item.generated_entry_digest,
      period_end: exposure.period_end,
      account_id: exposure.account_id,
      exposure_reference: exposure.exposure_reference,
      transaction_currency: exposure.transaction_currency,
      functional_currency: exposure.functional_currency,
      policy_version: 1,
      native_balance: exposure.native_balance,
      functional_carrying_amount: exposure.functional_carrying_amount,
      closing_rate: exposure.closing_rate,
      closing_rate_date: exposure.closing_rate_date,
      closing_rate_source: exposure.closing_rate_source,
      closing_rate_metadata: exposure.closing_rate_metadata,
      remeasured_functional_amount: exposure.remeasured_functional_amount,
      adjustment_amount: exposure.adjustment_amount,
      exposure_type: exposure.exposure_type,
      status: :previewed,
      metadata: %{
        "policy_version" => 1,
        "fx_revaluation_request_id" => request.id,
        "fx_revaluation_authority_digest" => request.authority_digest,
        "fx_revaluation_occurrence_key" => item.occurrence_key
      }
    }

    with {:ok, run} <-
           Ledger.upsert_fx_revaluation_run(attrs,
             authorize?: false,
             tenant: request.tenant_id
           ),
         :ok <- validate_run_identity(run, item, request),
         {:ok, version} <- create_version(run, item.payload, exposure, operator),
         {:ok, policy_run} <- execute_policy(version),
         {:ok, entry} <-
           Ledger.read_one_journal_entry(policy_run.journal_entry_id,
             authorize?: false,
             tenant: request.tenant_id,
             load: [:lines]
           ),
         actual_entry_state <-
           FxRevaluationOccurrence.generated_entry_state(entry, entry.lines, version.id),
         actual_entry_digest <-
           Digest.component("fx-revaluation-generated-entry", actual_entry_state),
         :ok <-
           validate_generated_effect(
             actual_entry_state,
             actual_entry_digest,
             item.generated_entry,
             item.generated_entry_digest
           ) do
      persist_posting_state(
        request,
        run,
        version,
        policy_run,
        entry,
        actual_entry_state,
        opts
      )
    end
  end

  defp validate_run_identity(run, item, request) do
    if %{id: run.id, request_id: run.request_id} == %{id: item.run_id, request_id: request.id},
      do: :ok,
      else: {:error, %{type: :fx_revaluation_run_identity_mismatch}}
  end

  defp validate_generated_effect(_actual, digest, _expected, digest), do: :ok

  defp validate_generated_effect(actual, actual_digest, expected, expected_digest) do
    {:error,
     %{
       type: :fx_revaluation_generated_effect_mismatch,
       expected_digest: expected_digest,
       actual_digest: actual_digest,
       differences: generated_effect_differences(expected, actual)
     }}
  end

  defp generated_effect_differences(expected, actual, path \\ [])

  defp generated_effect_differences(expected, actual, path)
       when is_map(expected) and is_map(actual) do
    expected
    |> Map.keys()
    |> Kernel.++(Map.keys(actual))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      generated_effect_differences(Map.get(expected, key), Map.get(actual, key), path ++ [key])
    end)
  end

  defp generated_effect_differences(expected, actual, path)
       when is_list(expected) and is_list(actual) do
    expected
    |> Enum.zip(actual)
    |> Enum.with_index()
    |> Enum.flat_map(fn {{expected_item, actual_item}, index} ->
      generated_effect_differences(expected_item, actual_item, path ++ [index])
    end)
  end

  defp generated_effect_differences(value, value, _path), do: []

  defp generated_effect_differences(expected, actual, path) do
    [%{path: path, expected: expected, actual: actual}]
  end

  defp persist_posting_state(
         request,
         run,
         version,
         policy_run,
         %{status: :posted} = entry,
         entry_state,
         opts
       ) do
    reversal_date = request.reversal_date

    causal_run = %{
      run
      | request_id: request.id,
        occurrence_key: run.occurrence_key,
        authority_digest: run.authority_digest,
        journal_entry_id: policy_run.journal_entry_id,
        generated_entry_digest: run.generated_entry_digest
    }

    reversal_evidence =
      FxRevaluationOccurrence.reversal_evidence(request, causal_run, entry_state, reversal_date)

    posting_attrs = %{
      canonical_document_version_id: version.id,
      journal_entry_id: policy_run.journal_entry_id,
      reversal_date: reversal_date,
      reversal_evidence_digest: reversal_evidence["digest"],
      metadata:
        Map.merge(run.metadata || %{}, %{
          "policy_run_id" => policy_run.id,
          "fx_revaluation_request_id" => request.id,
          "fx_revaluation_reversal_evidence" => reversal_evidence
        })
    }

    with {:ok, posted_run} <-
           Ledger.mark_fx_revaluation_posted(run, posting_attrs,
             authorize?: false,
             tenant: request.tenant_id
           ),
         {:ok, job} <-
           FxRevaluation.enqueue_reversal(
             request,
             posted_run,
             entry,
             reversal_evidence,
             opts
           ) do
      {:ok,
       %{
         run: posted_run,
         version: version,
         policy_run: policy_run,
         journal_entry: entry,
         generated_entry: entry_state,
         reversal_job: job,
         reversal_evidence: reversal_evidence
       }}
    end
  end

  defp persist_posting_state(
         request,
         run,
         version,
         policy_run,
         %{status: :draft} = entry,
         entry_state,
         _opts
       ) do
    attrs = %{
      canonical_document_version_id: version.id,
      journal_entry_id: policy_run.journal_entry_id,
      reversal_date: request.reversal_date,
      metadata:
        Map.merge(run.metadata || %{}, %{
          "policy_run_id" => policy_run.id,
          "fx_revaluation_request_id" => request.id
        })
    }

    case Ledger.mark_fx_revaluation_pending_approval(run, attrs,
           authorize?: false,
           tenant: request.tenant_id
         ) do
      {:ok, pending_run} ->
        {:ok,
         %{
           run: pending_run,
           version: version,
           policy_run: policy_run,
           journal_entry: entry,
           generated_entry: entry_state,
           reversal_job: nil,
           reversal_evidence: nil
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp persist_posting_state(_request, _run, _version, _policy_run, entry, _state, _opts) do
    {:error, %{type: :fx_revaluation_journal_not_postable, status: entry.status}}
  end

  defp create_version(run, payload, exposure, operator) do
    Versioning.create_version(
      run,
      "fx_revaluation",
      run.tenant_id,
      payload_map: payload,
      canonical: %{
        currency: exposure.transaction_currency,
        total_amount: Decimal.abs(exposure.adjustment_amount),
        document_date: exposure.period_end,
        effective_date: exposure.period_end,
        status: "period_end_revaluation"
      },
      actor: operator.actor
    )
  end

  defp execute_policy(version) do
    with {:ok, results} <- Engine.run_for_canonical(version),
         run when not is_nil(run) <- posted_policy_run(results) do
      {:ok, run}
    else
      nil -> completed_policy_run(version)
      {:error, _reason} = error -> error
    end
  end

  defp posted_policy_run(results) do
    Enum.find_value(results, fn
      {:ok, %{journal_entry_id: journal_entry_id} = run} when is_binary(journal_entry_id) -> run
      _result -> nil
    end)
  end

  defp completed_policy_run(version) do
    case Workflow.list_policy_runs!(
           query: [filter: [canonical_document_version_id: version.id, status: :completed]],
           authorize?: false,
           tenant: version.tenant_id
         ) do
      [run | _rest] -> {:ok, run}
      [] -> {:error, %{type: :fx_revaluation_policy_did_not_post, version_id: version.id}}
    end
  end

  defp validate_request(request, attrs) do
    changed =
      FxRevaluationOccurrence.request_identity_fields()
      |> Enum.reject(&(Map.get(request, &1) == Map.get(attrs, &1)))

    if changed == [] do
      :ok
    else
      {:error, %{type: :fx_revaluation_authority_drift, changed_fields: changed}}
    end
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

  defp lock_operator(operator, request) do
    request
    |> lock_api_client()
    |> validate_locked_operator(operator, request)
  end

  defp lock_api_client(request) do
    now = DateTime.utc_now()

    ApiClient
    |> where(
      [client],
      client.id == ^request.api_client_id and client.tenant_id == ^request.tenant_id and
        is_nil(client.revoked_at) and (is_nil(client.expires_at) or client.expires_at > ^now)
    )
    |> lock("FOR UPDATE")
    |> Repo.one()
  end

  defp validate_locked_operator(nil, _operator, _request),
    do: {:error, %{type: :fx_revaluation_operator_credential_invalid}}

  defp validate_locked_operator(%ApiClient{} = client, operator, request) do
    client_identity = {client.id, client.name, Enum.sort(client.scopes || [])}
    request_identity = {request.api_client_id, request.api_client_name, request.api_client_scopes}

    with true <- FxRevaluationOperator.authenticates_client?(operator, client),
         true <- client_identity == request_identity do
      :ok
    else
      false -> {:error, %{type: :fx_revaluation_operator_credential_invalid}}
    end
  end

  defp lock_authority_rows(source_evidence) do
    items = source_evidence["items"] || []

    account_ids =
      items
      |> Enum.map(&get_in(&1, ["source_evidence", "account", "id"]))
      |> Enum.reject(&is_nil/1)

    rate_ids =
      items
      |> Enum.flat_map(&(get_in(&1, ["source_evidence", "rate_records"]) || []))
      |> Enum.map(& &1["id"])
      |> Enum.reject(&is_nil/1)

    source_rows =
      items
      |> Enum.flat_map(&(get_in(&1, ["source_evidence", "source_rows"]) || []))

    journal_entry_ids = source_rows |> Enum.map(& &1["journal_entry_id"]) |> Enum.uniq()
    line_ids = source_rows |> Enum.map(& &1["line_id"]) |> Enum.uniq()

    with :ok <- lock_exact(Account, account_ids),
         :ok <- lock_exact(ExchangeRate, rate_ids),
         :ok <- lock_exact(JournalEntry, journal_entry_ids) do
      lock_exact(JournalEntryLine, line_ids)
    end
  end

  defp lock_exact(_resource, []), do: :ok

  defp lock_exact(resource, ids) do
    locked_ids =
      resource
      |> where([row], row.id in ^ids)
      |> order_by([row], asc: row.id)
      |> lock("FOR UPDATE")
      |> select([row], row.id)
      |> Repo.all()

    if Enum.sort(locked_ids) == Enum.sort(Enum.uniq(ids)) do
      :ok
    else
      {:error, %{type: :fx_revaluation_source_authority_missing}}
    end
  end

  defp ensure_period_open(tenant, period_end) do
    case PeriodLock.status(tenant, period_end) do
      :open ->
        :ok

      {:error, _reason} = error ->
        error

      {:locked, closed_through} ->
        {:error,
         %{
           type: :period_closed,
           period_end: period_end,
           books_closed_through: closed_through
         }}
    end
  end

  defp output_evidence(request, effects) do
    json_safe(%{
      schema_version: 1,
      request_id: request.id,
      tenant_id: request.tenant_id,
      authority_digest: request.authority_digest,
      effects:
        Enum.map(effects, fn effect ->
          %{
            run_id: effect.run.id,
            occurrence_key: effect.run.occurrence_key,
            canonical_document_version_id: effect.version.id,
            policy_run_id: effect.policy_run.id,
            journal_entry_id: effect.journal_entry.id,
            generated_entry: effect.generated_entry,
            generated_entry_digest: effect.run.generated_entry_digest,
            reversal_evidence: effect.reversal_evidence,
            reversal_job_id: Map.get(effect.reversal_job || %{}, :id)
          }
        end)
    })
  end

  defp runs_for_request(request) do
    FxRevaluationRun
    |> where([run], run.tenant_id == ^request.tenant_id and run.request_id == ^request.id)
    |> order_by([run], asc: run.occurrence_key)
    |> Repo.all()
  end

  defp run_before_persist_hook(request, opts) do
    case Keyword.get(opts, :before_persist_fun) do
      fun when is_function(fun, 1) -> fun.(request)
      nil -> :ok
      _invalid -> {:error, %{type: :fx_revaluation_before_persist_hook_invalid}}
    end
  end

  defp normalize_error(%{} = error), do: error
  defp normalize_error(error), do: %{type: :fx_revaluation_write_failed, reason: inspect(error)}

  defp json_safe(value) do
    value
    |> CanonicalJSON.encode!()
    |> Jason.decode!()
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.ReactorHelpers do
  @moduledoc """
  Universal workflow processor for all Finance reactors.

  Provides standardized quarantine handling, error normalization, workflow tracking,
  telemetry, and activity logging so ALL document types behave consistently.

  Every workflow should just call: ReactorHelpers.process_with_reactor(reactor, tenant, params, workflow_name)
  """

  alias Ash.Error
  alias Backfill.Documents.Versioning
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Provenance.GlMutationRegistry
  alias Backfill.Quarantine
  alias Backfill.Quarantine.ErrorFormatter
  alias Backfill.TenantContext
  alias Backfill.Workflows
  alias Reactor
  alias Reactor.Error.Invalid, as: ReactorInvalid
  alias Reactor.Error.Invalid.RunStepError

  require Logger

  @accounting_date_fields %{
    Backfill.Inbound.Finance.BankTransferReactor => [:transfer_date],
    Backfill.Inbound.Finance.BillPaymentReactor => [:payment_date],
    Backfill.Inbound.Finance.CreditMemoReactor => [:document_date, :effective_date, :issued_at],
    Backfill.Inbound.Finance.DepositReactor => [:deposit_date],
    Backfill.Inbound.Finance.ExpenseReactor => [:document_date, :effective_date, :expense_date],
    Backfill.Inbound.Finance.InvoiceReactor => [:document_date, :effective_date, :issued_at],
    Backfill.Inbound.Finance.PaymentReactor => [:occurred_at],
    Backfill.Inbound.Finance.PurchaseOrderReactor => [:issued_at],
    Backfill.Inbound.Finance.QuoteReactor => [:issued_at],
    Backfill.Inbound.Finance.RefundReceiptReactor => [
      :document_date,
      :effective_date,
      :refund_date
    ],
    Backfill.Inbound.Finance.SalesReceiptReactor => [
      :document_date,
      :effective_date,
      :receipt_date
    ],
    Backfill.Inbound.Finance.VendorBillReactor => [
      :document_date,
      :effective_date,
      :bill_date
    ],
    Backfill.Inbound.Finance.VendorCreditReactor => [
      :document_date,
      :effective_date,
      :credit_date
    ]
  }
  @doc """
  Processes a payload through a reactor with full error handling, quarantine, telemetry, and workflow tracking.

  This is the ONE function that ALL workflows should call.

  ## Parameters
    - reactor_module: The reactor module to run (e.g., InvoiceReactor)
    - tenant: Tenant struct
    - params: Payload params
    - workflow_name: Name for quarantine/telemetry (e.g., "inbound.invoice")

  ## Returns
    - {:ok, result} on success
    - {:error, {:invalid_payload, errors, meta}} on validation errors (quarantined)
    - {:error, {:processing_failed, detail}} on persistence errors (quarantined)
    - {:error, reason} on other errors

  ## Examples

      def process(tenant, params, opts \\ []) do
        ReactorHelpers.process_with_reactor(InvoiceReactor, tenant, params, "inbound.invoice", opts)
      end
  """
  def process_with_reactor(reactor_module, tenant, params, workflow_name, opts \\ []) do
    case validate_reactor_provenance(reactor_module, opts) do
      :ok ->
        process_with_validated_provenance(reactor_module, tenant, params, workflow_name, opts)

      {:error, _reason} = error ->
        error
    end
  end

  defp process_with_validated_provenance(reactor_module, tenant, params, workflow_name, opts) do
    params =
      if Keyword.get(opts, :default_connection?, true) do
        default_connection(params, tenant)
      else
        params
      end

    telemetry_prefix = build_telemetry_prefix(workflow_name)
    quarantine? = Keyword.get(opts, :quarantine?, true)

    reactor_module
    |> run_reactor_step(tenant, params, workflow_name, telemetry_prefix, opts)
    |> handle_reactor_result(tenant, params, workflow_name, quarantine?)
  end

  defp handle_reactor_result(reactor_result, tenant, params, workflow_name, quarantine?) do
    case reactor_result do
      {:ok, result} ->
        {:ok, result}

      # Policy decisions belong to the caller. Quarantining these would
      # create a second, retryable copy of an otherwise valid command.
      {:error, {:posting_blocked, reason}} ->
        {:error, reason}

      {:error, {:invalid_payload, errors}} ->
        if quarantine? do
          record =
            quarantine!(tenant, workflow_name, "invalid_payload", params, %{errors: errors})

          {:error, {:invalid_payload, errors, %{quarantine_id: maybe_id(record), detail: errors}}}
        else
          {:error, {:invalid_payload, errors}}
        end

      {:error, {:persistence_failed, reason}} ->
        if quarantine? do
          record =
            quarantine!(
              tenant,
              workflow_name,
              "persistence_failed",
              params,
              %{error: inspect(reason)}
            )

          {:error,
           {:processing_failed,
            %{
              reason: "persistence_failed",
              detail: reason,
              quarantine_id: maybe_id(record)
            }}}
        else
          {:error, {:processing_failed, %{reason: "persistence_failed", detail: reason}}}
        end

      {:error, reason} ->
        # Catch-all for other errors (exceptions, workflow logging failures, etc.)
        if quarantine? do
          record =
            quarantine!(
              tenant,
              workflow_name,
              "processing_error",
              params,
              %{error: inspect(reason)}
            )

          {:error,
           {:processing_failed,
            %{
              reason: "processing_error",
              detail: reason,
              quarantine_id: maybe_id(record)
            }}}
        else
          {:error, {:processing_failed, %{reason: "processing_error", detail: reason}}}
        end
    end
  end

  @doc """
  Updates a GL-posting document through the workflow boundary and records a
  correction version so policy evaluation is re-run for the updated payload.
  """
  def update_document(record, attrs, document_type, opts \\ []) do
    mutate_and_version(record, attrs, :update, document_type, opts)
  end

  @doc """
  Runs an update action on a GL-posting document and records a correction
  version. Use this for API actions such as confirm/mark-paid that are not the
  resource's primary `:update` action.
  """
  def mutate_and_version(record, attrs, action, document_type, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant) || record.tenant_id
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant_id, actor) |> Keyword.put(:action, action)

    mutate = fn ->
      with {:ok, updated} <- Ash.update(record, attrs, ash_opts),
           {:ok, _version} <-
             Versioning.create_correction_version_and_enqueue(
               updated,
               document_type,
               tenant_id,
               version_opts(actor)
             ) do
        updated
      end
    end

    with :ok <- reject_lifecycle_provenance(opts) do
      # Ash reuses an enclosing transaction without calling on_transaction_begin.
      TenantContext.with(tenant_id, fn ->
        Ash.transact(record.__struct__, mutate, tenant: tenant_id)
      end)
    end
  end

  @doc """
  Runs an update action on a GL-posting document without adding a second
  correction version.

  Use this only for resource actions that already create a canonical version in
  an `after_action` hook, such as approval actions with posting-readiness checks.
  """
  def mutate_document(record, attrs, action, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant) || record.tenant_id
    actor = Keyword.get(opts, :actor)
    ash_opts = ash_opts(tenant_id, actor) |> Keyword.put(:action, action)

    with :ok <- reject_lifecycle_provenance(opts) do
      Ash.update(record, attrs, ash_opts)
    end
  end

  @doc """
  Builds the human-readable approver string required by document approval
  actions from a web/API actor.
  """
  def approval_actor_label(opts) do
    opts
    |> Keyword.get(:actor)
    |> actor_label()
  end

  defp actor_label(%{api_client_name: name}) when is_binary(name) and name != "", do: name
  defp actor_label(%{api_client_id: id}) when is_binary(id) and id != "", do: id
  defp actor_label(%{user: user}) when is_map(user), do: user_label(user)
  defp actor_label(_actor), do: "api"

  defp user_label(user) do
    Map.get(user, :email) || Map.get(user, "email") || Map.get(user, :id) ||
      Map.get(user, "id") || "api"
  end

  @doc """
  Deletes draft documents directly, and voids non-draft documents so existing
  postings are reversed through the tombstone policy path.

  Returns `{:ok, :deleted}` when the draft was destroyed and `{:ok, :voided}`
  when a posted document was reversed, so callers can report the outcome
  accurately instead of always claiming a hard delete.
  """
  def delete_or_void_document(record, _document_type, opts \\ []) do
    tenant_id = Keyword.get(opts, :tenant) || record.tenant_id
    actor = Keyword.get(opts, :actor)

    with :ok <- reject_lifecycle_provenance(opts) do
      if draft_document?(record) do
        destroy_draft(record, tenant_id, actor)
      else
        void_document(record, tenant_id, actor)
      end
    end
  end

  defp destroy_draft(record, tenant_id, actor) do
    case Ash.destroy(record, ash_opts(tenant_id, actor)) do
      :ok -> {:ok, :deleted}
      {:ok, _destroyed} -> {:ok, :deleted}
      {:error, _reason} = error -> error
    end
  end

  defp void_document(record, tenant_id, actor) do
    case Ash.update(record, %{}, ash_opts(tenant_id, actor) |> Keyword.put(:action, :void)) do
      {:ok, _voided} -> {:ok, :voided}
      {:error, _reason} = error -> error
    end
  end

  # Stamp the tenant's default first-party ("api"/"default") connection onto any
  # canonical payload that arrives without one. This is the single shared seam for
  # every first-party create surface (REST API tools, LiveView forms): all of
  # them call a `*Workflow.process/2` that funnels here. A non-NULL connection_id is
  # what lets the source-identity upsert dedupe replays. Idempotent: callers that
  # already set a connection keep theirs untouched.
  defp default_connection(params, tenant) when is_map(params) do
    ConnectionDefaults.put_api_connection_id(params, tenant)
  end

  defp default_connection(params, _tenant), do: params

  defp validate_accounting_date(reactor_module, params) do
    case Map.get(@accounting_date_fields, reactor_module) do
      nil ->
        :ok

      fields ->
        payload = nested_payload(params)

        if Enum.any?(fields, &accounting_date_present?(payload, &1)) do
          :ok
        else
          {:error,
           {:invalid_payload,
            %{
              accounting_date: [
                "is required; provide one of #{Enum.map_join(fields, ", ", &to_string/1)}"
              ]
            }}}
        end
    end
  end

  defp nested_payload(%{} = params) do
    case Map.get(params, :payload) || Map.get(params, "payload") do
      %{} = payload -> payload
      _other -> params
    end
  end

  defp nested_payload(params), do: params

  defp accounting_date_present?(%{} = payload, field) do
    case Map.get(payload, field) || Map.get(payload, to_string(field)) do
      value when is_binary(value) -> String.trim(value) != ""
      %Date{} -> true
      %DateTime{} -> true
      %NaiveDateTime{} -> true
      _other -> false
    end
  end

  defp accounting_date_present?(_payload, _field), do: false

  defp run_validated_reactor(reactor_module, tenant, params, opts) do
    with :ok <- validate_accounting_date(reactor_module, params) do
      run_reactor(reactor_module, tenant, params, opts)
    end
  end

  defp run_reactor_step(reactor_module, tenant, params, workflow_name, telemetry_prefix, opts) do
    if Keyword.get(opts, :workflow_tracking?, true) do
      run_step(:reactor, tenant, workflow_name, telemetry_prefix, fn ->
        run_validated_reactor(reactor_module, tenant, params, opts)
      end)
    else
      case run_validated_reactor(reactor_module, tenant, params, opts) do
        {:ok, result, _metadata} -> {:ok, result}
        result -> result
      end
    end
  end

  defp validate_reactor_provenance(reactor_module, opts) do
    pair = {Keyword.fetch(opts, :mutation_context), Keyword.fetch(opts, :mutation_event)}

    case pair do
      {:error, :error} ->
        :ok

      {{:ok, %Backfill.Provenance.MutationContext{}},
       {:ok, %Backfill.Provenance.MutationEventContext{}}} ->
        if GlMutationRegistry.provenance_reactor?(reactor_module) do
          :ok
        else
          {:error, {:provenance_writer_not_registered, reactor_module}}
        end

      _invalid_pair ->
        {:error, :mutation_context_pair_required}
    end
  end

  defp reject_lifecycle_provenance(opts) do
    if Keyword.has_key?(opts, :mutation_context) or Keyword.has_key?(opts, :mutation_event) do
      {:error, :provenance_lifecycle_writer_not_registered}
    else
      :ok
    end
  end

  defp run_reactor(reactor_module, tenant, params, opts) do
    context =
      %{}
      |> maybe_put_context(:actor, Keyword.get(opts, :actor))
      |> maybe_put_context(:mutation_context, Keyword.get(opts, :mutation_context))
      |> maybe_put_context(:mutation_event, Keyword.get(opts, :mutation_event))
      |> maybe_put_context(:command_action, Keyword.get(opts, :command_action))
      |> maybe_put_context(:semantic_action, Keyword.get(opts, :semantic_action))
      |> maybe_put_context(
        :finalize_mutation_group?,
        Keyword.get(opts, :finalize_mutation_group?)
      )
      |> maybe_put_context(:policy_enqueue_fun, Keyword.get(opts, :policy_enqueue_fun))
      |> maybe_put_context(:source_evidence, Keyword.get(opts, :source_evidence))
      |> maybe_put_context(:source_evidence_input, Keyword.get(opts, :source_evidence_input))
      |> maybe_put_context(
        :source_evidence_request_identity,
        Keyword.get(opts, :source_evidence_request_identity)
      )
      |> maybe_put_context(:atomic_companion, Keyword.get(opts, :atomic_companion))
      |> maybe_put_context(
        :atomic_companion_evidence,
        Keyword.get(opts, :atomic_companion_evidence)
      )

    reactor_opts = [async?: Keyword.get(opts, :reactor_async?, true)]

    reactor = Reactor.Builder.ensure_middleware!(reactor_module.reactor(), TenantContext)

    result =
      TenantContext.with(tenant.id, fn ->
        Reactor.run(reactor, %{tenant: tenant, payload: params}, context, reactor_opts)
      end)

    case result do
      {:ok, result} ->
        {:ok, result,
         %{
           document_id: Map.get(result, :document_id),
           document_version_id: Map.get(result, :document_version_id)
         }}

      {:error, %ReactorInvalid{} = error} ->
        {:error, normalize_reactor_error(error)}

      {:error, reason} ->
        {:error, {:exception, normalize_detail(reason)}}
    end
  end

  defp maybe_put_context(context, _key, nil), do: context
  defp maybe_put_context(context, key, value), do: Map.put(context, key, value)

  defp normalize_reactor_error(%ReactorInvalid{errors: errors}) do
    errors
    |> Enum.find_value(fn
      %RunStepError{error: {:invalid_payload, detail}} ->
        {:invalid_payload, normalize_detail(detail)}

      %RunStepError{error: {:persistence_failed, {:posting_blocked, _} = blocked}} ->
        blocked

      %RunStepError{error: {:persistence_failed, detail}} ->
        {:persistence_failed, normalize_detail(detail)}

      %RunStepError{error: {:version_creation_failed, detail}} ->
        {:persistence_failed, normalize_detail(detail)}

      %RunStepError{error: %UndefinedFunctionError{} = exception} ->
        {:persistence_failed, exception}

      %RunStepError{error: {:error, detail}} ->
        {:persistence_failed, normalize_detail(detail)}

      _ ->
        nil
    end)
    |> case do
      nil -> {:exception, errors}
      value -> value
    end
  end

  defp normalize_detail({_, inner}) when is_map(inner), do: inner

  defp normalize_detail(%{__exception__: true} = detail),
    do: %{message: Exception.message(detail)}

  defp normalize_detail(%Error.Invalid{} = detail), do: %{message: Exception.message(detail)}
  defp normalize_detail(%{} = detail), do: detail
  defp normalize_detail(detail) when is_binary(detail), do: %{message: detail}
  defp normalize_detail(detail), do: %{message: inspect(detail)}

  def ash_opts(tenant_id, nil), do: [tenant: tenant_id, authorize?: false]
  def ash_opts(tenant_id, actor), do: [tenant: tenant_id, actor: actor]

  def version_opts(nil), do: [version_type: :correction]
  def version_opts(actor), do: [actor: actor, version_type: :correction]

  def initial_version_opts(nil), do: []
  def initial_version_opts(actor), do: [actor: actor]

  defp draft_document?(%{approval_status: status}) when status in [:draft, "draft"], do: true
  defp draft_document?(%{status: status}) when status in [:draft, "draft"], do: true
  defp draft_document?(_record), do: false

  defp run_step(step, tenant, workflow_name, telemetry_prefix, fun) do
    attrs = %{workflow: workflow_name, step: to_string(step), tenant_id: tenant.id}

    case Workflows.start_step(attrs) do
      {:ok, execution} ->
        started = System.monotonic_time()

        result =
          try do
            fun.()
          rescue
            exception ->
              {:exception, exception, __STACKTRACE__}
          end

        duration = System.monotonic_time() - started
        telemetry_meta = %{tenant_id: tenant.id, workflow: workflow_name, step: step}

        case result do
          {:ok, value} ->
            Workflows.finish_step(execution, "completed")
            emit_telemetry(telemetry_prefix, step, :ok, duration, telemetry_meta)
            {:ok, value}

          {:ok, value, meta} ->
            Workflows.finish_step(execution, "completed", meta)
            emit_telemetry(telemetry_prefix, step, :ok, duration, Map.merge(telemetry_meta, meta))
            {:ok, value}

          {:error, reason} ->
            Workflows.finish_step(execution, "failed", %{error: encode_error(reason)})
            emit_telemetry(telemetry_prefix, step, :error, duration, telemetry_meta)
            {:error, reason}

          {:exception, exception, stacktrace} ->
            Logger.error(
              "[Inbound] #{step} step crashed: #{Exception.format(:error, exception, stacktrace)}"
            )

            Workflows.finish_step(execution, "failed", %{
              error: %{
                exception: Exception.message(exception),
                type: Exception.format(:error, exception, stacktrace)
              }
            })

            emit_telemetry(telemetry_prefix, step, :error, duration, telemetry_meta)
            {:error, {:exception, exception}}
        end

      {:error, reason} ->
        {:error, {:workflow_logging_failed, reason}}
    end
  end

  defp quarantine!(tenant, workflow_name, reason, payload, details) do
    attrs = %{
      workflow: workflow_name,
      reason: reason,
      payload: payload,
      details: details,
      tenant_id: tenant.id
    }

    case Quarantine.create(attrs) do
      {:ok, record} ->
        log_quarantine(record, tenant, workflow_name, reason, payload, details)
        record

      {:error, changeset} ->
        Logger.error("Failed to create quarantine record: #{inspect(changeset.errors)}")
        nil
    end
  end

  defp encode_error({type, detail}) do
    %{type: type, detail: normalize_detail(detail)}
  end

  defp encode_error(reason) when is_binary(reason), do: %{detail: reason}
  defp encode_error(reason), do: %{detail: normalize_detail(reason)}

  defp emit_telemetry(prefix, step, status, duration, metadata) do
    :telemetry.execute(
      prefix ++ [step, status],
      %{duration: System.convert_time_unit(duration, :native, :microsecond)},
      metadata
    )
  end

  defp log_quarantine(record, tenant, workflow_name, reason, payload, details) do
    error_summary = ErrorFormatter.summary(reason, details)
    validation_fields = ErrorFormatter.validation_fields(details)
    {source_system, source_id} = payload_identity(payload)

    Logger.error(
      "[Inbound] Quarantined #{workflow_name} payload (#{reason}): #{error_summary}",
      tenant_id: tenant.id,
      workflow: workflow_name,
      reason: reason,
      quarantine_id: record.id,
      error_summary: error_summary,
      validation_fields: validation_fields,
      source_system: source_system,
      source_id: source_id
    )
  end

  defp payload_identity(payload) do
    nested_payload = payload_value(payload, :payload)

    source_system =
      payload_value(payload, :source_system) ||
        payload_value(nested_payload, :source_system)

    source_id =
      payload_value(payload, :source_id) ||
        payload_value(payload, :invoice_id) ||
        payload_value(payload, :id) ||
        payload_value(nested_payload, :source_id) ||
        payload_value(nested_payload, :invoice_id) ||
        payload_value(nested_payload, :id)

    {source_system, source_id}
  end

  defp payload_value(%{} = payload, :payload),
    do: Map.get(payload, "payload") || Map.get(payload, :payload)

  defp payload_value(%{} = payload, :source_system),
    do: Map.get(payload, "source_system") || Map.get(payload, :source_system)

  defp payload_value(%{} = payload, :source_id),
    do: Map.get(payload, "source_id") || Map.get(payload, :source_id)

  defp payload_value(%{} = payload, :invoice_id),
    do: Map.get(payload, "invoice_id") || Map.get(payload, :invoice_id)

  defp payload_value(%{} = payload, :id), do: Map.get(payload, "id") || Map.get(payload, :id)
  defp payload_value(_payload, _key), do: nil

  defp build_telemetry_prefix(workflow_name) do
    # "inbound.invoice" -> [:backfill, :workflow, :invoice]
    # All valid workflow types already exist as atoms; unknown types get :unknown
    doc_type_str = workflow_name |> String.split(".") |> List.last()

    doc_type =
      try do
        String.to_existing_atom(doc_type_str)
      rescue
        ArgumentError -> :unknown
      end

    [:backfill, :workflow, doc_type]
  end

  defp maybe_id(nil), do: nil
  defp maybe_id(record), do: record.id
end

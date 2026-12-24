# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.PaymentWorkflow do
  @moduledoc """
  Canonical Payment ingestion and authenticated semantic-action workflow.
  """

  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.{PaymentReactor, ReactorHelpers}
  alias Backfill.Inbound.Finance.PaymentWorkflow.Allocations
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Provenance.BulkResult
  alias Backfill.Provenance.Codecs.Payment, as: PaymentCodec

  alias Backfill.Provenance.{
    Digest,
    DocumentTypeTransition,
    MutationContext,
    MutationEventContext,
    PaymentApplication,
    PaymentCommandIdentity,
    ResourcePropagation,
    StoredIntegrity
  }

  alias Backfill.Provenance.ResourceWriter
  alias Backfill.Provenance.Specs.Payment, as: PaymentSpec
  alias Backfill.Resources.CanonicalMutation
  alias Backfill.Resources.Finance.Payment

  @document_type PaymentSpec.document_type()
  @legacy_document_type "payment"

  def process(tenant, params, opts \\ []) do
    case Keyword.pop(opts, :actor_provenance) do
      {nil, opts} ->
        params = put_accepted_occurred_at(params, Keyword.get(opts, :mutation_event))

        ReactorHelpers.process_with_reactor(
          PaymentReactor,
          tenant,
          params,
          "inbound.payment",
          opts
        )

      {actor_provenance, opts} ->
        process_actor_command(tenant, params, actor_provenance, opts)
    end
  end

  # Explicitly retained for context-free hosts that remain classified
  # legacy_unsupported. The authenticated REST confirm route uses the arity-3
  # function below.
  def confirm(%Payment{} = payment, opts \\ []) do
    ReactorHelpers.mutate_and_version(payment, %{}, :complete, @legacy_document_type, opts)
  end

  @doc "Completes one tenant-authorized Payment through its registered atomic writer."
  def confirm(tenant, %Payment{} = payment, opts) when is_list(opts) do
    target_document_id = payment.id

    with false <-
           Keyword.has_key?(opts, :mutation_context) or Keyword.has_key?(opts, :mutation_event),
         true <- payment.tenant_id == tenant.id,
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         :complete <- Keyword.get(provenance, :action),
         ^target_document_id <- Keyword.get(provenance, :target_document_id),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :payment,
             Keyword.get(opts, :actor),
             Keyword.get(provenance, :surface),
             :complete,
             command_key,
             provenance
           ),
         event_key = Keyword.get(provenance, :event_idempotency_key, command_key),
         {:ok, payload, accepted_base} <-
           action_payload(mutation_context, payment, :complete, event_key),
         actor_event = %{
           route_action: :complete,
           command_action: :complete,
           semantic_action: :complete,
           event_key: event_key,
           target_document_id: payment.id,
           mutation_context: mutation_context,
           accepted_base: accepted_base
         },
         {:ok, result} <- bind_and_run_actor_event(tenant, payload, actor_event, opts),
         {:ok, updated} <-
           Finance.get_canonical_payment(result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok, updated}
    else
      true -> {:error, :payment_provenance_context_conflict}
      false -> {:error, :tenant_mismatch}
      nil -> {:error, :payment_action_identity_mismatch}
      :error -> {:error, :payment_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :payment_action_identity_mismatch}
    end
  end

  def confirm(_tenant, _payment, _opts), do: {:error, :payment_action_invalid}

  @doc """
  Voids one tenant-authorized Payment through its registered atomic writer.

  `:delete` is a distinct command identity with the same product effect as
  `:void`: the Payment is retained, receives a tombstone version, and its active
  Invoice applications are withdrawn atomically. Physical destroy is forbidden.
  """
  def perform_action(tenant, payment, action, opts \\ [])

  def perform_action(tenant, %Payment{} = payment, action, opts)
      when action in [:void, :delete] and is_list(opts) do
    target_document_id = payment.id

    with false <-
           Keyword.has_key?(opts, :mutation_context) or Keyword.has_key?(opts, :mutation_event),
         true <- payment.tenant_id == tenant.id,
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         ^action <- Keyword.get(provenance, :action),
         ^target_document_id <- Keyword.get(provenance, :target_document_id),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :payment,
             Keyword.get(opts, :actor),
             Keyword.get(provenance, :surface),
             action,
             command_key,
             provenance
           ),
         event_key = Keyword.get(provenance, :event_idempotency_key, command_key),
         {:ok, payload, accepted_base} <-
           action_payload(mutation_context, payment, action, event_key),
         actor_event = %{
           route_action: action,
           command_action: :update,
           semantic_action: action,
           event_key: event_key,
           target_document_id: payment.id,
           mutation_context: mutation_context,
           accepted_base: accepted_base
         },
         {:ok, result} <-
           bind_and_run_actor_event(
             tenant,
             payload,
             actor_event,
             Keyword.put(opts, :atomic_payment_application?, true)
           ),
         {:ok, updated} <-
           Finance.get_canonical_payment(result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok, updated}
    else
      true -> {:error, :payment_provenance_context_conflict}
      false -> {:error, :tenant_mismatch}
      nil -> {:error, :payment_action_identity_mismatch}
      :error -> {:error, :payment_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :payment_action_identity_mismatch}
    end
  end

  def perform_action(_tenant, _payment, _action, _opts),
    do: {:error, :payment_action_invalid}

  @doc """
  Assigns one deposit Account UUID to multiple authorized Payments.

  The list command owns one actor group. Targets are sorted by Payment UUID and
  each target receives a deterministic event key so an individual success can
  be retried without replaying a sibling failure.
  """
  def perform_bulk_action(tenant, payments, action, deposit_account_id, opts \\ [])

  def perform_bulk_action(
        tenant,
        payments,
        :assign_deposit_account,
        deposit_account_id,
        opts
      )
      when is_list(payments) and is_binary(deposit_account_id) and is_list(opts) do
    with {:selection, [_ | _] = sorted} <-
           {:selection, Enum.sort_by(payments, & &1.id)},
         {:duplicates, false} <-
           {:duplicates, length(sorted) != length(Enum.uniq_by(sorted, & &1.id))},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:surface, :ui} <- {:surface, Keyword.get(provenance, :surface)},
         {:action, :bulk_assign_deposit_account} <-
           {:action, Keyword.get(provenance, :action)},
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         target_ids = Enum.map(sorted, & &1.id),
         intent_digest =
           Digest.component("payment-bulk-deposit-account", %{
             "deposit_account_id" => deposit_account_id,
             "target_ids" => target_ids
           }),
         provenance =
           provenance
           |> Keyword.put(:correlation_id, intent_digest)
           |> Keyword.put(:idempotency_scope, "payment:ui:bulk"),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :payment,
             Keyword.get(opts, :actor),
             :ui,
             :bulk_assign_deposit_account,
             command_key,
             provenance
           ),
         prepared <-
           prepare_bulk_targets(
             tenant,
             sorted,
             deposit_account_id,
             command_key,
             mutation_context,
             opts
           ),
         {:ok, _group} <- PaymentSpec.writer().begin_group(mutation_context),
         results <- run_bulk_targets(tenant, prepared, opts),
         {:ok, group} <- BulkResult.finalize(PaymentSpec.writer(), mutation_context, results) do
      success_count = Enum.count(results, &match?(%{result: {:ok, _}}, &1))
      failure_count = length(results) - success_count

      {:ok,
       %{
         action: :assign_deposit_account,
         results: results,
         success_count: success_count,
         failure_count: failure_count,
         group_id: group && group.id,
         group_status: BulkResult.status(success_count, failure_count)
       }}
    else
      {:selection, []} ->
        {:error, :payment_bulk_selection_required}

      {:duplicates, true} ->
        {:error, :payment_bulk_selection_duplicate}

      {:surface, _surface} ->
        {:error, :payment_bulk_surface_invalid}

      {:action, _action} ->
        {:error, :payment_action_identity_mismatch}

      {:error, :group_idempotency_conflict} ->
        {:error, :payment_bulk_command_identity_mismatch}

      :error ->
        {:error, :payment_actor_provenance_required}

      {:error, _reason} = error ->
        error
    end
  end

  def perform_bulk_action(_tenant, _payments, _action, _deposit_account_id, _opts),
    do: {:error, :payment_bulk_action_invalid}

  defp prepare_bulk_targets(
         tenant,
         payments,
         deposit_account_id,
         command_key,
         mutation_context,
         opts
       ) do
    Enum.map(payments, fn payment ->
      event_key = "#{command_key}:payment:#{payment.id}"

      result =
        with true <- payment.tenant_id == tenant.id,
             {:ok, authorized} <-
               Finance.get_canonical_payment(payment.id,
                 tenant: tenant.id,
                 actor: Keyword.get(opts, :actor)
               ),
             true <- payment_locator(payment) == payment_locator(authorized),
             {:ok, payload, accepted_base} <-
               bulk_deposit_payload(
                 tenant.id,
                 authorized,
                 deposit_account_id,
                 mutation_context,
                 event_key
               ) do
          {:ok, payload,
           %{
             route_action: :bulk_assign_deposit_account,
             command_action: :update,
             semantic_action: nil,
             event_key: event_key,
             target_document_id: authorized.id,
             mutation_context: mutation_context,
             accepted_base: accepted_base
           }}
        else
          false -> {:error, :resource_update_target_mismatch}
          {:error, _reason} = error -> error
        end

      %{event_key: event_key, target_id: payment.id, prepared: result}
    end)
  end

  defp run_bulk_targets(tenant, prepared, opts) do
    Enum.map(prepared, fn
      %{prepared: {:ok, payload, actor_event}} = target ->
        result =
          bind_and_run_actor_event(
            tenant,
            payload,
            actor_event,
            Keyword.put(opts, :finalize_mutation_group?, false)
          )

        target |> Map.delete(:prepared) |> Map.put(:result, result)

      %{prepared: {:error, reason}} = target ->
        target |> Map.delete(:prepared) |> Map.put(:result, {:error, reason})
    end)
  end

  defp bulk_deposit_payload(
         tenant_id,
         payment,
         deposit_account_id,
         mutation_context,
         event_key
       ) do
    case ResourcePropagation.accepted_actor_mutation(
           PaymentSpec,
           tenant_id,
           mutation_context,
           event_key
         ) do
      {_group,
       %CanonicalMutation{
         document_id: document_id,
         command: %{"input_payload" => payload},
         expected_base_version_id: version_id,
         expected_base_content_hash: content_hash
       }}
      when document_id == payment.id ->
        if payment_locator(payment) == payment_locator(payload) and
             Map.get(payload, "deposit_to_account_id") == deposit_account_id do
          {:ok, Map.put(payload, "payment_id", payment.source_id),
           %{version_id: version_id, content_hash: content_hash, retry?: true}}
        else
          {:error, :payment_bulk_command_identity_mismatch}
        end

      {_group, %CanonicalMutation{}} ->
        {:error, :resource_update_target_mismatch}

      nil ->
        with {:ok, %{version: head}} <-
               StoredIntegrity.current_head(
                 tenant_id,
                 payment.id,
                 [@document_type, @legacy_document_type]
               ),
             true <- payment_locator(payment) == payment_locator(head.payload) do
          payload =
            head.payload
            |> Map.put("payment_id", payment.source_id)
            |> Map.put("source_id", payment.source_id)
            |> Map.put("source_system", payment.source_system)
            |> Map.put("connection_id", payment.connection_id)
            |> Map.put("deposit_to_account_id", deposit_account_id)

          {:ok, payload, base_reference(head)}
        else
          false -> {:error, :resource_update_target_mismatch}
          {:error, :stored_history_missing} -> {:error, :resource_head_missing}
          {:error, _reason} -> {:error, :resource_head_integrity_invalid}
        end
    end
  end

  defp process_actor_command(tenant, params, provenance, opts)
       when is_map(params) and is_list(provenance) do
    with {:context, false} <-
           {:context,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:ok, route_action} <- Keyword.fetch(provenance, :action),
         {:ok, surface} <- Keyword.fetch(provenance, :surface),
         {:ok, command_action, target_document_id} <-
           actor_command_target(route_action, provenance),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :payment,
             Keyword.get(opts, :actor),
             Keyword.get(provenance, :surface),
             route_action,
             command_key,
             provenance
           ),
         params <-
           params
           |> put_source_identity(command_action, surface, command_key)
           |> put_connection_identity(command_action, surface, tenant)
           |> put_accepted_occurred_at(mutation_context),
         {:ok, params} <- Allocations.prepare_api_allocations(tenant.id, params, mutation_context),
         actor_event = %{
           route_action: route_action,
           command_action: command_action,
           semantic_action: nil,
           event_key: command_key,
           target_document_id: target_document_id,
           mutation_context: mutation_context,
           accepted_base: nil
         },
         {:ok, result} <- run_actor_command(tenant, params, actor_event, opts) do
      {:ok, result}
    else
      {:context, true} -> {:error, :payment_provenance_context_conflict}
      nil -> {:error, :payment_action_identity_mismatch}
      :error -> {:error, :payment_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :payment_action_identity_mismatch}
    end
  end

  defp process_actor_command(_tenant, _params, _provenance, _opts),
    do: {:error, :payment_actor_provenance_required}

  defp run_actor_command(tenant, params, %{command_action: :create} = actor_event, opts) do
    run_create_actor_event(
      tenant,
      params,
      actor_event.event_key,
      actor_event.mutation_context,
      actor_event,
      opts
    )
  end

  defp run_actor_command(tenant, params, %{command_action: :update} = actor_event, opts) do
    bind_and_run_actor_event(tenant, params, actor_event, opts)
  end

  defp run_create_actor_event(
         tenant,
         params,
         command_key,
         mutation_context,
         actor_event,
         opts
       ) do
    case provenance_event_context(mutation_context, params, command_key, nil) do
      {:ok, %MutationEventContext{expected_base_version_id: nil} = mutation_event} ->
        run_actor_event_with_context(
          tenant,
          params,
          actor_event,
          mutation_event,
          opts
        )

      {:ok, %MutationEventContext{}} ->
        {:error, :payment_create_locator_conflict}

      {:error, {:resource_document_type_transition_required, _legacy_type, @document_type}} ->
        {:error, :payment_create_locator_conflict}

      {:error, _reason} = error ->
        error
    end
  end

  defp bind_and_run_actor_event(tenant, params, actor_event, opts) do
    case ResourcePropagation.bind_update_target(
           :payment,
           tenant.id,
           params,
           actor_event.target_document_id
         ) do
      {:ok, %{base: base}} ->
        with :ok <- validate_binding_base(actor_event.accepted_base, base) do
          run_actor_event(tenant, params, actor_event, opts)
        end

      {:transition_required, _binding} ->
        transition_and_run_actor_event(tenant, params, actor_event, opts)

      {:error, _reason} = error ->
        error
    end
  end

  defp transition_and_run_actor_event(tenant, params, actor_event, opts) do
    ResourceWriter.with_transition_transaction(opts, fn transaction_opts ->
      run_after_transition_binding(tenant, params, actor_event, transaction_opts)
    end)
  end

  defp run_after_transition_binding(tenant, params, actor_event, opts) do
    case ResourcePropagation.bind_update_target(
           :payment,
           tenant.id,
           params,
           actor_event.target_document_id
         ) do
      {:ok, %{base: base}} ->
        with :ok <- validate_binding_base(actor_event.accepted_base, base) do
          run_actor_event(tenant, params, actor_event, opts)
        end

      {:transition_required, %{from_document_type: legacy_type}} ->
        transition_legacy_head(tenant, params, legacy_type, actor_event, opts)

      {:error, _reason} = error ->
        error
    end
  end

  defp transition_legacy_head(tenant, params, legacy_type, actor_event, opts) do
    transition_key = "#{actor_event.event_key}:document-type-transition"

    with {:ok, transition_event} <-
           DocumentTypeTransition.event_context(
             actor_event.mutation_context,
             actor_event.target_document_id,
             legacy_type,
             transition_key
           ),
         :ok <- validate_event_base(actor_event.accepted_base, transition_event),
         {:ok, %{version: transition_version}} <-
           DocumentTypeTransition.transition(
             tenant,
             actor_event.target_document_id,
             legacy_type,
             actor_event.mutation_context,
             transition_event,
             actor: Keyword.get(opts, :actor),
             finalize_group?: false
           ) do
      actor_event = %{actor_event | accepted_base: base_reference(transition_version)}
      run_actor_event(tenant, params, actor_event, opts)
    end
  end

  defp run_actor_event(tenant, params, actor_event, opts) do
    with {:ok, mutation_event} <-
           provenance_event_context(
             actor_event.mutation_context,
             params,
             actor_event.event_key,
             actor_event.target_document_id
           ) do
      run_actor_event_with_context(tenant, params, actor_event, mutation_event, opts)
    end
  end

  defp run_actor_event_with_context(tenant, params, actor_event, mutation_event, opts) do
    with :ok <- validate_event_base(actor_event.accepted_base, mutation_event),
         {:ok, reactor_opts} <-
           payment_application_opts(actor_event, params, opts) do
      reactor_opts =
        reactor_opts
        |> Keyword.merge(
          command_action: actor_event.command_action,
          default_connection?: false,
          mutation_context: actor_event.mutation_context,
          mutation_event: mutation_event,
          quarantine?: false
        )

      reactor_opts =
        if actor_event.semantic_action,
          do: Keyword.put(reactor_opts, :semantic_action, actor_event.semantic_action),
          else: reactor_opts

      ReactorHelpers.process_with_reactor(
        PaymentReactor,
        tenant,
        params,
        "inbound.payment",
        reactor_opts
      )
    end
  end

  defp payment_application_opts(actor_event, params, opts) do
    # User/API commands own both the Payment and its invoice applications. A
    # caller must not silently omit settlement merely by leaving out an option.
    # Context-free connector ingestion does not pass through this boundary.
    if actor_event.route_action in [
         :create,
         :update,
         :apply,
         :complete,
         :void,
         :delete,
         :bulk_assign_deposit_account
       ] do
      companion =
        PaymentApplication.new(
          actor_event.mutation_context,
          actor_event.route_action,
          actor_event.command_action,
          params,
          opts
        )

      {:ok,
       opts
       |> Keyword.delete(:atomic_payment_application?)
       |> Keyword.delete(:payment_application_fault)
       |> Keyword.put(:atomic_companion, companion)
       |> Keyword.put(:atomic_companion_evidence, companion.source_evidence)}
    else
      {:ok, opts}
    end
  end

  defp provenance_event_context(context, params, event_key, target_document_id) do
    ResourcePropagation.event_context(:payment, context, params, event_key,
      target_document_id: target_document_id
    )
  rescue
    Ecto.MultipleResultsError -> {:error, :resource_update_target_ambiguous}
    ArgumentError -> {:error, :resource_update_target_ambiguous}
  end

  defp action_payload(%MutationContext{} = context, payment, action, event_key) do
    case ResourcePropagation.accepted_actor_mutation(
           PaymentSpec,
           payment.tenant_id,
           context,
           event_key
         ) do
      {_group, mutation} -> action_payload_from_mutation(mutation, payment, action)
      nil -> build_action_payload(context.tenant_id, payment, action)
    end
  end

  defp action_payload_from_mutation(
         %CanonicalMutation{
           document_id: document_id,
           command: %{
             "semantic_action" => semantic_action,
             "input_payload" => payload
           }
         } = mutation,
         %Payment{id: document_id, source_id: source_id},
         action
       ) do
    if semantic_action == Atom.to_string(action) do
      {:ok,
       payload
       |> Map.put("payment_id", source_id)
       |> Map.put("source_id", source_id),
       %{
         version_id: mutation.expected_base_version_id,
         content_hash: mutation.expected_base_content_hash,
         retry?: true
       }}
    else
      {:error, :resource_update_target_mismatch}
    end
  end

  defp action_payload_from_mutation(
         %CanonicalMutation{},
         %Payment{},
         _action
       ),
       do: {:error, :resource_update_target_mismatch}

  defp build_action_payload(tenant_id, payment, action)
       when action in [:complete, :void, :delete] do
    locator = payment_locator(payment)

    with {:ok, %{version: head}} <-
           StoredIntegrity.current_head(
             tenant_id,
             payment.id,
             [@document_type, @legacy_document_type]
           ),
         ^locator <- payment_locator(head.payload),
         :ok <- validate_action_state(action, Map.get(head.payload, "status")) do
      payload =
        head.payload
        |> Map.put("payment_id", payment.source_id)
        |> Map.put("source_id", payment.source_id)
        |> Map.put("source_system", payment.source_system)
        |> Map.put("connection_id", payment.connection_id)
        |> action_effect(action)

      {:ok, payload, base_reference(head)}
    else
      {:error, :stored_history_missing} -> {:error, :resource_head_missing}
      {:error, :payment_action_state_invalid} = error -> error
      {:error, _integrity_reason} -> {:error, :resource_head_integrity_invalid}
      _locator_mismatch -> {:error, :resource_update_target_mismatch}
    end
  end

  defp action_effect(payload, :complete), do: Map.put(payload, "status", "completed")

  defp action_effect(payload, action) when action in [:void, :delete] do
    metadata =
      payload
      |> Map.get("metadata", %{})
      |> Map.put("allocations", %{})

    payload
    |> Map.put("status", "void")
    |> Map.put("allocations", [])
    |> Map.put("metadata", metadata)
    |> Map.delete("invoice_id")
  end

  defp validate_action_state(:complete, status)
       when status in ["failed", :failed, "void", :void, "refunded", :refunded],
       do: {:error, :payment_action_state_invalid}

  defp validate_action_state(action, status)
       when action in [:void, :delete] and status in ["void", :void],
       do: {:error, :payment_action_state_invalid}

  defp validate_action_state(action, _status) when action in [:complete, :void, :delete],
    do: :ok

  defp actor_command_target(:create, provenance) do
    if Keyword.has_key?(provenance, :target_document_id) do
      {:error, :payment_create_target_not_allowed}
    else
      {:ok, :create, nil}
    end
  end

  defp actor_command_target(:update, provenance) do
    case Keyword.fetch(provenance, :target_document_id) do
      {:ok, target_document_id} when is_binary(target_document_id) and target_document_id != "" ->
        {:ok, :update, target_document_id}

      _missing_or_invalid ->
        {:error, :payment_update_target_required}
    end
  end

  defp actor_command_target(:apply, provenance) do
    case Keyword.get(provenance, :target_document_id) do
      nil ->
        {:ok, :create, nil}

      target_document_id when is_binary(target_document_id) and target_document_id != "" ->
        {:ok, :update, target_document_id}

      _invalid ->
        {:error, :payment_apply_target_invalid}
    end
  end

  defp actor_command_target(_action, _provenance),
    do: {:error, :payment_action_identity_mismatch}

  defp put_source_identity(params, :create, surface, command_key) do
    source_id =
      Map.get(params, "payment_id") || Map.get(params, "source_id") ||
        PaymentCommandIdentity.generated_source_id(surface, command_key)

    params
    |> Map.put("payment_id", source_id)
    |> Map.put("source_id", source_id)
    |> Map.put("source_system", Atom.to_string(surface))
  end

  defp put_source_identity(params, :update, _surface, _command_key), do: params

  defp put_connection_identity(params, :create, :mcp, tenant) do
    Map.put(params, "connection_id", ConnectionDefaults.ensure_api_connection_id!(tenant))
  end

  defp put_connection_identity(params, :create, _surface, tenant) do
    case Map.get(params, "connection_id") do
      connection_id when is_binary(connection_id) and connection_id != "" ->
        params

      _missing ->
        Map.put(params, "connection_id", ConnectionDefaults.ensure_api_connection_id!(tenant))
    end
  end

  defp put_connection_identity(params, :update, _surface, _tenant), do: params

  defp payment_locator(%Payment{} = payment) do
    %{
      "connection_id" => payment.connection_id,
      "source_id" => payment.source_id,
      "source_system" => payment.source_system
    }
  end

  defp payment_locator(payload) when is_map(payload) do
    payload
    |> PaymentCodec.normalize_payload()
    |> PaymentCodec.target_locator!()
  rescue
    ArgumentError -> :invalid
  end

  defp base_reference(version) do
    %{
      version_id: version.id,
      content_hash: StoredIntegrity.content_hash(version),
      retry?: false
    }
  end

  defp validate_binding_base(nil, _base), do: :ok
  defp validate_binding_base(%{retry?: true}, _base), do: :ok

  defp validate_binding_base(expected, base) do
    if expected.version_id == base.id and
         expected.content_hash == PaymentCodec.content_hash(base) do
      :ok
    else
      {:error, :stale_expected_base}
    end
  end

  defp validate_event_base(nil, _event), do: :ok

  defp validate_event_base(expected, event),
    do: MutationEventContext.validate_base(expected, event)

  defp put_accepted_occurred_at(params, %{__struct__: struct, accepted_at: accepted_at})
       when struct in [MutationContext, MutationEventContext] do
    if Map.has_key?(params, "occurred_at") or Map.has_key?(params, :occurred_at) do
      params
    else
      Map.put(params, "occurred_at", accepted_at)
    end
  end

  defp put_accepted_occurred_at(params, _legacy_or_untrusted), do: params
end

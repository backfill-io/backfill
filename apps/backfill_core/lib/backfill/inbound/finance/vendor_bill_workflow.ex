# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.VendorBillWorkflow do
  @moduledoc """
  Canonical vendor_bill ingestion workflow.
  """
  import Ecto.Query

  alias Backfill.Domains.Procurement
  alias Backfill.Inbound.Finance.{VendorBillReactor, ReactorHelpers}
  alias Backfill.Platform.ConnectionDefaults

  alias Backfill.Provenance.{
    Digest,
    DocumentTypeTransition,
    MutationContext,
    MutationEventContext,
    RecurringVendorBillOccurrence,
    ResourcePropagation,
    StoredIntegrity
  }

  alias Backfill.Provenance.Codecs.VendorBill, as: VendorBillCodec
  alias Backfill.Provenance.ResourceWriter
  alias Backfill.Provenance.Specs.VendorBill, as: VendorBillSpec
  alias Backfill.Repo
  alias Backfill.Resources.{CanonicalMutation, LedgerMutationGroup}
  alias Backfill.Resources.Finance.VendorBill
  alias Backfill.TenantContext

  @document_type VendorBillSpec.document_type()
  @semantic_actions [:submit, :approve, :reject, :void, :delete]

  @doc "Instantiates one scheduler-authenticated recurring VendorBill occurrence."
  def process_recurring_occurrence(tenant, args, opts \\ [])

  def process_recurring_occurrence(%{id: tenant_id} = tenant, args, opts)
      when is_binary(tenant_id) and is_map(args) and is_list(opts) do
    with [] <- Keyword.keys(opts) -- [:policy_enqueue_fun],
         {:ok, prepared} <- RecurringVendorBillOccurrence.prepare(tenant, args) do
      ReactorHelpers.process_with_reactor(
        VendorBillReactor,
        tenant,
        prepared.payload,
        "inbound.vendor_bill",
        [
          atomic_companion: prepared.atomic_companion,
          command_action: :create,
          default_connection?: false,
          finalize_mutation_group?: true,
          mutation_context: prepared.mutation_context,
          mutation_event: prepared.mutation_event,
          quarantine?: false,
          reactor_async?: false,
          source_evidence: prepared.source_evidence,
          workflow_tracking?: false
        ] ++ opts
      )
    else
      [_unsupported | _] -> {:error, :recurring_vendor_bill_options_invalid}
      {:error, _reason} = error -> error
    end
  end

  def process_recurring_occurrence(_tenant, _args, _opts),
    do: {:error, :recurring_vendor_bill_occurrence_identity_required}

  def process(tenant, input, opts \\ [])

  def process(tenant, %VendorBill{} = vendor_bill, opts) do
    provenance = Keyword.get(opts, :actor_provenance)
    action = if is_list(provenance), do: Keyword.get(provenance, :action)

    case action do
      :post ->
        post_actor_command(tenant, vendor_bill, opts)

      action when action in @semantic_actions ->
        perform_actor_action(tenant, vendor_bill, action, opts)

      _missing_or_invalid ->
        {:error, :vendor_bill_actor_provenance_required}
    end
  end

  def process(tenant, params, opts) do
    case Keyword.pop(opts, :actor_provenance) do
      {nil, opts} ->
        ReactorHelpers.process_with_reactor(
          VendorBillReactor,
          tenant,
          params,
          "inbound.vendor_bill",
          opts
        )

      {actor_provenance, opts} ->
        process_actor_command(tenant, params, actor_provenance, opts)
    end
  end

  def update(vendor_bill, attrs, opts \\ []) do
    ReactorHelpers.update_document(vendor_bill, attrs, @document_type, opts)
  end

  @doc "Returns an accepted update's original input for stable partial-request defaults."
  def retry_update_payload(tenant, %VendorBill{} = vendor_bill, opts) do
    with true <- vendor_bill.tenant_id == tenant.id,
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:ok, surface} <- Keyword.fetch(provenance, :surface),
         {:ok, :update} <- Keyword.fetch(provenance, :action),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, context} <-
           ResourcePropagation.actor_context(
             :vendor_bill,
             Keyword.get(opts, :actor),
             surface,
             :update,
             command_key,
             provenance
           ),
         true <- context.tenant_id == tenant.id do
      Repo.with_tenant(tenant.id, fn ->
        accepted_update_payload(find_action_mutation(context, command_key), vendor_bill.id)
      end)
    else
      false -> {:error, :tenant_mismatch}
      :error -> {:error, :vendor_bill_actor_provenance_required}
      {:ok, _wrong_action} -> {:error, :vendor_bill_action_identity_mismatch}
      {:error, _reason} = error -> error
    end
  end

  defp accepted_update_payload(nil, _document_id), do: {:ok, nil}

  defp accepted_update_payload(
         %CanonicalMutation{document_id: document_id, command: command},
         document_id
       ) do
    case command do
      %{"input_payload" => payload} when not is_map_key(command, "semantic_action") ->
        {:ok, payload}

      _other ->
        {:error, :vendor_bill_action_identity_mismatch}
    end
  end

  defp accepted_update_payload(_mutation, _document_id),
    do: {:error, :resource_update_target_mismatch}

  def submit(vendor_bill, opts \\ []) do
    ReactorHelpers.mutate_and_version(
      vendor_bill,
      %{},
      :submit_for_approval,
      @document_type,
      opts
    )
  end

  def approve(vendor_bill, opts \\ []) do
    attrs = %{approved_by: ReactorHelpers.approval_actor_label(opts)}
    ReactorHelpers.mutate_document(vendor_bill, attrs, :approve, opts)
  end

  def reject(vendor_bill, opts \\ []) do
    ReactorHelpers.mutate_and_version(vendor_bill, %{}, :reject, @document_type, opts)
  end

  def void(vendor_bill, opts \\ []) do
    ReactorHelpers.mutate_document(vendor_bill, %{}, :void, opts)
  end

  def delete(vendor_bill, opts \\ []) do
    ReactorHelpers.delete_or_void_document(vendor_bill, @document_type, opts)
  end

  defp perform_actor_action(tenant, %VendorBill{} = vendor_bill, action, opts)
       when action in @semantic_actions do
    target_document_id = vendor_bill.id

    with {:provenance_context_conflict, false} <-
           {:provenance_context_conflict,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:tenant_match, true} <- {:tenant_match, vendor_bill.tenant_id == tenant.id},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         ^action <- Keyword.get(provenance, :action),
         ^target_document_id <- Keyword.get(provenance, :target_document_id),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, route_action, mutation_context} <-
           action_context(opts, provenance, action, command_key),
         event_key = Keyword.get(provenance, :event_idempotency_key, command_key),
         {:ok, payload, accepted_base} <-
           action_payload(mutation_context, vendor_bill, action, route_action, event_key),
         actor_event =
           actor_event(
             route_action,
             action,
             command_key,
             event_key,
             vendor_bill.id,
             mutation_context,
             accepted_base
           ),
         {:ok, result} <-
           bind_and_run_actor_event(tenant, payload, actor_event, opts),
         {:ok, updated} <-
           Procurement.get_canonical_vendor_bill(result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok, updated}
    else
      {:provenance_context_conflict, true} ->
        {:error, :vendor_bill_provenance_context_conflict}

      {:tenant_match, false} ->
        {:error, :tenant_mismatch}

      :error ->
        {:error, :vendor_bill_actor_provenance_required}

      {:error, _reason} = error ->
        error

      _identity_mismatch ->
        {:error, :vendor_bill_action_identity_mismatch}
    end
  end

  defp perform_actor_action(_tenant, _vendor_bill, _action, _opts),
    do: {:error, :vendor_bill_action_invalid}

  defp post_actor_command(tenant, %VendorBill{} = vendor_bill, opts) do
    target_document_id = vendor_bill.id

    with {:provenance_context_conflict, false} <-
           {:provenance_context_conflict,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:tenant_match, true} <- {:tenant_match, vendor_bill.tenant_id == tenant.id},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         :post <- Keyword.get(provenance, :action),
         ^target_document_id <- Keyword.get(provenance, :target_document_id),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, route_action, mutation_context} <-
           action_context(opts, provenance, :submit, command_key),
         {:route_action, :post} <- {:route_action, route_action} do
      run_post_command(tenant, vendor_bill, mutation_context, command_key, opts)
    else
      {:provenance_context_conflict, true} ->
        {:error, :vendor_bill_provenance_context_conflict}

      {:tenant_match, false} ->
        {:error, :tenant_mismatch}

      {:route_action, _action} ->
        {:error, :vendor_bill_action_identity_mismatch}

      :error ->
        {:error, :vendor_bill_actor_provenance_required}

      {:error, _reason} = error ->
        error

      _identity_mismatch ->
        {:error, :vendor_bill_action_identity_mismatch}
    end
  end

  defp prepare_action_event(
         mutation_context,
         vendor_bill,
         action,
         route_action,
         command_key,
         event_key
       ) do
    with {:ok, payload, accepted_base} <-
           action_payload(
             mutation_context,
             vendor_bill,
             action,
             route_action,
             event_key
           ) do
      {:ok, payload,
       actor_event(
         route_action,
         action,
         command_key,
         event_key,
         vendor_bill.id,
         mutation_context,
         accepted_base
       )}
    end
  end

  defp run_post_command(tenant, vendor_bill, mutation_context, command_key, opts) do
    submit_key = command_key <> ":submit"

    submit_result =
      with {:ok, payload, actor_event} <-
             prepare_action_event(
               mutation_context,
               vendor_bill,
               :submit,
               :post,
               command_key,
               submit_key
             ) do
        bind_and_run_actor_event(
          tenant,
          payload,
          actor_event,
          Keyword.put(opts, :finalize_mutation_group?, false)
        )
      end

    case submit_result do
      {:ok, submitted_result} ->
        run_post_approval(
          tenant,
          submitted_result.document_id,
          mutation_context,
          command_key,
          opts
        )

      {:error, reason} ->
        finalize_command_error(mutation_context, :failed, reason)
    end
  end

  defp run_post_approval(
         tenant,
         document_id,
         mutation_context,
         command_key,
         opts
       ) do
    actor = Keyword.get(opts, :actor)
    approve_key = command_key <> ":approve"

    approve_result =
      with {:ok, submitted} <-
             Procurement.get_canonical_vendor_bill(document_id,
               tenant: tenant.id,
               actor: actor
             ),
           {:ok, payload, actor_event} <-
             prepare_action_event(
               mutation_context,
               submitted,
               :approve,
               :post,
               command_key,
               approve_key
             ),
           {:ok, approved_result} <-
             bind_and_run_actor_event(
               tenant,
               payload,
               actor_event,
               Keyword.put(opts, :finalize_mutation_group?, false)
             ),
           {:ok, approved} <-
             Procurement.get_canonical_vendor_bill(approved_result.document_id,
               tenant: tenant.id,
               actor: actor
             ),
           {:ok, _group} <- VendorBillSpec.writer().finalize_group(mutation_context, :committed) do
        {:ok, approved}
      end

    case approve_result do
      {:ok, _approved} = result ->
        result

      {:error, reason} ->
        finalize_command_error(mutation_context, :partial, reason)
    end
  end

  defp finalize_command_error(context, status, reason) do
    case VendorBillSpec.writer().finalize_group(context, status) do
      {:ok, group} -> {:error, {:vendor_bill_post_command_terminal, group.status, reason}}
      {:error, :mutation_group_not_found} -> {:error, reason}
      {:error, :mutation_group_status_conflict} -> {:error, reason}
      {:error, finalize_reason} -> {:error, finalize_reason}
    end
  end

  defp process_actor_command(tenant, params, actor_provenance, opts)
       when is_list(actor_provenance) and is_map(params) do
    with false <-
           Keyword.has_key?(opts, :mutation_context) or Keyword.has_key?(opts, :mutation_event),
         {:ok, surface} <- Keyword.fetch(actor_provenance, :surface),
         {:ok, action} <- Keyword.fetch(actor_provenance, :action),
         {:ok, command_key} <- Keyword.fetch(actor_provenance, :idempotency_key),
         {:ok, target_document_id} <- update_target(action, actor_provenance),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :vendor_bill,
             Keyword.get(opts, :actor),
             surface,
             action,
             command_key,
             actor_provenance
           ) do
      params =
        params
        |> put_source_identity(action, surface, command_key)
        |> force_create_lifecycle(action)
        |> put_connection_identity(action, surface, tenant)

      process_actor_event(
        tenant,
        params,
        action,
        command_key,
        target_document_id,
        mutation_context,
        opts
      )
    else
      true -> {:error, :vendor_bill_provenance_context_conflict}
      :error -> {:error, :vendor_bill_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  defp process_actor_command(_tenant, _params, _actor_provenance, _opts),
    do: {:error, :vendor_bill_actor_provenance_required}

  defp process_actor_event(
         tenant,
         params,
         :create,
         command_key,
         nil,
         mutation_context,
         opts
       ) do
    actor_event =
      actor_event(:create, nil, command_key, command_key, nil, mutation_context, nil)

    case provenance_event_context(mutation_context, params, command_key, nil) do
      {:ok, %MutationEventContext{expected_base_version_id: nil} = mutation_event} ->
        run_actor_event_with_context(tenant, params, actor_event, mutation_event, opts)

      {:ok, %MutationEventContext{}} ->
        {:error, :vendor_bill_create_locator_conflict}

      {:error, {:resource_document_type_transition_required, _legacy_type, @document_type}} ->
        {:error, :vendor_bill_create_locator_conflict}

      {:error, _reason} = error ->
        error
    end
  end

  defp process_actor_event(
         tenant,
         params,
         :update,
         command_key,
         target_document_id,
         mutation_context,
         opts
       ) do
    actor_event =
      actor_event(
        :update,
        nil,
        command_key,
        command_key,
        target_document_id,
        mutation_context,
        nil
      )

    bind_and_run_actor_event(tenant, params, actor_event, opts)
  end

  defp bind_and_run_actor_event(tenant, params, actor_event, opts) do
    case ResourcePropagation.bind_update_target(
           :vendor_bill,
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
           :vendor_bill,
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
           ),
         :ok <- validate_event_base(actor_event.accepted_base, mutation_event) do
      run_actor_event_with_context(tenant, params, actor_event, mutation_event, opts)
    end
  end

  defp run_actor_event_with_context(tenant, params, actor_event, mutation_event, opts) do
    ReactorHelpers.process_with_reactor(
      VendorBillReactor,
      tenant,
      params,
      "inbound.vendor_bill",
      opts
      |> Keyword.merge(
        command_action: actor_event.command_action,
        default_connection?: false,
        mutation_context: actor_event.mutation_context,
        mutation_event: mutation_event,
        quarantine?: false
      )
      |> maybe_put_semantic_action(actor_event.semantic_action)
    )
  end

  defp provenance_event_context(context, params, event_key, target_document_id) do
    ResourcePropagation.event_context(:vendor_bill, context, params, event_key,
      target_document_id: target_document_id
    )
  rescue
    Ecto.MultipleResultsError -> {:error, :resource_update_target_ambiguous}
  end

  defp actor_event(
         command_action,
         semantic_action,
         command_key,
         event_key,
         target_document_id,
         mutation_context,
         accepted_base
       ) do
    %{
      command_action: command_action,
      semantic_action: semantic_action,
      command_key: command_key,
      event_key: event_key,
      target_document_id: target_document_id,
      mutation_context: mutation_context,
      accepted_base: accepted_base
    }
  end

  defp action_context(opts, provenance, semantic_action, command_key) do
    with {:ok, surface} <- Keyword.fetch(provenance, :surface),
         {:ok, route_action} <- Keyword.fetch(provenance, :action),
         :ok <- validate_route_action(route_action, semantic_action),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :vendor_bill,
             Keyword.get(opts, :actor),
             surface,
             route_action,
             command_key,
             provenance
           ) do
      {:ok, route_action, mutation_context}
    else
      :error -> {:error, :vendor_bill_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  defp validate_route_action(action, action), do: :ok
  defp validate_route_action(:post, action) when action in [:submit, :approve], do: :ok

  defp validate_route_action(_route_action, _semantic_action),
    do: {:error, :vendor_bill_action_identity_mismatch}

  defp action_payload(
         %MutationContext{} = context,
         vendor_bill,
         action,
         route_action,
         event_key
       ) do
    TenantContext.with(context.tenant_id, fn ->
      Repo.with_tenant(context.tenant_id, fn ->
        do_action_payload(context, vendor_bill, action, route_action, event_key)
      end)
    end)
  end

  defp do_action_payload(context, vendor_bill, action, route_action, event_key) do
    mutation = find_action_mutation(context, event_key)
    action_name = Atom.to_string(action)

    case mutation do
      %CanonicalMutation{
        document_id: document_id,
        command: %{
          "semantic_action" => stored_action,
          "input_payload" => payload
        }
      }
      when document_id == vendor_bill.id and stored_action == action_name ->
        {:ok, Map.put(payload, "bill_id", vendor_bill.source_id),
         %{
           version_id: mutation.expected_base_version_id,
           content_hash: mutation.expected_base_content_hash,
           retry?: true
         }}

      %CanonicalMutation{document_id: document_id} when document_id != vendor_bill.id ->
        {:error, :resource_update_target_mismatch}

      %CanonicalMutation{} ->
        {:error, :vendor_bill_action_identity_mismatch}

      nil ->
        build_action_payload(context.tenant_id, vendor_bill, action, route_action)
    end
  end

  defp find_action_mutation(context, event_key) do
    event_scope = "#{context.idempotency_scope}:vendor_bill"
    {_scope, event_key_hash} = Digest.idempotency(event_scope, event_key)
    group = find_actor_group(context)

    if group do
      CanonicalMutation
      |> where(
        [mutation],
        mutation.tenant_id == ^context.tenant_id and
          mutation.mutation_group_id == ^group.id and
          mutation.event_idempotency_scope == ^event_scope and
          mutation.event_idempotency_key_hash == ^event_key_hash
      )
      |> Repo.one()
    end
  end

  defp find_actor_group(context) do
    group_attrs = MutationContext.to_group_attributes(context)

    LedgerMutationGroup
    |> where(
      [group],
      group.tenant_id == ^context.tenant_id and
        group.idempotency_scope == ^group_attrs.idempotency_scope and
        group.idempotency_key_hash == ^group_attrs.idempotency_key_hash
    )
    |> Repo.one()
  end

  defp build_action_payload(tenant_id, vendor_bill, action, route_action) do
    locator = %{
      "connection_id" => vendor_bill.connection_id,
      "source_id" => vendor_bill.source_id,
      "source_system" => vendor_bill.source_system
    }

    with {:ok, %{version: head}} <-
           StoredIntegrity.current_head(
             tenant_id,
             vendor_bill.id,
             ["finance.vendor_bill", "vendor_bill"]
           ),
         {:ok, head_locator} <- vendor_bill_target_locator(head.payload),
         ^locator <- head_locator,
         :ok <- validate_action_state(head.payload, action, route_action) do
      payload =
        head.payload
        |> Map.put("bill_id", vendor_bill.source_id)
        |> Map.put("source_id", vendor_bill.source_id)
        |> Map.put("source_system", vendor_bill.source_system)
        |> Map.put("connection_id", vendor_bill.connection_id)
        |> apply_action(action)

      {:ok, payload, base_reference(head)}
    else
      {:error, :stored_history_missing} -> {:error, :resource_head_missing}
      {:error, :vendor_bill_action_state_invalid} = error -> error
      {:error, :resource_update_target_mismatch} = error -> error
      {:error, _integrity_reason} -> {:error, :resource_head_integrity_invalid}
      _locator_mismatch -> {:error, :resource_update_target_mismatch}
    end
  end

  defp vendor_bill_target_locator(payload) do
    {:ok, payload |> VendorBillCodec.normalize_payload() |> VendorBillCodec.target_locator!()}
  rescue
    ArgumentError -> {:error, :resource_update_target_mismatch}
  end

  defp validate_action_state(payload, action, route_action) do
    status = Map.get(payload, "approval_status") || Map.get(payload, "status")
    validate_action_status(status, action, route_action)
  end

  # These preflight rules mirror the VendorBill Ash action guards. The Ash
  # actions remain the final transactional authority.
  defp validate_action_status(status, :submit, _route_action)
       when status in ["draft", :draft],
       do: :ok

  defp validate_action_status(status, :approve, _route_action)
       when status in ["draft", :draft, "pending_approval", :pending_approval],
       do: :ok

  defp validate_action_status(status, :reject, _route_action)
       when status in ["pending_approval", :pending_approval],
       do: :ok

  defp validate_action_status(status, action, _route_action)
       when status in [
              "draft",
              :draft,
              "pending_approval",
              :pending_approval,
              "approved",
              :approved,
              "rejected",
              :rejected
            ] and
              action in [:void, :delete],
       do: :ok

  defp validate_action_status(_status, _action, _route_action),
    do: {:error, :vendor_bill_action_state_invalid}

  defp apply_action(payload, :submit) do
    payload
    |> Map.put("approval_status", "pending_approval")
    |> Map.put("status", "pending_approval")
  end

  defp apply_action(payload, :approve) do
    payload
    |> Map.put("approval_status", "approved")
    |> Map.put("status", "approved")
  end

  defp apply_action(payload, :reject) do
    payload
    |> Map.put("approval_status", "rejected")
    |> Map.put("status", "rejected")
  end

  defp apply_action(payload, action) when action in [:void, :delete] do
    payload
    |> Map.put("approval_status", "void")
    |> Map.put("status", "void")
  end

  defp base_reference(version) do
    # Legacy payloads can omit codec defaults. Bind to the exact stored history,
    # using the same hash as the structural document-type transition.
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
         expected.content_hash == StoredIntegrity.content_hash(base) do
      :ok
    else
      {:error, :stale_expected_base}
    end
  end

  defp validate_event_base(nil, _event), do: :ok

  defp validate_event_base(expected, event),
    do: MutationEventContext.validate_base(expected, event)

  defp maybe_put_semantic_action(opts, nil), do: opts
  defp maybe_put_semantic_action(opts, action), do: Keyword.put(opts, :semantic_action, action)

  defp update_target(:create, actor_provenance) do
    if Keyword.has_key?(actor_provenance, :target_document_id) do
      {:error, :vendor_bill_create_target_not_allowed}
    else
      {:ok, nil}
    end
  end

  defp update_target(:update, actor_provenance) do
    case Keyword.fetch(actor_provenance, :target_document_id) do
      {:ok, target_document_id} when is_binary(target_document_id) and target_document_id != "" ->
        {:ok, target_document_id}

      _missing_or_invalid ->
        {:error, :vendor_bill_update_target_required}
    end
  end

  defp update_target(_action, _actor_provenance),
    do: {:error, :vendor_bill_actor_provenance_required}

  defp put_connection_identity(params, :create, surface, tenant)
       when surface in [:api, :mcp, :ui] do
    Map.put(params, "connection_id", ConnectionDefaults.ensure_api_connection_id!(tenant))
  end

  defp put_connection_identity(params, _action, _surface, _tenant), do: params

  defp put_source_identity(params, :create, surface, command_key) do
    {_scope, source_digest} =
      Digest.idempotency("vendor_bill-generated-source:#{surface}", command_key)

    source_id = "#{surface}-#{source_digest}"

    params
    |> Map.put("bill_id", source_id)
    |> Map.put("source_id", source_id)
    |> Map.put("source_system", Atom.to_string(surface))
  end

  defp put_source_identity(params, :update, _surface, _command_key), do: params

  defp force_create_lifecycle(params, :create) do
    params
    |> Map.put("approval_status", "draft")
    |> Map.put("status", "draft")
  end

  defp force_create_lifecycle(params, _action), do: params
end

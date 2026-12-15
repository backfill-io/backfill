# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.VendorCreditWorkflow do
  @moduledoc """
  Canonical vendor credit ingestion workflow.
  """

  alias Backfill.Domains.Procurement
  alias Backfill.Finance.CreditBalance
  alias Backfill.Inbound.Finance.{ReactorHelpers, VendorCreditReactor}
  alias Backfill.Inbound.Finance.VendorCreditWorkflow.CreditApplications
  alias Backfill.Inbound.Finance.VendorCreditWorkflow.UpdatePayload
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Provenance.BulkResult

  alias Backfill.Provenance.{
    Digest,
    DocumentTypeTransition,
    MutationEventContext,
    ResourcePropagation,
    StoredIntegrity
  }

  alias Backfill.Provenance.ResourceWriter
  alias Backfill.Provenance.Specs.VendorCredit, as: VendorCreditSpec
  alias Backfill.Resources.CanonicalMutation
  alias Backfill.Resources.Finance.VendorCredit

  @document_type VendorCreditSpec.document_type()

  @doc """
  Processes one VendorCredit payload through its reactor.

  Actor commands use `:actor_provenance`. An authenticated UI create can also
  supply the selected VendorBill as `:apply_to_bill` to settle it atomically.
  A payload's `bill_id` alone never authorizes a settlement.

  Trusted system hosts pass the normal shared-writer options unchanged, including the complete
  `:mutation_context`/`:mutation_event` pair, `:source_evidence`,
  `:atomic_companion`, finalization, quarantine, async/tracking, and optional
  `:policy_enqueue_fun` controls. System authority comes from the mutation
  context and event authenticated by the caller.
  """
  def process(tenant, params, opts \\ []) do
    {provenance, opts} = Keyword.pop(opts, :actor_provenance)

    cond do
      not is_nil(provenance) ->
        process_actor_command(tenant, params, provenance, opts)

      Keyword.has_key?(opts, :apply_to_bill) ->
        {:error, :vendor_credit_actor_provenance_required}

      true ->
        ReactorHelpers.process_with_reactor(
          VendorCreditReactor,
          tenant,
          params,
          "inbound.vendor_credit",
          opts
        )
    end
  end

  def update(vendor_credit, attrs, opts \\ []) do
    ReactorHelpers.update_document(vendor_credit, attrs, @document_type, opts)
  end

  def submit(vendor_credit, opts \\ []) do
    ReactorHelpers.mutate_and_version(
      vendor_credit,
      %{},
      :submit_for_approval,
      @document_type,
      opts
    )
  end

  def approve(vendor_credit, opts \\ []) do
    attrs = %{approved_by: ReactorHelpers.approval_actor_label(opts)}
    ReactorHelpers.mutate_document(vendor_credit, attrs, :approve, opts)
  end

  def reject(vendor_credit, opts \\ []) do
    ReactorHelpers.mutate_and_version(vendor_credit, %{}, :reject, @document_type, opts)
  end

  def void(vendor_credit, opts \\ []) do
    ReactorHelpers.mutate_document(vendor_credit, %{}, :void, opts)
  end

  def delete(vendor_credit, opts \\ []) do
    ReactorHelpers.delete_or_void_document(vendor_credit, @document_type, opts)
  end

  @doc "Runs one authenticated semantic VendorCredit action through the atomic writer."
  def perform_action(tenant, vendor_credit, action, opts \\ [])

  def perform_action(tenant, %VendorCredit{} = vendor_credit, action, opts)
      when action in [:submit, :approve, :reject, :void, :delete] and is_list(opts) do
    target_document_id = vendor_credit.id

    with {:context, false} <-
           {:context,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:tenant, true} <- {:tenant, vendor_credit.tenant_id == tenant.id},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, route_action, mutation_context} <-
           action_context(opts, provenance, action, command_key),
         ^target_document_id <- Keyword.get(provenance, :target_document_id),
         event_key = Keyword.get(provenance, :event_idempotency_key, command_key),
         {:ok, authorized} <- authorized_vendor_credit(tenant, vendor_credit, opts),
         {:ok, payload, actor_event} <-
           prepare_action_event(
             mutation_context,
             authorized,
             action,
             route_action,
             command_key,
             event_key
           ),
         {:ok, event_opts} <-
           CreditApplications.lifecycle_application_opts(
             tenant,
             authorized,
             action,
             route_action,
             event_key,
             payload,
             mutation_context,
             opts
           ),
         {:ok, result} <- bind_and_run_actor_event(tenant, payload, actor_event, event_opts),
         {:ok, updated} <-
           Procurement.get_canonical_vendor_credit(result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok, updated}
    else
      {:context, true} -> {:error, :vendor_credit_provenance_context_conflict}
      {:tenant, false} -> {:error, :tenant_mismatch}
      nil -> {:error, :vendor_credit_action_identity_mismatch}
      :error -> {:error, :vendor_credit_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :vendor_credit_action_identity_mismatch}
    end
  end

  def perform_action(_tenant, _vendor_credit, _action, _opts),
    do: {:error, :vendor_credit_action_invalid}

  @doc "Deterministically submits then approves one VendorCredit in one authenticated group."
  def post(tenant, vendor_credit, opts \\ [])

  def post(tenant, %VendorCredit{} = vendor_credit, opts) when is_list(opts) do
    target_document_id = vendor_credit.id

    with {:tenant, true} <- {:tenant, vendor_credit.tenant_id == tenant.id},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, :post, mutation_context} <-
           action_context(opts, provenance, :submit, command_key),
         ^target_document_id <- Keyword.get(provenance, :target_document_id) do
      run_post_command(tenant, vendor_credit, mutation_context, command_key, opts)
    else
      {:tenant, false} -> {:error, :tenant_mismatch}
      nil -> {:error, :vendor_credit_action_identity_mismatch}
      :error -> {:error, :vendor_credit_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :vendor_credit_action_identity_mismatch}
    end
  end

  def post(_tenant, _vendor_credit, _opts), do: {:error, :vendor_credit_action_invalid}

  @doc "Runs the authenticated VendorCredit list void command as one mutation group."
  def perform_bulk_action(tenant, vendor_credits, action, opts \\ [])

  def perform_bulk_action(tenant, vendor_credits, :void, opts)
      when is_list(vendor_credits) and is_list(opts) do
    with {:selection, [_ | _] = sorted} <-
           {:selection, Enum.sort_by(vendor_credits, & &1.id)},
         {:duplicates, false} <-
           {:duplicates, length(sorted) != length(Enum.uniq_by(sorted, & &1.id))},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:surface, :ui} <- {:surface, Keyword.get(provenance, :surface)},
         {:route_action, :bulk_void} <-
           {:route_action, Keyword.get(provenance, :action)},
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         target_ids = Enum.map(sorted, & &1.id),
         intent_digest =
           Digest.component("vendor-credit-bulk-command", %{
             "action" => "void",
             "target_ids" => target_ids
           }),
         provenance =
           provenance
           |> Keyword.put(:correlation_id, intent_digest)
           |> Keyword.put(:idempotency_scope, "vendor_credit:ui:bulk"),
         {:ok, :bulk_void, mutation_context} <-
           action_context(opts, provenance, :void, command_key),
         prepared <-
           prepare_bulk_targets(
             tenant,
             sorted,
             command_key,
             mutation_context,
             opts
           ),
         {:ok, _group} <- VendorCreditSpec.writer().begin_group(mutation_context),
         results <- run_bulk_targets(tenant, prepared, opts),
         {:ok, group} <- BulkResult.finalize(VendorCreditSpec.writer(), mutation_context, results) do
      success_count = Enum.count(results, &match?(%{result: {:ok, _}}, &1))
      failure_count = length(results) - success_count

      {:ok,
       %{
         action: :void,
         results: results,
         success_count: success_count,
         failure_count: failure_count,
         group_id: group && group.id,
         group_status: BulkResult.status(success_count, failure_count)
       }}
    else
      {:selection, []} ->
        {:error, :vendor_credit_bulk_selection_required}

      {:duplicates, true} ->
        {:error, :vendor_credit_bulk_selection_duplicate}

      {:surface, _surface} ->
        {:error, :vendor_credit_bulk_surface_invalid}

      {:route_action, _action} ->
        {:error, :vendor_credit_action_identity_mismatch}

      {:error, :group_idempotency_conflict} ->
        {:error, :vendor_credit_bulk_command_identity_mismatch}

      :error ->
        {:error, :vendor_credit_actor_provenance_required}

      {:error, _reason} = error ->
        error
    end
  end

  def perform_bulk_action(_tenant, _vendor_credits, _action, _opts),
    do: {:error, :vendor_credit_bulk_action_invalid}

  @doc "Applies new amounts while retaining the memo's other active VendorBill applications."
  def apply_credit(tenant, vendor_credit, allocations, opts \\ [])

  def apply_credit(tenant, %VendorCredit{} = vendor_credit, allocations, opts)
      when is_map(allocations) and map_size(allocations) > 0 and is_list(opts) do
    perform_application(tenant, vendor_credit, :apply, allocations, opts)
  end

  def apply_credit(_tenant, _vendor_credit, _allocations, _opts),
    do: {:error, :no_allocations}

  @doc "Withdraws one VendorBill application through the reciprocal atomic companion."
  def unapply_credit(tenant, vendor_credit, bill_id, opts \\ [])

  def unapply_credit(tenant, %VendorCredit{} = vendor_credit, bill_id, opts)
      when is_binary(bill_id) and is_list(opts) do
    perform_application(tenant, vendor_credit, :unapply, bill_id, opts)
  end

  def unapply_credit(_tenant, _vendor_credit, _bill_id, _opts),
    do: {:error, :vendor_credit_bill_id_invalid}

  defp perform_application(tenant, vendor_credit, action, change, opts) do
    target_document_id = vendor_credit.id

    with {:context, false} <-
           {:context,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:tenant, true} <- {:tenant, vendor_credit.tenant_id == tenant.id},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         ^action <- Keyword.get(provenance, :action),
         ^target_document_id <- Keyword.get(provenance, :target_document_id),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, normalized_change} <-
           CreditApplications.normalized_application_change(action, change),
         intent_digest =
           Digest.component("vendor-credit-application-command", %{
             "action" => Atom.to_string(action),
             "change" => normalized_change,
             "vendor_credit_id" => vendor_credit.id
           }),
         provenance =
           provenance
           |> Keyword.put(:correlation_id, intent_digest)
           |> Keyword.put_new(:idempotency_scope, "vendor_credit:ui:application"),
         {:ok, ^action, mutation_context} <-
           action_context(opts, provenance, :update_application_balance, command_key),
         {:ok, authorized} <- authorized_vendor_credit(tenant, vendor_credit, opts),
         event_key = Keyword.get(provenance, :event_idempotency_key, command_key),
         {:ok, payload, accepted_base} <-
           action_payload(
             mutation_context,
             authorized,
             :update_application_balance,
             action,
             event_key
           ),
         {:ok, base_applications, desired_applications} <-
           CreditApplications.accepted_application_state(
             mutation_context,
             event_key,
             authorized,
             action,
             normalized_change
           ),
         payload = CreditBalance.apply_allocations(payload, desired_applications),
         actor_event =
           actor_event(
             action,
             :update_application_balance,
             command_key,
             event_key,
             authorized.id,
             mutation_context,
             accepted_base
           ),
         event_opts =
           CreditApplications.vendor_credit_application_opts(
             mutation_context,
             action,
             payload,
             base_applications,
             desired_applications,
             opts
           ),
         {:ok, result} <- bind_and_run_actor_event(tenant, payload, actor_event, event_opts),
         {:ok, updated} <-
           Procurement.get_canonical_vendor_credit(result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok, updated}
    else
      {:context, true} -> {:error, :vendor_credit_provenance_context_conflict}
      {:tenant, false} -> {:error, :tenant_mismatch}
      nil -> {:error, :vendor_credit_action_identity_mismatch}
      :error -> {:error, :vendor_credit_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :vendor_credit_action_identity_mismatch}
    end
  end

  defp authorized_vendor_credit(tenant, vendor_credit, opts) do
    with {:ok, authorized} <-
           Procurement.get_canonical_vendor_credit(vendor_credit.id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ),
         true <-
           UpdatePayload.vendor_credit_locator(vendor_credit) ==
             UpdatePayload.vendor_credit_locator(authorized) do
      {:ok, authorized}
    else
      false -> {:error, :resource_update_target_mismatch}
      {:error, _reason} = error -> error
    end
  end

  defp action_context(opts, provenance, semantic_action, command_key) do
    with {:ok, surface} <- Keyword.fetch(provenance, :surface),
         {:ok, route_action} <- Keyword.fetch(provenance, :action),
         :ok <- validate_route_action(route_action, semantic_action),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :vendor_credit,
             Keyword.get(opts, :actor),
             surface,
             route_action,
             command_key,
             provenance
           ) do
      {:ok, route_action, mutation_context}
    else
      :error -> {:error, :vendor_credit_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  defp validate_route_action(action, action), do: :ok
  defp validate_route_action(:post, action) when action in [:submit, :approve], do: :ok
  defp validate_route_action(:bulk_void, :void), do: :ok

  defp validate_route_action(action, :update_application_balance)
       when action in [:apply, :unapply],
       do: :ok

  defp validate_route_action(_route_action, _semantic_action),
    do: {:error, :vendor_credit_action_identity_mismatch}

  defp prepare_action_event(
         mutation_context,
         vendor_credit,
         action,
         route_action,
         command_key,
         event_key
       ) do
    with {:ok, payload, accepted_base} <-
           action_payload(mutation_context, vendor_credit, action, route_action, event_key) do
      {:ok, payload,
       actor_event(
         route_action,
         action,
         command_key,
         event_key,
         vendor_credit.id,
         mutation_context,
         accepted_base
       )}
    end
  end

  defp actor_event(
         route_action,
         semantic_action,
         command_key,
         event_key,
         target_document_id,
         mutation_context,
         accepted_base
       ) do
    %{
      route_action: route_action,
      command_action: :update,
      semantic_action: semantic_action,
      command_key: command_key,
      event_key: event_key,
      target_document_id: target_document_id,
      mutation_context: mutation_context,
      accepted_base: accepted_base
    }
  end

  defp action_payload(context, vendor_credit, action, _route_action, event_key) do
    with :ok <- validate_stored_semantic_action(context, event_key, vendor_credit.id, action),
         {:ok, payload, accepted_base} <-
           UpdatePayload.accepted_update_payload(
             %{id: context.tenant_id},
             vendor_credit.id,
             %{},
             context,
             event_key
           ) do
      payload =
        if action in [:void, :delete],
          do: CreditBalance.apply_allocations(payload, []),
          else: payload

      {:ok, payload, accepted_base}
    end
  end

  defp validate_stored_semantic_action(context, event_key, document_id, action) do
    case ResourcePropagation.accepted_actor_mutation(
           VendorCreditSpec,
           context.tenant_id,
           context,
           event_key
         ) do
      {_group,
       %CanonicalMutation{
         document_id: ^document_id,
         command: %{"semantic_action" => stored_action}
       }} ->
        if stored_action == Atom.to_string(action),
          do: :ok,
          else: {:error, :vendor_credit_action_identity_mismatch}

      {_group, %CanonicalMutation{document_id: other_id}} when other_id != document_id ->
        {:error, :resource_update_target_mismatch}

      {_group, %CanonicalMutation{}} ->
        {:error, :vendor_credit_action_identity_mismatch}

      nil ->
        :ok
    end
  end

  defp run_post_command(tenant, vendor_credit, mutation_context, command_key, opts) do
    submit_key = command_key <> ":submit"

    submit_result =
      with {:ok, authorized} <- authorized_vendor_credit(tenant, vendor_credit, opts),
           {:ok, payload, actor_event} <-
             prepare_action_event(
               mutation_context,
               authorized,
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

  defp run_post_approval(tenant, document_id, mutation_context, command_key, opts) do
    actor = Keyword.get(opts, :actor)
    approve_key = command_key <> ":approve"

    approve_result =
      with {:ok, submitted} <-
             Procurement.get_canonical_vendor_credit(document_id,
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
             Procurement.get_canonical_vendor_credit(approved_result.document_id,
               tenant: tenant.id,
               actor: actor
             ),
           {:ok, _group} <- VendorCreditSpec.writer().finalize_group(mutation_context, :committed) do
        {:ok, approved}
      end

    case approve_result do
      {:ok, _approved} = result -> result
      {:error, reason} -> finalize_command_error(mutation_context, :partial, reason)
    end
  end

  defp finalize_command_error(context, status, reason) do
    case VendorCreditSpec.writer().finalize_group(context, status) do
      {:ok, group} -> {:error, {:vendor_credit_post_command_terminal, group.status, reason}}
      {:error, :mutation_group_not_found} -> {:error, reason}
      {:error, :mutation_group_status_conflict} -> {:error, reason}
      {:error, finalize_reason} -> {:error, finalize_reason}
    end
  end

  defp prepare_bulk_targets(tenant, vendor_credits, command_key, mutation_context, opts) do
    vendor_credits
    |> Enum.with_index(1)
    |> Enum.map(fn {vendor_credit, target_ordinal} ->
      event_key = "#{command_key}:target:#{target_ordinal}:#{vendor_credit.id}"

      result =
        with {:tenant, true} <- {:tenant, vendor_credit.tenant_id == tenant.id},
             {:ok, authorized} <- authorized_vendor_credit(tenant, vendor_credit, opts),
             {:ok, payload, actor_event} <-
               prepare_action_event(
                 mutation_context,
                 authorized,
                 :void,
                 :bulk_void,
                 command_key,
                 event_key
               ) do
          {:ok, authorized, payload, actor_event}
        else
          {:tenant, false} -> {:error, :tenant_mismatch}
          {:error, _reason} = error -> error
        end

      %{
        target_id: vendor_credit.id,
        target_ordinal: target_ordinal,
        event_key: event_key,
        prepared: result
      }
    end)
  end

  defp run_bulk_targets(tenant, prepared, opts) do
    Enum.map(prepared, fn
      %{
        event_key: event_key,
        prepared: {:ok, vendor_credit, payload, actor_event}
      } = target ->
        result =
          with {:ok, event_opts} <-
                 CreditApplications.lifecycle_application_opts(
                   tenant,
                   vendor_credit,
                   :void,
                   :bulk_void,
                   event_key,
                   payload,
                   actor_event.mutation_context,
                   opts
                 ) do
            bind_and_run_actor_event(
              tenant,
              payload,
              actor_event,
              Keyword.put(event_opts, :finalize_mutation_group?, false)
            )
          end

        target |> Map.delete(:prepared) |> Map.put(:result, result)

      %{prepared: {:error, reason}} = target ->
        target |> Map.delete(:prepared) |> Map.put(:result, {:error, reason})
    end)
  end

  defp process_actor_command(tenant, params, provenance, opts)
       when is_map(params) and is_list(provenance) do
    with {:context, false} <-
           {:context,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:ok, action} <- Keyword.fetch(provenance, :action),
         {:ok, surface} <- Keyword.fetch(provenance, :surface),
         {:ok, target_document_id} <- UpdatePayload.actor_command_target(action, provenance),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, mutation_context} <-
           ResourcePropagation.actor_context(
             :vendor_credit,
             Keyword.get(opts, :actor),
             surface,
             action,
             command_key,
             provenance
           ),
         {:ok, payload, accepted_base} <-
           actor_payload(
             tenant,
             params,
             action,
             surface,
             command_key,
             target_document_id,
             mutation_context
           ),
         :ok <- UpdatePayload.validate_api_vendor_reference(surface, payload),
         actor_event = %{
           route_action: action,
           command_action: action,
           semantic_action: nil,
           command_key: command_key,
           event_key: command_key,
           target_document_id: target_document_id,
           mutation_context: mutation_context,
           accepted_base: accepted_base
         },
         {:ok, payload, opts} <-
           CreditApplications.prepare_create(tenant, actor_event, payload, opts),
         {:ok, result} <- run_actor_event(tenant, payload, actor_event, opts) do
      {:ok, result}
    else
      {:context, true} -> {:error, :vendor_credit_provenance_context_conflict}
      :error -> {:error, :vendor_credit_actor_provenance_required}
      {:error, _reason} = error -> error
      _mismatch -> {:error, :vendor_credit_action_identity_mismatch}
    end
  end

  defp process_actor_command(_tenant, _params, _provenance, _opts),
    do: {:error, :vendor_credit_actor_provenance_required}

  defp actor_payload(
         tenant,
         params,
         :create,
         surface,
         command_key,
         nil,
         _mutation_context
       ) do
    payload =
      params
      |> UpdatePayload.put_source_identity(surface, command_key)
      |> Map.put("connection_id", ConnectionDefaults.ensure_api_connection_id!(tenant))
      |> CreditBalance.open()

    {:ok, payload, nil}
  end

  defp actor_payload(
         tenant,
         params,
         :update,
         _surface,
         command_key,
         target_document_id,
         mutation_context
       ) do
    UpdatePayload.accepted_update_payload(
      tenant,
      target_document_id,
      params,
      mutation_context,
      command_key
    )
  end

  defp run_actor_event(
         tenant,
         payload,
         %{command_action: :create} = actor_event,
         opts
       ) do
    case provenance_event_context(
           actor_event.mutation_context,
           payload,
           actor_event.event_key,
           nil
         ) do
      {:ok, %MutationEventContext{expected_base_version_id: nil} = mutation_event} ->
        run_actor_event_with_context(tenant, payload, actor_event, mutation_event, opts)

      {:ok, %MutationEventContext{}} ->
        {:error, :vendor_credit_create_locator_conflict}

      {:error, {:resource_document_type_transition_required, _legacy_type, @document_type}} ->
        {:error, :vendor_credit_create_locator_conflict}

      {:error, _reason} = error ->
        error
    end
  end

  defp run_actor_event(
         tenant,
         payload,
         %{command_action: :update} = actor_event,
         opts
       ) do
    bind_and_run_actor_event(tenant, payload, actor_event, opts)
  end

  defp bind_and_run_actor_event(tenant, payload, actor_event, opts) do
    case ResourcePropagation.bind_update_target(
           :vendor_credit,
           tenant.id,
           payload,
           actor_event.target_document_id
         ) do
      {:ok, %{base: base}} ->
        with :ok <- validate_binding_base(actor_event.accepted_base, base) do
          run_bound_actor_event(tenant, payload, actor_event, opts)
        end

      {:transition_required, _binding} ->
        transition_and_run_actor_event(tenant, payload, actor_event, opts)

      {:error, _reason} = error ->
        error
    end
  end

  defp transition_and_run_actor_event(tenant, payload, actor_event, opts) do
    ResourceWriter.with_transition_transaction(opts, fn transaction_opts ->
      run_after_transition_binding(tenant, payload, actor_event, transaction_opts)
    end)
  end

  defp run_after_transition_binding(tenant, payload, actor_event, opts) do
    case ResourcePropagation.bind_update_target(
           :vendor_credit,
           tenant.id,
           payload,
           actor_event.target_document_id
         ) do
      {:ok, %{base: base}} ->
        with :ok <- validate_binding_base(actor_event.accepted_base, base) do
          run_bound_actor_event(tenant, payload, actor_event, opts)
        end

      {:transition_required, %{from_document_type: legacy_type}} ->
        transition_legacy_head(tenant, payload, legacy_type, actor_event, opts)

      {:error, _reason} = error ->
        error
    end
  end

  defp transition_legacy_head(tenant, payload, legacy_type, actor_event, opts) do
    transition_key = "#{actor_event.event_key}:document-type-transition"

    with {:ok, transition_event} <-
           DocumentTypeTransition.event_context(
             actor_event.mutation_context,
             actor_event.target_document_id,
             legacy_type,
             transition_key
           ),
         :ok <- MutationEventContext.validate_base(actor_event.accepted_base, transition_event),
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
      actor_event = %{
        actor_event
        | accepted_base: UpdatePayload.base_reference(transition_version)
      }

      run_bound_actor_event(tenant, payload, actor_event, opts)
    end
  end

  defp run_bound_actor_event(tenant, payload, actor_event, opts) do
    with {:ok, mutation_event} <-
           provenance_event_context(
             actor_event.mutation_context,
             payload,
             actor_event.event_key,
             actor_event.target_document_id
           ),
         :ok <- MutationEventContext.validate_base(actor_event.accepted_base, mutation_event) do
      run_actor_event_with_context(tenant, payload, actor_event, mutation_event, opts)
    end
  end

  defp run_actor_event_with_context(tenant, payload, actor_event, mutation_event, opts) do
    opts =
      Keyword.merge(opts,
        command_action: actor_event.command_action,
        default_connection?: false,
        mutation_context: actor_event.mutation_context,
        mutation_event: mutation_event,
        quarantine?: false
      )

    opts =
      if actor_event.semantic_action,
        do: Keyword.put(opts, :semantic_action, actor_event.semantic_action),
        else: opts

    ReactorHelpers.process_with_reactor(
      VendorCreditReactor,
      tenant,
      payload,
      "inbound.vendor_credit",
      opts
    )
  end

  defp provenance_event_context(context, payload, event_key, target_document_id) do
    ResourcePropagation.event_context(:vendor_credit, context, payload, event_key,
      target_document_id: target_document_id
    )
  rescue
    Ecto.MultipleResultsError -> {:error, :resource_update_target_ambiguous}
    ArgumentError -> {:error, :resource_update_target_ambiguous}
  end

  defp validate_binding_base(%{retry?: true}, _base), do: :ok

  defp validate_binding_base(expected, base) do
    if expected.version_id == base.id and
         expected.content_hash == StoredIntegrity.content_hash(base) do
      :ok
    else
      {:error, :stale_expected_base}
    end
  end
end

# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule Backfill.Inbound.Finance.InvoiceWorkflow do
  @moduledoc """
  Canonical invoice ingestion workflow.
  """

  alias Backfill.Domains.Finance
  alias Backfill.Inbound.Finance.{InvoiceReactor, ReactorHelpers}
  alias Backfill.Inbound.Finance.InvoiceWorkflow.Lifecycle
  alias Backfill.Ledger.PeriodLock
  alias Backfill.Platform.ConnectionDefaults
  alias Backfill.Provenance.BulkResult
  alias Backfill.Provenance.Codecs.Invoice, as: InvoiceCodec

  alias Backfill.Provenance.{
    Digest,
    DocumentTypeTransition,
    MutationEventContext,
    RecurringInvoiceOccurrence,
    ResourcePropagation
  }

  alias Backfill.Provenance.ResourceWriter
  alias Backfill.Provenance.Specs.Invoice, as: InvoiceSpec
  alias Backfill.Repo
  alias Backfill.Resources.CanonicalMutation
  alias Backfill.Resources.Finance.Invoice

  @document_type InvoiceSpec.document_type()
  @semantic_actions [:submit, :approve, :reject, :void, :mark_paid, :delete]

  @doc "Instantiates one scheduler-authenticated recurring Invoice occurrence."
  def process_recurring_occurrence(tenant, args, opts \\ [])

  def process_recurring_occurrence(%{id: tenant_id} = tenant, args, opts)
      when is_binary(tenant_id) and is_map(args) and is_list(opts) do
    with [] <- Keyword.keys(opts) -- [:policy_enqueue_fun],
         {:ok, prepared} <- RecurringInvoiceOccurrence.prepare(tenant, args) do
      ReactorHelpers.process_with_reactor(
        InvoiceReactor,
        tenant,
        prepared.payload,
        "inbound.invoice",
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
      [_unsupported | _] -> {:error, :recurring_invoice_options_invalid}
      {:error, _reason} = error -> error
    end
  end

  def process_recurring_occurrence(_tenant, _args, _opts),
    do: {:error, :recurring_invoice_occurrence_identity_required}

  def process(tenant, params, opts \\ []) do
    case Keyword.pop(opts, :actor_provenance) do
      {nil, opts} ->
        ReactorHelpers.process_with_reactor(
          InvoiceReactor,
          tenant,
          params,
          "inbound.invoice",
          opts
        )

      {actor_provenance, opts} ->
        process_actor_command(tenant, params, actor_provenance, opts)
    end
  end

  def update(invoice, attrs, opts \\ []) do
    ReactorHelpers.update_document(invoice, attrs, @document_type, opts)
  end

  @doc "Returns an accepted update's original input for stable partial-request defaults."
  def retry_update_payload(tenant, %Invoice{} = invoice, opts) do
    with true <- invoice.tenant_id == tenant.id,
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:ok, surface} <- Keyword.fetch(provenance, :surface),
         {:ok, :update} <- Keyword.fetch(provenance, :action),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, context} <-
           ResourcePropagation.actor_context(
             :invoice,
             Keyword.get(opts, :actor),
             surface,
             :update,
             command_key,
             provenance
           ),
         true <- context.tenant_id == tenant.id do
      Repo.with_tenant(tenant.id, fn ->
        accepted_update_payload(Lifecycle.find_action_mutation(context, command_key), invoice.id)
      end)
    else
      false -> {:error, :tenant_mismatch}
      :error -> {:error, :invoice_actor_provenance_required}
      {:ok, _wrong_action} -> {:error, :invoice_action_identity_mismatch}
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
        {:error, :invoice_action_identity_mismatch}
    end
  end

  defp accepted_update_payload(_mutation, _document_id),
    do: {:error, :resource_update_target_mismatch}

  def submit(invoice, opts \\ []) do
    ReactorHelpers.mutate_and_version(invoice, %{}, :submit_for_approval, @document_type, opts)
  end

  def approve(invoice, opts \\ []) do
    attrs = %{approved_by: ReactorHelpers.approval_actor_label(opts)}
    ReactorHelpers.mutate_document(invoice, attrs, :approve, opts)
  end

  def reject(invoice, opts \\ []) do
    ReactorHelpers.mutate_and_version(invoice, %{}, :reject, @document_type, opts)
  end

  def void(invoice, opts \\ []) do
    ReactorHelpers.mutate_document(invoice, %{}, :void, opts)
  end

  def mark_paid(invoice, opts \\ []) do
    ReactorHelpers.mutate_and_version(invoice, %{}, :mark_paid, @document_type, opts)
  end

  def delete(invoice, opts \\ []) do
    ReactorHelpers.delete_or_void_document(invoice, @document_type, opts)
  end

  @doc "Runs one authenticated semantic Invoice action through the atomic writer."
  def perform_action(tenant, invoice, action, opts \\ [])

  def perform_action(tenant, %Invoice{} = invoice, action, opts)
      when action in @semantic_actions do
    with {:provenance_context_conflict, false} <-
           {:provenance_context_conflict,
            Keyword.has_key?(opts, :mutation_context) or
              Keyword.has_key?(opts, :mutation_event)},
         {:tenant_match, true} <- {:tenant_match, invoice.tenant_id == tenant.id},
         :ok <- check_period(tenant, invoice, action),
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, route_action, mutation_context} <-
           action_context(opts, provenance, action, command_key),
         event_key = Keyword.get(provenance, :event_idempotency_key, command_key),
         {:ok, payload, accepted_base} <-
           Lifecycle.action_payload(mutation_context, invoice, action, route_action, event_key),
         actor_event =
           actor_event(
             route_action,
             action,
             command_key,
             event_key,
             invoice.id,
             mutation_context,
             accepted_base
           ),
         {:ok, result} <-
           bind_and_run_actor_event(tenant, payload, actor_event, opts),
         {:ok, updated} <-
           Finance.get_canonical_invoice(result.document_id,
             tenant: tenant.id,
             actor: Keyword.get(opts, :actor)
           ) do
      {:ok, updated}
    else
      {:provenance_context_conflict, true} ->
        {:error, :invoice_provenance_context_conflict}

      {:tenant_match, false} ->
        {:error, :tenant_mismatch}

      :error ->
        {:error, :invoice_actor_provenance_required}

      {:error, _reason} = error ->
        error
    end
  end

  def perform_action(_tenant, _invoice, _action, _opts),
    do: {:error, :invoice_action_invalid}

  @doc "Deterministically submits then approves one Invoice in one authenticated group."
  def post(tenant, invoice, opts \\ [])

  def post(tenant, %Invoice{} = invoice, opts) do
    with {:tenant_match, true} <- {:tenant_match, invoice.tenant_id == tenant.id},
         :ok <- check_period(tenant, invoice, :post),
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         {:ok, route_action, mutation_context} <-
           action_context(opts, provenance, :submit, command_key),
         {:route_action, :post} <- {:route_action, route_action} do
      run_post_command(tenant, invoice, mutation_context, command_key, opts)
    else
      {:tenant_match, false} -> {:error, :tenant_mismatch}
      {:route_action, _action} -> {:error, :invoice_action_identity_mismatch}
      :error -> {:error, :invoice_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  def post(_tenant, _invoice, _opts), do: {:error, :invoice_action_invalid}

  # Ledger posting runs later and cannot undo an approval, so refuse here. An
  # approved invoice is a repeated command, which keeps its recorded result.
  defp check_period(tenant, %{approval_status: status} = invoice, action)
       when action in [:approve, :post] and status in [:draft, :pending_approval],
       do: PeriodLock.require_open(tenant.id, invoice.effective_date || invoice.document_date)

  defp check_period(_tenant, _invoice, _action), do: :ok

  @doc """
  Runs one enabled Invoice list command as a single authenticated actor group.

  Targets are authorized and bound in UUID order before accepted targets are
  dispatched. Each result is independent, preserving the list UI's existing
  per-target partial-success behavior.
  """
  def perform_bulk_action(tenant, invoices, action, opts \\ [])

  def perform_bulk_action(tenant, invoices, action, opts)
      when is_list(invoices) and action in [:mark_paid, :void] do
    route_action = if action == :mark_paid, do: :bulk_mark_paid, else: :bulk_void

    with {:selection, [_ | _] = sorted} <-
           {:selection, Enum.sort_by(invoices, & &1.id)},
         {:duplicates, false} <-
           {:duplicates, length(sorted) != length(Enum.uniq_by(sorted, & &1.id))},
         {:ok, provenance} <- Keyword.fetch(opts, :actor_provenance),
         {:surface, :ui} <- {:surface, Keyword.get(provenance, :surface)},
         {:route_action, ^route_action} <-
           {:route_action, Keyword.get(provenance, :action)},
         {:ok, command_key} <- Keyword.fetch(provenance, :idempotency_key),
         target_ids = Enum.map(sorted, & &1.id),
         intent_digest =
           Digest.component("invoice-bulk-command", %{
             "action" => Atom.to_string(action),
             "target_ids" => target_ids
           }),
         provenance =
           provenance
           |> Keyword.put(:correlation_id, intent_digest)
           |> Keyword.put(:idempotency_scope, "invoice:ui:bulk"),
         {:ok, ^route_action, mutation_context} <-
           action_context(opts, provenance, action, command_key),
         prepared <-
           prepare_bulk_targets(
             tenant,
             sorted,
             action,
             route_action,
             command_key,
             mutation_context,
             opts
           ),
         {:ok, _group} <- InvoiceSpec.writer().begin_group(mutation_context),
         results <- run_bulk_targets(tenant, prepared, opts),
         {:ok, group} <- BulkResult.finalize(InvoiceSpec.writer(), mutation_context, results) do
      success_count = Enum.count(results, &match?(%{result: {:ok, _}}, &1))
      failure_count = length(results) - success_count

      {:ok,
       %{
         action: action,
         results: results,
         success_count: success_count,
         failure_count: failure_count,
         group_id: group && group.id,
         group_status: BulkResult.status(success_count, failure_count)
       }}
    else
      {:selection, []} ->
        {:error, :invoice_bulk_selection_required}

      {:duplicates, true} ->
        {:error, :invoice_bulk_selection_duplicate}

      {:surface, _surface} ->
        {:error, :invoice_bulk_surface_invalid}

      {:route_action, _action} ->
        {:error, :invoice_action_identity_mismatch}

      {:error, :group_idempotency_conflict} ->
        {:error, :invoice_bulk_command_identity_mismatch}

      :error ->
        {:error, :invoice_actor_provenance_required}

      {:error, _reason} = error ->
        error
    end
  end

  def perform_bulk_action(_tenant, _invoices, _action, _opts),
    do: {:error, :invoice_bulk_action_invalid}

  defp run_post_command(tenant, invoice, mutation_context, command_key, opts) do
    submit_key = command_key <> ":submit"

    submit_result =
      with {:ok, payload, actor_event} <-
             prepare_action_event(
               mutation_context,
               invoice,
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
          submitted_result,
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
         %{document_id: document_id, document_version_id: submitted_version_id},
         mutation_context,
         command_key,
         opts
       ) do
    actor = Keyword.get(opts, :actor)
    approve_key = command_key <> ":approve"

    approve_result =
      with {:ok, submitted} <-
             Finance.get_canonical_invoice(document_id, tenant: tenant.id, actor: actor),
           {:ok, payload, actor_event} <-
             prepare_action_event(
               mutation_context,
               submitted,
               :approve,
               :post,
               command_key,
               approve_key
             ),
           :ok <- validate_submitted_version(actor_event.accepted_base, submitted_version_id),
           {:ok, approved_result} <-
             bind_and_run_actor_event(
               tenant,
               payload,
               actor_event,
               Keyword.put(opts, :finalize_mutation_group?, false)
             ),
           {:ok, approved} <-
             Finance.get_canonical_invoice(approved_result.document_id,
               tenant: tenant.id,
               actor: actor
             ),
           {:ok, _group} <- InvoiceSpec.writer().finalize_group(mutation_context, :committed) do
        {:ok, approved}
      end

    case approve_result do
      {:ok, _approved} = result ->
        result

      {:error, reason} ->
        finalize_command_error(mutation_context, :partial, reason)
    end
  end

  # The reload can see a later edit. Only the submit event's own version may be approved.
  defp validate_submitted_version(%{version_id: id}, id) when is_binary(id), do: :ok
  defp validate_submitted_version(_, _), do: {:error, :stale_expected_base}

  defp finalize_command_error(context, status, reason) do
    case InvoiceSpec.writer().finalize_group(context, status) do
      {:ok, group} -> {:error, {:invoice_post_command_terminal, group.status, reason}}
      {:error, :mutation_group_not_found} -> {:error, reason}
      {:error, :mutation_group_status_conflict} -> {:error, reason}
      {:error, finalize_reason} -> {:error, finalize_reason}
    end
  end

  defp prepare_bulk_targets(
         tenant,
         invoices,
         action,
         route_action,
         command_key,
         mutation_context,
         opts
       ) do
    invoices
    |> Enum.with_index(1)
    |> Enum.map(fn {invoice, target_ordinal} ->
      event_key = "#{command_key}:target:#{target_ordinal}:#{invoice.id}"

      result =
        with {:tenant_match, true} <- {:tenant_match, invoice.tenant_id == tenant.id},
             {:ok, authorized} <-
               Finance.get_canonical_invoice(invoice.id,
                 tenant: tenant.id,
                 actor: Keyword.get(opts, :actor)
               ),
             {:locator_match, true} <-
               {:locator_match, invoice_locator(invoice) == invoice_locator(authorized)},
             {:ok, payload, actor_event} <-
               prepare_action_event(
                 mutation_context,
                 authorized,
                 action,
                 route_action,
                 command_key,
                 event_key
               ) do
          {:ok, payload, actor_event}
        else
          {:tenant_match, false} -> {:error, :tenant_mismatch}
          {:locator_match, false} -> {:error, :resource_update_target_mismatch}
          {:error, _reason} = error -> error
        end

      %{
        target_id: invoice.id,
        target_ordinal: target_ordinal,
        event_key: event_key,
        prepared: result
      }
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

  defp prepare_action_event(
         mutation_context,
         invoice,
         action,
         route_action,
         command_key,
         event_key
       ) do
    with {:ok, payload, accepted_base} <-
           Lifecycle.action_payload(mutation_context, invoice, action, route_action, event_key) do
      {:ok, payload,
       actor_event(
         route_action,
         action,
         command_key,
         event_key,
         invoice.id,
         mutation_context,
         accepted_base
       )}
    end
  end

  defp invoice_locator(invoice) do
    {
      invoice.tenant_id,
      invoice.connection_id,
      invoice.source_system,
      invoice.source_id
    }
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
             :invoice,
             Keyword.get(opts, :actor),
             surface,
             action,
             command_key,
             actor_provenance
           ) do
      params =
        params
        |> put_source_identity(action, surface, command_key)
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
      true -> {:error, :invoice_provenance_context_conflict}
      :error -> {:error, :invoice_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  defp process_actor_command(_tenant, _params, _actor_provenance, _opts),
    do: {:error, :invoice_actor_provenance_required}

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

    run_actor_event(tenant, params, actor_event, opts)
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
           :invoice,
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
           :invoice,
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
      actor_event = %{actor_event | accepted_base: Lifecycle.base_reference(transition_version)}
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
      ReactorHelpers.process_with_reactor(
        InvoiceReactor,
        tenant,
        params,
        "inbound.invoice",
        opts
        |> Keyword.merge(
          command_action: actor_event.command_action,
          default_connection?: false,
          mutation_context: actor_event.mutation_context,
          mutation_event: mutation_event
        )
        |> maybe_put_semantic_action(actor_event.semantic_action)
      )
    end
  end

  defp provenance_event_context(context, params, event_key, target_document_id) do
    ResourcePropagation.event_context(:invoice, context, params, event_key,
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
             :invoice,
             Keyword.get(opts, :actor),
             surface,
             route_action,
             command_key,
             provenance
           ) do
      {:ok, route_action, mutation_context}
    else
      :error -> {:error, :invoice_actor_provenance_required}
      {:error, _reason} = error -> error
    end
  end

  defp validate_route_action(action, action), do: :ok
  defp validate_route_action(:confirm, :mark_paid), do: :ok
  defp validate_route_action(:post, action) when action in [:submit, :approve], do: :ok
  defp validate_route_action(:bulk_mark_paid, :mark_paid), do: :ok
  defp validate_route_action(:bulk_void, :void), do: :ok

  defp validate_route_action(_route_action, _semantic_action),
    do: {:error, :invoice_action_identity_mismatch}

  defp validate_binding_base(nil, _base), do: :ok
  defp validate_binding_base(%{retry?: true}, _base), do: :ok

  defp validate_binding_base(expected, base) do
    if expected.version_id == base.id and
         expected.content_hash == InvoiceCodec.content_hash(base) do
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
      {:error, :invoice_create_target_not_allowed}
    else
      {:ok, nil}
    end
  end

  defp update_target(:update, actor_provenance) do
    case Keyword.fetch(actor_provenance, :target_document_id) do
      {:ok, target_document_id} when is_binary(target_document_id) and target_document_id != "" ->
        {:ok, target_document_id}

      _missing_or_invalid ->
        {:error, :invoice_update_target_required}
    end
  end

  defp update_target(_action, _actor_provenance),
    do: {:error, :invoice_actor_provenance_required}

  defp put_connection_identity(params, :create, surface, tenant)
       when surface in [:api, :mcp] do
    Map.put(params, "connection_id", ConnectionDefaults.ensure_api_connection_id!(tenant))
  end

  defp put_connection_identity(params, _action, _surface, _tenant), do: params

  defp put_source_identity(params, :create, surface, command_key) do
    source_id =
      Map.get(params, "invoice_id") || Map.get(params, :invoice_id) ||
        Map.get(params, "source_id") || Map.get(params, :source_id)

    source_id =
      if is_binary(source_id) and source_id != "" do
        source_id
      else
        {_scope, source_digest} =
          Digest.idempotency("invoice-generated-source:#{surface}", command_key)

        "#{surface}-#{source_digest}"
      end

    params
    |> Map.put("invoice_id", source_id)
    |> Map.put("source_id", source_id)
    |> Map.put("source_system", Atom.to_string(surface))
  end

  defp put_source_identity(params, :update, _surface, _command_key), do: params
end
